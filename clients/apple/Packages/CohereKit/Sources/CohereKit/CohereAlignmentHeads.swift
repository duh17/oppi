// Cohere Transcribe 2 — word timestamp & word boundary alignment heads (fp32 Metal 4).
//
// Port of `CohereAsrV2AlignmentHead` (transformers, Apache-2.0) via Yuwp:
// - Timestamp head: 1x1 conv (linear projection) from encoder block `word_timestamp_layer`
//   to `vocabSize` CTC classes at 80 ms frame rate.
// - Boundary head: linear projection of encoder block `word_boundary_layer`, sub-frame
//   expansion with learned sub-frame embeddings, width-5 log-mel conv1d, residual blocks
//   of masked 1-group GroupNorm + dilated width-5 conv1d + exact fp32 GELU + pointwise
//   1x1 conv, and 1x1 classifier into masked word-start / word-end logits at 10 ms rate.
//
// Runs on the GPU in float32 (float weights, activations and accumulation) with the
// kernels of `CohereAlignmentHeads.metal`; weights stay memory-mapped from `timing-heads.bin`.

import Foundation
import Metal
import OSLog

private let cohereHeadsLogger = Logger(subsystem: "dev.chenda.CohereKit", category: "CohereAlignmentHeads")

private struct CohereHeadConvParams {
    var rows: Int32
    var cols: Int32
    var inChannels: Int32
    var inputRows: Int32
    var taps: Int32
    var dilation: Int32
    var padding: Int32
    var validRows: Int32
}

private struct CohereHeadExpandParams {
    var frames: Int32
    var channels: Int32
    var subframes: Int32
}

private struct CohereHeadNormParams {
    var count: Int32
    var groups: Int32
    var channels: Int32
    var rows: Int32
}

public final class CohereAlignmentHeads: @unchecked Sendable {
    public struct BlockWeights: Sendable {
        public let normWeight: [Float]
        public let normBias: [Float]
        /// Tap-major `[kernelSize, hiddenSize, hiddenSize]` fp32 (transposed from PyTorch `[C_out, C_in, K]`).
        public let convWeight: [Float]
        public let convBias: [Float]
        public let dilation: Int
        public let padding: Int
        /// `[hiddenSize, hiddenSize]` fp32.
        public let pointwiseWeight: [Float]
        public let pointwiseBias: [Float]

        public init(
            normWeight: [Float],
            normBias: [Float],
            convWeight: [Float],
            convBias: [Float],
            dilation: Int,
            padding: Int,
            pointwiseWeight: [Float],
            pointwiseBias: [Float]
        ) {
            self.normWeight = normWeight
            self.normBias = normBias
            self.convWeight = convWeight
            self.convBias = convBias
            self.dilation = dilation
            self.padding = padding
            self.pointwiseWeight = pointwiseWeight
            self.pointwiseBias = pointwiseBias
        }
    }

    private struct Block {
        let normWeight: CohereBufferSlice
        let normBias: CohereBufferSlice
        let convWeight: CohereBufferSlice
        let convBias: CohereBufferSlice
        let dilation: Int
        let padding: Int
        let pointwiseWeight: CohereBufferSlice
        let pointwiseBias: CohereBufferSlice
    }

    /// fp32 GPU weights, laid out as `CohereConverter.writeTimingHeads` packs them.
    private struct Weights {
        /// `[vocabSize, encoderHiddenSize]`.
        let timestampWeight: CohereBufferSlice
        let timestampBias: CohereBufferSlice
        /// `[hiddenSize, encoderHiddenSize]`.
        let encProjWeight: CohereBufferSlice
        let encProjBias: CohereBufferSlice
        /// `[subframes, hiddenSize]`.
        let subframeEmbeddings: CohereBufferSlice
        /// Tap-major `[kernelSize, hiddenSize, melBins]`.
        let melProjWeight: CohereBufferSlice
        let melProjBias: CohereBufferSlice
        let blocks: [Block]
        /// `[2, hiddenSize]`.
        let classifierWeight: CohereBufferSlice
        let classifierBias: CohereBufferSlice
    }

    private enum ScratchSlot {
        case hidden, logits, classes, logProbs, features, encoderProjection, x, normalized, convolved, partials, boundary
    }

    public static let weightsFileName = "timing-heads.bin"

    /// Encoder frames per timestamp head product, bounding its logits scratch to `(128, vocabSize)`.
    private static let timestampBlockFrames = 128
    /// Threadgroups of the GroupNorm partial-sum passes.
    private static let normGroups = 64
    /// `cohere_head_conv`'s output tile and simdgroups (`COHERE_HEAD_*` in the shader).
    private static let tileRows = 32
    private static let tileCols = 64
    private static let tileSimdgroups = 4

    public let config: CohereConfig.AlignmentHead
    public let encoderHiddenSize: Int
    public let melBins: Int
    public let subframes: Int

    private let weights: Weights
    private let weightBytes: Int
    /// Zero rows kept before and after every convolution input: the widest reach of any tap.
    private let convPadding: Int
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let convPSO: MTLComputePipelineState
    private let convGELUPSO: MTLComputePipelineState
    private let convAccumPSO: MTLComputePipelineState
    private let logSoftmaxSelectPSO: MTLComputePipelineState
    private let expandAddPSO: MTLComputePipelineState
    private let normPartialsPSO: MTLComputePipelineState
    private let groupNormPSO: MTLComputePipelineState

    /// Serializes GPU work: every call reuses the growable `scratch` buffers.
    private let lock = NSLock()
    private var scratch: [ScratchSlot: MTLBuffer] = [:]

    public var residentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return weightBytes + scratch.values.reduce(0) { $0 + $1.length }
    }

    /// Builds the heads from fp32 host arrays (copied into GPU buffers).
    public convenience init(
        config: CohereConfig.AlignmentHead,
        encoderHiddenSize: Int,
        melBins: Int,
        subframes: Int,
        timestampWeight: [Float],
        timestampBias: [Float],
        encProjWeight: [Float],
        encProjBias: [Float],
        subframeEmbeddings: [Float],
        melProjWeight: [Float],
        melProjBias: [Float],
        blocks: [BlockWeights],
        classifierWeight: [Float],
        classifierBias: [Float],
        device: MTLDevice,
        library: MTLLibrary,
        commandQueue: MTLCommandQueue
    ) throws {
        var bytes = 0
        func slice(_ values: [Float]) throws -> CohereBufferSlice {
            let length = values.count * MemoryLayout<Float>.stride
            let buffer = values.isEmpty
                ? device.makeBuffer(length: MemoryLayout<Float>.stride, options: .storageModeShared)
                : values.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: length, options: .storageModeShared) }
            guard let buffer else {
                throw CohereError.bufferAllocationFailed(length)
            }
            bytes += buffer.length
            return CohereBufferSlice(buffer: buffer, offset: 0, length: length, shape: [values.count])
        }
        let weights = Weights(
            timestampWeight: try slice(timestampWeight),
            timestampBias: try slice(timestampBias),
            encProjWeight: try slice(encProjWeight),
            encProjBias: try slice(encProjBias),
            subframeEmbeddings: try slice(subframeEmbeddings),
            melProjWeight: try slice(melProjWeight),
            melProjBias: try slice(melProjBias),
            blocks: try blocks.map {
                Block(
                    normWeight: try slice($0.normWeight),
                    normBias: try slice($0.normBias),
                    convWeight: try slice($0.convWeight),
                    convBias: try slice($0.convBias),
                    dilation: $0.dilation,
                    padding: $0.padding,
                    pointwiseWeight: try slice($0.pointwiseWeight),
                    pointwiseBias: try slice($0.pointwiseBias)
                )
            },
            classifierWeight: try slice(classifierWeight),
            classifierBias: try slice(classifierBias)
        )
        try self.init(
            config: config,
            encoderHiddenSize: encoderHiddenSize,
            melBins: melBins,
            subframes: subframes,
            weights: weights,
            weightBytes: bytes,
            device: device,
            library: library,
            commandQueue: commandQueue
        )
    }

    /// Maps the fp32 timing head weights of a packed model directory (`cohere-packed.json` + `timing-heads.bin`).
    public convenience init(
        directory: URL,
        config: CohereConfig,
        device: MTLDevice,
        library: MTLLibrary,
        commandQueue: MTLCommandQueue
    ) throws {
        guard let alignmentConfig = config.alignmentHead else {
            throw CohereError.invalidManifest("config.json has no alignment_head_config")
        }
        let manifestURL = directory.appendingPathComponent("cohere-packed.json")
        guard let manifestData = FileManager.default.contents(atPath: manifestURL.path) else {
            throw CohereError.missingFile(manifestURL.path)
        }
        let manifest: CoherePackedManifest
        do {
            manifest = try JSONDecoder().decode(CoherePackedManifest.self, from: manifestData)
        } catch {
            throw CohereError.invalidManifest(error.localizedDescription)
        }
        guard let timingTensors = manifest.timingTensors, !timingTensors.isEmpty else {
            throw CohereError.missingWeight("timing-heads")
        }
        for entry in timingTensors where entry.dtype != "f32" {
            throw CohereError.unsupportedWeightType(key: entry.name, type: entry.dtype)
        }
        let store = try CohereWeightStore(
            file: directory.appendingPathComponent(Self.weightsFileName),
            tensors: timingTensors,
            device: device
        )

        let kernel = alignmentConfig.kernelSize
        let blocks = try alignmentConfig.wordBoundaryDilations.enumerated().map { index, dilation in
            let p = "timing.boundary.b\(index)"
            return Block(
                normWeight: try store.slice(p + ".norm.w"),
                normBias: try store.slice(p + ".norm.b"),
                convWeight: try store.slice(p + ".conv.w"),
                convBias: try store.slice(p + ".conv.b"),
                dilation: dilation,
                padding: dilation * (kernel / 2),
                pointwiseWeight: try store.slice(p + ".pw.w"),
                pointwiseBias: try store.slice(p + ".pw.b")
            )
        }
        let subframeEmbeddings = try store.slice("timing.boundary.sub")
        let weights = Weights(
            timestampWeight: try store.slice("timing.timestamp.w"),
            timestampBias: try store.slice("timing.timestamp.b"),
            encProjWeight: try store.slice("timing.boundary.enc_proj.w"),
            encProjBias: try store.slice("timing.boundary.enc_proj.b"),
            subframeEmbeddings: subframeEmbeddings,
            melProjWeight: try store.slice("timing.boundary.mel_proj.w"),
            melProjBias: try store.slice("timing.boundary.mel_proj.b"),
            blocks: blocks,
            classifierWeight: try store.slice("timing.boundary.out.w"),
            classifierBias: try store.slice("timing.boundary.out.b")
        )
        try self.init(
            config: alignmentConfig,
            encoderHiddenSize: config.encoder.hiddenSize,
            melBins: config.encoder.melBins,
            subframes: subframeEmbeddings.shape.first ?? config.encoder.subsamplingFactor,
            weights: weights,
            weightBytes: store.residentBytes,
            device: device,
            library: library,
            commandQueue: commandQueue
        )
    }

    private init(
        config: CohereConfig.AlignmentHead,
        encoderHiddenSize: Int,
        melBins: Int,
        subframes: Int,
        weights: Weights,
        weightBytes: Int,
        device: MTLDevice,
        library: MTLLibrary,
        commandQueue: MTLCommandQueue
    ) throws {
        let h = config.hiddenSize
        let k = config.kernelSize
        guard encoderHiddenSize > 0, melBins > 0, subframes > 0, h > 0, k > 0, config.vocabSize > 0 else {
            throw CohereError.invalidManifest("invalid alignment head dimensions")
        }
        func holds(_ slice: CohereBufferSlice, _ count: Int) -> Bool {
            slice.length == count * MemoryLayout<Float>.stride
        }
        guard holds(weights.timestampWeight, config.vocabSize * encoderHiddenSize),
              holds(weights.timestampBias, config.vocabSize),
              holds(weights.encProjWeight, h * encoderHiddenSize),
              holds(weights.encProjBias, h),
              holds(weights.subframeEmbeddings, subframes * h),
              holds(weights.melProjWeight, k * h * melBins),
              holds(weights.melProjBias, h),
              holds(weights.classifierWeight, 2 * h),
              holds(weights.classifierBias, 2)
        else {
            throw CohereError.invalidManifest("alignment head weight shape mismatch")
        }
        for block in weights.blocks {
            guard holds(block.normWeight, h),
                  holds(block.normBias, h),
                  holds(block.convWeight, k * h * h),
                  holds(block.convBias, h),
                  holds(block.pointwiseWeight, h * h),
                  holds(block.pointwiseBias, h),
                  block.dilation > 0,
                  block.padding >= 0
            else {
                throw CohereError.invalidManifest("alignment head block weight shape mismatch")
            }
        }

        func makePSO(_ name: String, gelu: Bool = false, accumulate: Bool = false) throws -> MTLComputePipelineState {
            let constants = MTLFunctionConstantValues()
            var geluValue = gelu
            var accumulateValue = accumulate
            constants.setConstantValue(&geluValue, type: .bool, index: 0)
            constants.setConstantValue(&accumulateValue, type: .bool, index: 1)
            let function = try library.makeFunction(name: name, constantValues: constants)
            return try device.makeComputePipelineState(function: function)
        }
        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else {
                throw CohereError.metalPipelineCreationFailed("missing function \(name)")
            }
            return try device.makeComputePipelineState(function: function)
        }

        self.config = config
        self.encoderHiddenSize = encoderHiddenSize
        self.melBins = melBins
        self.subframes = subframes
        self.weights = weights
        self.weightBytes = weightBytes
        self.convPadding = ([(1, k / 2)] + weights.blocks.map { ($0.dilation, $0.padding) })
            .map { dilation, padding in max(padding, (k - 1) * dilation - padding) }
            .max() ?? 0
        self.device = device
        self.commandQueue = commandQueue
        self.convPSO = try makePSO("cohere_head_conv", gelu: false, accumulate: false)
        self.convGELUPSO = try makePSO("cohere_head_conv", gelu: true, accumulate: false)
        self.convAccumPSO = try makePSO("cohere_head_conv", gelu: false, accumulate: true)
        self.logSoftmaxSelectPSO = try makePSO("cohere_head_log_softmax_select")
        self.expandAddPSO = try makePSO("cohere_head_expand_add")
        self.normPartialsPSO = try makePSO("cohere_head_norm_partials")
        self.groupNormPSO = try makePSO("cohere_head_group_norm")
    }

    // MARK: - Inference

    /// Word timestamp logits for the first `frames` encoder frames of block `word_timestamp_layer`.
    /// - Parameters:
    ///   - hidden: Row-major `(encoderFrames, encoderHiddenSize)` fp32.
    ///   - frames: Number of leading encoder frames to project.
    /// - Returns: Row-major `(frames, config.vocabSize)` fp32 logits.
    public func timestampLogits(_ hidden: [Float], frames: Int) throws -> [Float] {
        guard frames > 0 else { return [] }
        let vocab = config.vocabSize
        precondition(hidden.count >= frames * encoderHiddenSize, "timingHidden shorter than frames * hiddenSize")

        lock.lock()
        defer { lock.unlock() }
        let hiddenBuffer = try upload(hidden, count: frames * encoderHiddenSize, to: .hidden)
        let logits = try scratchBuffer(.logits, floats: frames * vocab)
        try run("timestamp head") { enc in
            encodeConv(
                enc, convPSO,
                x: hiddenBuffer, inputRows: frames,
                weight: weights.timestampWeight, bias: weights.timestampBias,
                y: logits, rows: frames, cols: vocab, inChannels: encoderHiddenSize
            )
        }
        return Self.read(logits, count: frames * vocab)
    }

    /// Log-softmax probabilities for `classes` across the first `frames` encoder frames,
    /// row-major `(frames, classes.count)` fp32. Projects 128 frames at a time so the full
    /// `(frames, vocabSize)` logits never materialize.
    public func timestampLogProbs(_ hidden: [Float], frames: Int, classes: [Int]) throws -> [Float] {
        guard frames > 0, !classes.isEmpty else { return [] }
        let vocab = config.vocabSize
        let inDim = encoderHiddenSize
        let classCount = classes.count
        precondition(hidden.count >= frames * inDim, "timingHidden shorter than frames * hiddenSize")

        lock.lock()
        defer { lock.unlock() }
        let hiddenBuffer = try upload(hidden, count: frames * inDim, to: .hidden)
        let blockFrames = min(Self.timestampBlockFrames, frames)
        let logits = try scratchBuffer(.logits, floats: blockFrames * vocab)
        let classBuffer = try scratchBuffer(.classes, floats: classCount)
        let classPointer = classBuffer.contents().assumingMemoryBound(to: Int32.self)
        for (index, value) in classes.enumerated() {
            classPointer[index] = Int32(value)
        }
        let logProbs = try scratchBuffer(.logProbs, floats: frames * classCount)

        try run("timestamp head") { enc in
            var vocab32 = Int32(vocab)
            var classCount32 = Int32(classCount)
            var rowStart = 0
            while rowStart < frames {
                let rows = min(blockFrames, frames - rowStart)
                encodeConv(
                    enc, convPSO,
                    x: hiddenBuffer, xOffset: rowStart * inDim, inputRows: rows,
                    weight: weights.timestampWeight, bias: weights.timestampBias,
                    y: logits, rows: rows, cols: vocab, inChannels: inDim
                )
                enc.setComputePipelineState(logSoftmaxSelectPSO)
                enc.setBuffer(logits, offset: 0, index: 0)
                enc.setBuffer(classBuffer, offset: 0, index: 1)
                enc.setBuffer(logProbs, offset: rowStart * classCount * MemoryLayout<Float>.stride, index: 2)
                enc.setBytes(&vocab32, length: 4, index: 3)
                enc.setBytes(&classCount32, length: 4, index: 4)
                enc.dispatchThreadgroups(
                    MTLSize(width: rows, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                rowStart += rows
            }
        }
        return Self.read(logProbs, count: frames * classCount)
    }

    /// Word-start and word-end logits per spectrogram frame, interleaved `(melFrames, 2)` fp32;
    /// zero past `validFrames`.
    public func boundaryLogits(
        _ hidden: [Float],
        encoderFrames: Int,
        features: [Float],
        melFrames: Int,
        validFrames: Int
    ) throws -> [Float] {
        guard melFrames > 0 else { return [] }
        let h = config.hiddenSize
        let k = config.kernelSize
        let pad = convPadding
        let valid = min(max(validFrames, 0), melFrames)
        precondition(hidden.count >= encoderFrames * encoderHiddenSize, "boundaryHidden too small")
        precondition(features.count >= melFrames * melBins, "features too small")

        lock.lock()
        defer { lock.unlock() }
        let floatSize = MemoryLayout<Float>.stride

        // Convolution inputs keep `pad` zero rows on both sides of their `melFrames` rows.
        let featureBuffer = try scratchBuffer(.features, floats: (melFrames + 2 * pad) * melBins)
        let featureBase = featureBuffer.contents()
        memset(featureBase, 0, pad * melBins * floatSize)
        features.withUnsafeBytes { raw in
            memcpy(featureBase.advanced(by: pad * melBins * floatSize), raw.baseAddress!, melFrames * melBins * floatSize)
        }
        memset(featureBase.advanced(by: (pad + melFrames) * melBins * floatSize), 0, pad * melBins * floatSize)
        let normalized = try scratchBuffer(.normalized, floats: (melFrames + 2 * pad) * h)
        // The GroupNorm kernel writes the trailing zero rows.
        memset(normalized.contents(), 0, pad * h * floatSize)

        let hiddenBuffer = try upload(hidden, count: encoderFrames * encoderHiddenSize, to: .hidden)
        let encoderProjection = try scratchBuffer(.encoderProjection, floats: encoderFrames * h)
        let x = try scratchBuffer(.x, floats: melFrames * h)
        let convolved = try scratchBuffer(.convolved, floats: melFrames * h)
        let partials = try scratchBuffer(.partials, floats: 2 * Self.normGroups)
        let out = try scratchBuffer(.boundary, floats: melFrames * 2)

        try run("boundary head") { enc in
            // 1. Encoder hidden states -> (encoderFrames, H).
            if encoderFrames > 0 {
                encodeConv(
                    enc, convPSO,
                    x: hiddenBuffer, inputRows: encoderFrames,
                    weight: weights.encProjWeight, bias: weights.encProjBias,
                    y: encoderProjection, rows: encoderFrames, cols: h, inChannels: encoderHiddenSize
                )
            }

            // 2. Width-k log-mel convolution into `x`.
            encodeConv(
                enc, convPSO,
                x: featureBuffer, xOffset: pad * melBins, inputRows: melFrames + pad,
                weight: weights.melProjWeight, bias: weights.melProjBias,
                y: x, rows: melFrames, cols: h, inChannels: melBins,
                taps: k, padding: k / 2
            )

            // 3. Each encoder frame over its sub-frames plus the sub-frame embeddings, added into `x`.
            let expandedFrames = min(encoderFrames * subframes, melFrames)
            if expandedFrames > 0 {
                var params = CohereHeadExpandParams(
                    frames: Int32(expandedFrames), channels: Int32(h), subframes: Int32(subframes)
                )
                enc.setComputePipelineState(expandAddPSO)
                enc.setBuffer(x, offset: 0, index: 0)
                enc.setBuffer(encoderProjection, offset: 0, index: 1)
                enc.setBuffer(weights.subframeEmbeddings.buffer, offset: weights.subframeEmbeddings.offset, index: 2)
                enc.setBytes(&params, length: MemoryLayout<CohereHeadExpandParams>.size, index: 3)
                let width = min(h, 256)
                enc.dispatchThreadgroups(
                    MTLSize(width: (h + width - 1) / width, height: expandedFrames, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1)
                )
            }

            // 4. Residual blocks: masked GroupNorm -> dilated conv + GELU -> pointwise added into `x`.
            var normParams = CohereHeadNormParams(
                count: Int32(valid * h),
                groups: Int32(Self.normGroups),
                channels: Int32(h),
                rows: Int32(melFrames + pad)
            )
            for block in weights.blocks {
                if valid > 0 {
                    for stage in 0 ..< 2 {
                        var stage32 = Int32(stage)
                        enc.setComputePipelineState(normPartialsPSO)
                        enc.setBuffer(x, offset: 0, index: 0)
                        enc.setBuffer(partials, offset: 0, index: 1)
                        enc.setBytes(&normParams, length: MemoryLayout<CohereHeadNormParams>.size, index: 2)
                        enc.setBytes(&stage32, length: 4, index: 3)
                        enc.dispatchThreadgroups(
                            MTLSize(width: Self.normGroups, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                        )
                    }
                }
                let normElements = (melFrames + pad) * h
                enc.setComputePipelineState(groupNormPSO)
                enc.setBuffer(x, offset: 0, index: 0)
                enc.setBuffer(partials, offset: 0, index: 1)
                enc.setBuffer(block.normWeight.buffer, offset: block.normWeight.offset, index: 2)
                enc.setBuffer(block.normBias.buffer, offset: block.normBias.offset, index: 3)
                enc.setBuffer(normalized, offset: pad * h * floatSize, index: 4)
                enc.setBytes(&normParams, length: MemoryLayout<CohereHeadNormParams>.size, index: 5)
                enc.dispatchThreadgroups(
                    MTLSize(width: (normElements + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                encodeConv(
                    enc, convGELUPSO,
                    x: normalized, xOffset: pad * h, inputRows: melFrames + pad,
                    weight: block.convWeight, bias: block.convBias,
                    y: convolved, rows: melFrames, cols: h, inChannels: h,
                    taps: k, dilation: block.dilation, padding: block.padding
                )
                encodeConv(
                    enc, convAccumPSO,
                    x: convolved, inputRows: melFrames,
                    weight: block.pointwiseWeight, bias: block.pointwiseBias,
                    y: x, rows: melFrames, cols: h, inChannels: h
                )
            }

            // 5. Classifier (H -> 2), zero past `validFrames`.
            encodeConv(
                enc, convPSO,
                x: x, inputRows: melFrames,
                weight: weights.classifierWeight, bias: weights.classifierBias,
                y: out, rows: melFrames, cols: 2, inChannels: h,
                validRows: valid
            )
        }
        return Self.read(out, count: melFrames * 2)
    }

    // MARK: - GPU plumbing

    /// Encodes `cohere_head_conv`; `xOffset` counts floats from the start of `x` to input row 0.
    private func encodeConv(
        _ enc: MTLComputeCommandEncoder,
        _ pso: MTLComputePipelineState,
        x: MTLBuffer,
        xOffset: Int = 0,
        inputRows: Int,
        weight: CohereBufferSlice,
        bias: CohereBufferSlice,
        y: MTLBuffer,
        rows: Int,
        cols: Int,
        inChannels: Int,
        taps: Int = 1,
        dilation: Int = 1,
        padding: Int = 0,
        validRows: Int? = nil
    ) {
        var params = CohereHeadConvParams(
            rows: Int32(rows),
            cols: Int32(cols),
            inChannels: Int32(inChannels),
            inputRows: Int32(inputRows),
            taps: Int32(taps),
            dilation: Int32(dilation),
            padding: Int32(padding),
            validRows: Int32(validRows ?? rows)
        )
        enc.setComputePipelineState(pso)
        enc.setBuffer(x, offset: xOffset * MemoryLayout<Float>.stride, index: 0)
        enc.setBuffer(weight.buffer, offset: weight.offset, index: 1)
        enc.setBuffer(bias.buffer, offset: bias.offset, index: 2)
        enc.setBuffer(y, offset: 0, index: 3)
        enc.setBytes(&params, length: MemoryLayout<CohereHeadConvParams>.size, index: 4)
        enc.dispatchThreadgroups(
            MTLSize(
                width: (cols + Self.tileCols - 1) / Self.tileCols,
                height: (rows + Self.tileRows - 1) / Self.tileRows,
                depth: 1
            ),
            threadsPerThreadgroup: MTLSize(width: Self.tileSimdgroups * pso.threadExecutionWidth, height: 1, depth: 1)
        )
    }

    /// Runs one command buffer. A failure is logged here because word timing callers drop it with
    /// `try?`, which would otherwise silently disable timing and the live CTC blank veto.
    private func run(_ label: String, _ encode: (MTLComputeCommandEncoder) -> Void) throws {
        try autoreleasepool {
            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder()
            else {
                cohereHeadsLogger.error("Failed to create \(label, privacy: .public) command buffer")
                throw CohereError.metalCommandFailed("failed to create \(label) command buffer")
            }
            encode(enc)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error {
                cohereHeadsLogger.error("\(label, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                throw CohereError.metalCommandFailed("\(label): \(error.localizedDescription)")
            }
        }
    }

    /// A shared buffer of at least `floats` floats for `slot`, grown in 256 KiB steps. Caller holds `lock`.
    private func scratchBuffer(_ slot: ScratchSlot, floats: Int) throws -> MTLBuffer {
        let bytes = max(floats, 1) * MemoryLayout<Float>.stride
        if let buffer = scratch[slot], buffer.length >= bytes {
            return buffer
        }
        let step = 256 * 1024
        let length = (bytes + step - 1) / step * step
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw CohereError.bufferAllocationFailed(length)
        }
        scratch[slot] = buffer
        return buffer
    }

    private func upload(_ values: [Float], count: Int, to slot: ScratchSlot) throws -> MTLBuffer {
        let buffer = try scratchBuffer(slot, floats: count)
        if count > 0 {
            values.withUnsafeBytes { raw in
                memcpy(buffer.contents(), raw.baseAddress!, count * MemoryLayout<Float>.stride)
            }
        }
        return buffer
    }

    private static func read(_ buffer: MTLBuffer, count: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float.self), count: count))
    }

    /// Transpose a PyTorch Conv1d weight `[C_out, C_in, K]` to tap-major `[K, C_out, C_in]`.
    static func transposeConv1dToTapMajor(_ weight: [Float], outChannels: Int, inChannels: Int, kernelSize: Int) -> [Float] {
        precondition(weight.count == outChannels * inChannels * kernelSize)
        var out = [Float](repeating: 0, count: weight.count)
        for o in 0 ..< outChannels {
            for i in 0 ..< inChannels {
                let srcBase = (o * inChannels + i) * kernelSize
                for k in 0 ..< kernelSize {
                    out[(k * outChannels + o) * inChannels + i] = weight[srcBase + k]
                }
            }
        }
        return out
    }
}
