// Cohere Transcribe 2 — word timestamp & word boundary alignment heads (CPU fp32 / Accelerate).
//
// Port of `CohereAsrV2AlignmentHead` (transformers, Apache-2.0) via Yuwp:
// - Timestamp head: 1x1 conv (linear projection) from encoder block `word_timestamp_layer`
//   to `vocabSize` CTC classes at 80 ms frame rate.
// - Boundary head: linear projection of encoder block `word_boundary_layer`, sub-frame
//   expansion with learned sub-frame embeddings, width-5 log-mel conv1d, residual blocks
//   of masked 1-group GroupNorm + dilated width-5 conv1d + exact fp32 GELU + pointwise
//   1x1 conv, and 1x1 classifier into masked word-start / word-end logits at 10 ms rate.
//
// Runs entirely in float32 on the CPU using Accelerate (cblas_sgemm + vDSP).

import Accelerate
import Foundation

public struct CohereAlignmentHeads: Sendable {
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

        var residentBytes: Int {
            (normWeight.count + normBias.count + convWeight.count + convBias.count
                + pointwiseWeight.count + pointwiseBias.count) * MemoryLayout<Float>.stride
        }
    }

    public static let weightsFileName = "timing-heads.bin"

    public let config: CohereConfig.AlignmentHead
    public let encoderHiddenSize: Int
    public let melBins: Int
    public let subframes: Int

    /// `[vocabSize, encoderHiddenSize]` fp32.
    private let timestampWeight: [Float]
    /// `[vocabSize]` fp32.
    private let timestampBias: [Float]

    /// `[hiddenSize, encoderHiddenSize]` fp32.
    private let encProjWeight: [Float]
    /// `[hiddenSize]` fp32.
    private let encProjBias: [Float]
    /// `[subframes, hiddenSize]` fp32.
    private let subframeEmbeddings: [Float]
    /// Tap-major `[kernelSize, hiddenSize, melBins]` fp32.
    private let melProjWeight: [Float]
    /// `[hiddenSize]` fp32.
    private let melProjBias: [Float]
    private let blocks: [BlockWeights]
    /// `[2, hiddenSize]` fp32.
    private let classifierWeight: [Float]
    /// `[2]` fp32.
    private let classifierBias: [Float]

    public var residentBytes: Int {
        let base = timestampWeight.count + timestampBias.count
            + encProjWeight.count + encProjBias.count
            + subframeEmbeddings.count
            + melProjWeight.count + melProjBias.count
            + classifierWeight.count + classifierBias.count
        return base * MemoryLayout<Float>.stride + blocks.reduce(0) { $0 + $1.residentBytes }
    }

    public init(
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
        classifierBias: [Float]
    ) throws {
        let h = config.hiddenSize
        let k = config.kernelSize
        guard encoderHiddenSize > 0, melBins > 0, subframes > 0, h > 0, k > 0, config.vocabSize > 0 else {
            throw CohereError.invalidManifest("invalid alignment head dimensions")
        }
        guard timestampWeight.count == config.vocabSize * encoderHiddenSize,
              timestampBias.count == config.vocabSize,
              encProjWeight.count == h * encoderHiddenSize,
              encProjBias.count == h,
              subframeEmbeddings.count == subframes * h,
              melProjWeight.count == k * h * melBins,
              melProjBias.count == h,
              classifierWeight.count == 2 * h,
              classifierBias.count == 2
        else {
            throw CohereError.invalidManifest("alignment head weight shape mismatch")
        }
        for block in blocks {
            guard block.normWeight.count == h,
                  block.normBias.count == h,
                  block.convWeight.count == k * h * h,
                  block.convBias.count == h,
                  block.pointwiseWeight.count == h * h,
                  block.pointwiseBias.count == h
            else {
                throw CohereError.invalidManifest("alignment head block weight shape mismatch")
            }
        }

        self.config = config
        self.encoderHiddenSize = encoderHiddenSize
        self.melBins = melBins
        self.subframes = subframes
        self.timestampWeight = timestampWeight
        self.timestampBias = timestampBias
        self.encProjWeight = encProjWeight
        self.encProjBias = encProjBias
        self.subframeEmbeddings = subframeEmbeddings
        self.melProjWeight = melProjWeight
        self.melProjBias = melProjBias
        self.blocks = blocks
        self.classifierWeight = classifierWeight
        self.classifierBias = classifierBias
    }

    /// Load fp32 timing head weights from a packed model directory (`cohere-packed.json` + `timing-heads.bin`).
    public init(directory: URL, config: CohereConfig) throws {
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
        try self.init(directory: directory, config: alignmentConfig, encoderConfig: config.encoder, manifest: manifest)
    }

    init(
        directory: URL,
        config: CohereConfig.AlignmentHead,
        encoderConfig: CohereConfig.Encoder,
        manifest: CoherePackedManifest
    ) throws {
        guard let timingTensors = manifest.timingTensors, !timingTensors.isEmpty else {
            throw CohereError.missingWeight("timing-heads")
        }
        let weightsURL = directory.appendingPathComponent(Self.weightsFileName)
        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else {
            throw CohereError.missingFile(weightsURL.path)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw CohereError.invalidManifest("failed to stat \(Self.weightsFileName)")
        }
        let fileSize = UInt64(st.st_size)

        var byName: [String: CoherePackedManifest.TensorEntry] = [:]
        byName.reserveCapacity(timingTensors.count)
        for entry in timingTensors {
            byName[entry.name] = entry
        }

        func readF32(_ name: String) throws -> (values: [Float], shape: [Int]) {
            guard let entry = byName[name] else {
                throw CohereError.missingWeight(name)
            }
            guard entry.dtype == "f32" else {
                throw CohereError.unsupportedWeightType(key: name, type: entry.dtype)
            }
            guard entry.length % 4 == 0, entry.offset + UInt64(entry.length) <= fileSize else {
                throw CohereError.invalidManifest("invalid bounds for timing tensor \(name)")
            }
            let count = entry.length / 4
            var values = [Float](repeating: 0, count: count)
            let ok = values.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return count == 0 }
                return SafetensorsReader.preadExact(
                    fd: fd, buffer: base, count: entry.length, offset: off_t(entry.offset)
                )
            }
            guard ok else {
                throw CohereError.invalidManifest("short read on timing tensor \(name)")
            }
            return (values, entry.shape)
        }

        let (tsW, _) = try readF32("timing.timestamp.w")
        let (tsB, _) = try readF32("timing.timestamp.b")
        let (encW, _) = try readF32("timing.boundary.enc_proj.w")
        let (encB, _) = try readF32("timing.boundary.enc_proj.b")
        let (sub, subShape) = try readF32("timing.boundary.sub")
        let (melW, _) = try readF32("timing.boundary.mel_proj.w")
        let (melB, _) = try readF32("timing.boundary.mel_proj.b")

        let subframes = subShape.first ?? encoderConfig.subsamplingFactor
        let kernel = config.kernelSize
        var loadedBlocks: [BlockWeights] = []
        loadedBlocks.reserveCapacity(config.wordBoundaryDilations.count)
        for (index, dilation) in config.wordBoundaryDilations.enumerated() {
            let p = "timing.boundary.b\(index)"
            loadedBlocks.append(BlockWeights(
                normWeight: try readF32(p + ".norm.w").values,
                normBias: try readF32(p + ".norm.b").values,
                convWeight: try readF32(p + ".conv.w").values,
                convBias: try readF32(p + ".conv.b").values,
                dilation: dilation,
                padding: dilation * (kernel / 2),
                pointwiseWeight: try readF32(p + ".pw.w").values,
                pointwiseBias: try readF32(p + ".pw.b").values
            ))
        }

        let (outW, _) = try readF32("timing.boundary.out.w")
        let (outB, _) = try readF32("timing.boundary.out.b")

        try self.init(
            config: config,
            encoderHiddenSize: encoderConfig.hiddenSize,
            melBins: encoderConfig.melBins,
            subframes: subframes,
            timestampWeight: tsW,
            timestampBias: tsB,
            encProjWeight: encW,
            encProjBias: encB,
            subframeEmbeddings: sub,
            melProjWeight: melW,
            melProjBias: melB,
            blocks: loadedBlocks,
            classifierWeight: outW,
            classifierBias: outB
        )
    }

    // MARK: - Inference (fp32 CPU / Accelerate)

    /// Word timestamp logits for the first `frames` encoder frames of block `word_timestamp_layer`.
    /// - Parameters:
    ///   - hidden: Row-major `(encoderFrames, encoderHiddenSize)` fp32.
    ///   - frames: Number of leading encoder frames to project.
    /// - Returns: Row-major `(frames, config.vocabSize)` fp32 logits.
    public func timestampLogits(_ hidden: [Float], frames: Int) -> [Float] {
        guard frames > 0 else { return [] }
        let vocab = config.vocabSize
        let inDim = encoderHiddenSize
        precondition(hidden.count >= frames * inDim, "timingHidden shorter than frames * hiddenSize")

        var out = [Float](repeating: 0, count: frames * vocab)
        Self.linear(
            input: hidden,
            weight: timestampWeight,
            bias: timestampBias,
            output: &out,
            rows: frames,
            inCols: inDim,
            outCols: vocab
        )
        return out
    }

    private static let timestampBlockFrames = 32

    /// Log-softmax probabilities for `classes` across the first `frames` encoder frames,
    /// row-major `(frames, classes.count)` fp32. Processes rows in blocks of 32 frames to
    /// avoid materializing the full `(frames, vocabSize)` logits matrix.
    public func timestampLogProbs(_ hidden: [Float], frames: Int, classes: [Int]) -> [Float] {
        guard frames > 0, !classes.isEmpty else { return [] }
        let vocab = config.vocabSize
        let inDim = encoderHiddenSize
        let classCount = classes.count
        precondition(hidden.count >= frames * inDim, "timingHidden shorter than frames * hiddenSize")

        let maxBlock = min(Self.timestampBlockFrames, frames)
        var blockLogits = [Float](repeating: 0, count: maxBlock * vocab)
        var scratch = [Float](repeating: 0, count: vocab)
        var result = [Float](repeating: 0, count: frames * classCount)

        hidden.withUnsafeBufferPointer { inBuf in
            timestampWeight.withUnsafeBufferPointer { wBuf in
                timestampBias.withUnsafeBufferPointer { biasBuf in
                    blockLogits.withUnsafeMutableBufferPointer { logBuf in
                        scratch.withUnsafeMutableBufferPointer { scrBuf in
                            result.withUnsafeMutableBufferPointer { resBuf in
                                guard let inPtr = inBuf.baseAddress,
                                      let wPtr = wBuf.baseAddress,
                                      let biasPtr = biasBuf.baseAddress,
                                      let logPtr = logBuf.baseAddress,
                                      let scrPtr = scrBuf.baseAddress,
                                      let resPtr = resBuf.baseAddress
                                else { return }

                                var rowStart = 0
                                while rowStart < frames {
                                    let blockRows = min(maxBlock, frames - rowStart)
                                    Self.linearPointers(
                                        inPtr: inPtr.advanced(by: rowStart * inDim),
                                        wPtr: wPtr,
                                        biasPtr: biasPtr,
                                        outPtr: logPtr,
                                        rows: blockRows,
                                        inCols: inDim,
                                        outCols: vocab
                                    )
                                    Self.selectLogSoftmaxBlock(
                                        logPtr: logPtr,
                                        scrPtr: scrPtr,
                                        outPtr: resPtr.advanced(by: rowStart * classCount),
                                        frames: blockRows,
                                        vocabSize: vocab,
                                        classes: classes
                                    )
                                    rowStart += blockRows
                                }
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    /// Compute `logits[t, c] - logSumExp(logits[t, :])` for selected `classes`.
    static func selectLogSoftmax(logits: [Float], frames: Int, vocabSize: Int, classes: [Int]) -> [Float] {
        guard frames > 0, vocabSize > 0, !classes.isEmpty else { return [] }
        var result = [Float](repeating: 0, count: frames * classes.count)
        var scratch = [Float](repeating: 0, count: vocabSize)
        logits.withUnsafeBufferPointer { logBuf in
            scratch.withUnsafeMutableBufferPointer { scrBuf in
                result.withUnsafeMutableBufferPointer { resBuf in
                    guard let logPtr = logBuf.baseAddress,
                          let scrPtr = scrBuf.baseAddress,
                          let resPtr = resBuf.baseAddress
                    else { return }
                    Self.selectLogSoftmaxBlock(
                        logPtr: logPtr,
                        scrPtr: scrPtr,
                        outPtr: resPtr,
                        frames: frames,
                        vocabSize: vocabSize,
                        classes: classes
                    )
                }
            }
        }
        return result
    }

    private static func selectLogSoftmaxBlock(
        logPtr: UnsafePointer<Float>,
        scrPtr: UnsafeMutablePointer<Float>,
        outPtr: UnsafeMutablePointer<Float>,
        frames: Int,
        vocabSize: Int,
        classes: [Int]
    ) {
        let classCount = classes.count
        var count32 = Int32(vocabSize)
        for t in 0 ..< frames {
            let rowPtr = logPtr.advanced(by: t * vocabSize)
            var rowMax: Float = 0
            vDSP_maxv(rowPtr, 1, &rowMax, vDSP_Length(vocabSize))
            var negMax = -rowMax
            vDSP_vsadd(rowPtr, 1, &negMax, scrPtr, 1, vDSP_Length(vocabSize))
            vvexpf(scrPtr, scrPtr, &count32)
            var expSum: Float = 0
            vDSP_sve(scrPtr, 1, &expSum, vDSP_Length(vocabSize))
            let lse = rowMax + logf(expSum)

            let outBase = t * classCount
            for ci in 0 ..< classCount {
                outPtr[outBase + ci] = rowPtr[classes[ci]] - lse
            }
        }
    }

    /// Word-start and word-end logits per spectrogram frame, interleaved `(melFrames, 2)` fp32;
    /// zero past `validFrames`.
    public func boundaryLogits(
        _ hidden: [Float],
        encoderFrames: Int,
        features: [Float],
        melFrames: Int,
        validFrames: Int
    ) -> [Float] {
        guard melFrames > 0 else { return [] }
        let h = config.hiddenSize
        let k = config.kernelSize
        let valid = min(max(validFrames, 0), melFrames)
        precondition(hidden.count >= encoderFrames * encoderHiddenSize, "boundaryHidden too small")
        precondition(features.count >= melFrames * melBins, "features too small")

        // 1. Project encoder hidden states: (encoderFrames, encHidden) -> (encoderFrames, H).
        var encProj = [Float](repeating: 0, count: encoderFrames * h)
        if encoderFrames > 0 {
            Self.linear(
                input: hidden,
                weight: encProjWeight,
                bias: encProjBias,
                output: &encProj,
                rows: encoderFrames,
                inCols: encoderHiddenSize,
                outCols: h
            )
        }

        // 2. Compute mel_proj conv1d(features) directly into `x` (padding = 2 for K = 5, stride = 1, dilation = 1).
        var x = [Float](repeating: 0, count: melFrames * h)
        Self.conv1d(
            input: features,
            weight: melProjWeight,
            bias: melProjBias,
            output: &x,
            frames: melFrames,
            inChannels: melBins,
            outChannels: h,
            kernelSize: k,
            dilation: 1,
            padding: k / 2
        )

        // 3. Add each encoder frame repeated over `subframes` with learned sub-frame embeddings
        //    in-place into `x` (frames past `encoderFrames * subframes` keep `mel_proj` alone).
        let expandedFrames = min(encoderFrames * subframes, melFrames)
        if expandedFrames > 0 {
            var frameAdd = [Float](repeating: 0, count: h)
            encProj.withUnsafeBufferPointer { encBuf in
                subframeEmbeddings.withUnsafeBufferPointer { subBuf in
                    frameAdd.withUnsafeMutableBufferPointer { addBuf in
                        x.withUnsafeMutableBufferPointer { xBuf in
                            guard let encPtr = encBuf.baseAddress,
                                  let subPtr = subBuf.baseAddress,
                                  let addPtr = addBuf.baseAddress,
                                  let xPtr = xBuf.baseAddress
                            else { return }
                            for f in 0 ..< expandedFrames {
                                let e = f / subframes
                                let s = f % subframes
                                let row = xPtr.advanced(by: f * h)
                                vDSP_vadd(
                                    encPtr.advanced(by: e * h), 1,
                                    subPtr.advanced(by: s * h), 1,
                                    addPtr, 1,
                                    vDSP_Length(h)
                                )
                                vDSP_vadd(addPtr, 1, row, 1, row, 1, vDSP_Length(h))
                            }
                        }
                    }
                }
            }
        }

        // 4. Residual blocks: masked 1-group GroupNorm -> dilated conv1d -> exact GELU -> pointwise + residual.
        var normalized = [Float](repeating: 0, count: melFrames * h)
        var convOut = [Float](repeating: 0, count: melFrames * h)
        var effScale = [Float](repeating: 0, count: h)
        let invSqrt2 = Float(1.0 / Double(2.0).squareRoot())
        let validElems = valid * h
        let totalElems = melFrames * h

        for block in blocks {
            // Single-group GroupNorm with statistics over valid frames only; output masked to valid frames.
            if valid > 0 {
                // Compute mean and variance over valid frames in Float32 via vDSP.
                var meanF: Float = 0
                vDSP_meanv(x, 1, &meanF, vDSP_Length(validElems))
                var negMean = -meanF
                vDSP_vsadd(x, 1, &negMean, &normalized, 1, vDSP_Length(validElems))
                var variance: Float = 0
                vDSP_measqv(normalized, 1, &variance, vDSP_Length(validElems))
                var invStd = 1.0 / sqrtf(variance + 1e-5)

                vDSP_vsmul(block.normWeight, 1, &invStd, &effScale, 1, vDSP_Length(h))
                normalized.withUnsafeMutableBufferPointer { normBuf in
                    effScale.withUnsafeBufferPointer { scaleBuf in
                        block.normBias.withUnsafeBufferPointer { biasBuf in
                            guard let normPtr = normBuf.baseAddress,
                                  let scalePtr = scaleBuf.baseAddress,
                                  let biasPtr = biasBuf.baseAddress
                            else { return }
                            for t in 0 ..< valid {
                                let row = normPtr.advanced(by: t * h)
                                vDSP_vma(row, 1, scalePtr, 1, biasPtr, 1, row, 1, vDSP_Length(h))
                            }
                            if totalElems > validElems {
                                vDSP_vclr(normPtr.advanced(by: validElems), 1, vDSP_Length(totalElems - validElems))
                            }
                        }
                    }
                }
            } else {
                vDSP_vclr(&normalized, 1, vDSP_Length(totalElems))
            }

            // Dilated Conv1d
            Self.conv1d(
                input: normalized,
                weight: block.convWeight,
                bias: block.convBias,
                output: &convOut,
                frames: melFrames,
                inChannels: h,
                outChannels: h,
                kernelSize: k,
                dilation: block.dilation,
                padding: block.padding
            )

            // Exact fp32 GELU: x * 0.5 * (1 + erf(x / sqrt(2)))
            convOut.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0 ..< totalElems {
                    let v = ptr[i]
                    ptr[i] = v * 0.5 * (1.0 + erff(v * invSqrt2))
                }
            }

            // Pointwise 1x1 conv + bias accumulated directly into residual `x`.
            Self.addBiasAndAccumulateLinear(
                input: convOut,
                weight: block.pointwiseWeight,
                bias: block.pointwiseBias,
                accum: &x,
                rows: melFrames,
                inCols: h,
                outCols: h
            )
        }

        // 5. Classifier 1x1 conv (H -> 2) and mask past `validFrames`.
        var out = [Float](repeating: 0, count: melFrames * 2)
        Self.linear(
            input: x,
            weight: classifierWeight,
            bias: classifierBias,
            output: &out,
            rows: melFrames,
            inCols: h,
            outCols: 2
        )
        if melFrames > valid {
            let start = valid * 2
            let rem = (melFrames - valid) * 2
            out.withUnsafeMutableBufferPointer { buf in
                if let ptr = buf.baseAddress {
                    vDSP_vclr(ptr.advanced(by: start), 1, vDSP_Length(rem))
                }
            }
        }
        return out
    }

    // MARK: - BLAS / Conv1d primitives

    /// `output = input @ weight^T + bias`, where `input` is `(rows, inCols)` and `weight` is `(outCols, inCols)`.
    private static func linear(
        input: [Float],
        weight: [Float],
        bias: [Float],
        output: inout [Float],
        rows: Int,
        inCols: Int,
        outCols: Int
    ) {
        guard rows > 0, inCols > 0, outCols > 0 else { return }
        output.withUnsafeMutableBufferPointer { outBuf in
            bias.withUnsafeBufferPointer { biasBuf in
                input.withUnsafeBufferPointer { inBuf in
                    weight.withUnsafeBufferPointer { wBuf in
                        guard let outPtr = outBuf.baseAddress,
                              let biasPtr = biasBuf.baseAddress,
                              let inPtr = inBuf.baseAddress,
                              let wPtr = wBuf.baseAddress
                        else { return }
                        Self.linearPointers(
                            inPtr: inPtr,
                            wPtr: wPtr,
                            biasPtr: biasPtr,
                            outPtr: outPtr,
                            rows: rows,
                            inCols: inCols,
                            outCols: outCols
                        )
                    }
                }
            }
        }
    }

    private static func linearPointers(
        inPtr: UnsafePointer<Float>,
        wPtr: UnsafePointer<Float>,
        biasPtr: UnsafePointer<Float>,
        outPtr: UnsafeMutablePointer<Float>,
        rows: Int,
        inCols: Int,
        outCols: Int
    ) {
        let rowBytes = outCols * MemoryLayout<Float>.stride
        for r in 0 ..< rows {
            memcpy(outPtr.advanced(by: r * outCols), biasPtr, rowBytes)
        }
        cblas_sgemm(
            CblasRowMajor,
            CblasNoTrans,
            CblasTrans,
            Int32(rows),
            Int32(outCols),
            Int32(inCols),
            1.0,
            inPtr,
            Int32(inCols),
            wPtr,
            Int32(inCols),
            1.0,
            outPtr,
            Int32(outCols)
        )
    }

    /// `accum += input @ weight^T + bias`, fusing residual add with pointwise 1x1 conv.
    private static func addBiasAndAccumulateLinear(
        input: [Float],
        weight: [Float],
        bias: [Float],
        accum: inout [Float],
        rows: Int,
        inCols: Int,
        outCols: Int
    ) {
        guard rows > 0, inCols > 0, outCols > 0 else { return }
        accum.withUnsafeMutableBufferPointer { accBuf in
            bias.withUnsafeBufferPointer { biasBuf in
                guard let accPtr = accBuf.baseAddress, let biasPtr = biasBuf.baseAddress else { return }
                for r in 0 ..< rows {
                    let row = accPtr.advanced(by: r * outCols)
                    vDSP_vadd(row, 1, biasPtr, 1, row, 1, vDSP_Length(outCols))
                }
                input.withUnsafeBufferPointer { inBuf in
                    weight.withUnsafeBufferPointer { wBuf in
                        guard let inPtr = inBuf.baseAddress, let wPtr = wBuf.baseAddress else { return }
                        cblas_sgemm(
                            CblasRowMajor,
                            CblasNoTrans,
                            CblasTrans,
                            Int32(rows),
                            Int32(outCols),
                            Int32(inCols),
                            1.0,
                            inPtr,
                            Int32(inCols),
                            wPtr,
                            Int32(inCols),
                            1.0,
                            accPtr,
                            Int32(outCols)
                        )
                    }
                }
            }
        }
    }

    /// Stride-1 dilated 1-D convolution via tap-major `cblas_sgemm` accumulation (zero im2col copy).
    /// `weight` is stored tap-major `(kernelSize, outChannels, inChannels)`.
    private static func conv1d(
        input: [Float],
        weight: [Float],
        bias: [Float],
        output: inout [Float],
        frames: Int,
        inChannels: Int,
        outChannels: Int,
        kernelSize: Int,
        dilation: Int,
        padding: Int
    ) {
        guard frames > 0, inChannels > 0, outChannels > 0, kernelSize > 0 else { return }
        let tapStride = outChannels * inChannels
        let rowBytes = outChannels * MemoryLayout<Float>.stride

        output.withUnsafeMutableBufferPointer { outBuf in
            bias.withUnsafeBufferPointer { biasBuf in
                input.withUnsafeBufferPointer { inBuf in
                    weight.withUnsafeBufferPointer { wBuf in
                        guard let outPtr = outBuf.baseAddress,
                              let biasPtr = biasBuf.baseAddress,
                              let inPtr = inBuf.baseAddress,
                              let wPtr = wBuf.baseAddress
                        else { return }

                        for t in 0 ..< frames {
                            memcpy(outPtr.advanced(by: t * outChannels), biasPtr, rowBytes)
                        }

                        for tap in 0 ..< kernelSize {
                            let shift = tap * dilation - padding
                            let tStart = max(0, -shift)
                            let tEnd = min(frames, frames - shift)
                            guard tStart < tEnd else { continue }
                            let len = tEnd - tStart
                            let inStart = tStart + shift

                            cblas_sgemm(
                                CblasRowMajor,
                                CblasNoTrans,
                                CblasTrans,
                                Int32(len),
                                Int32(outChannels),
                                Int32(inChannels),
                                1.0,
                                inPtr.advanced(by: inStart * inChannels),
                                Int32(inChannels),
                                wPtr.advanced(by: tap * tapStride),
                                Int32(inChannels),
                                1.0,
                                outPtr.advanced(by: tStart * outChannels),
                                Int32(outChannels)
                            )
                        }
                    }
                }
            }
        }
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
