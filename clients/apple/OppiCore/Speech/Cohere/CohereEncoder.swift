// Cohere Transcribe 2 — FastConformer encoder Metal 4 runtime.
//
// Port of Yuwp's `CohereEncoder` (`CohereAsrV2Encoder`, transformers, Apache-2.0)
// and its tensor-op products (`CohereEncoderKernels`) onto Metal 4 without MLX. The
// Conformer blocks' per-row int8 linears follow cohere-metal 03ee5b8's `gemm_q8`
// directly, and the cross-attention key/value preparation its
// `cross_kv_norm_transpose` through Yuwp (see `CohereEncoder.metal`).

import Foundation
import Metal

private struct CohereConv2dParams {
    var hIn: Int32
    var wIn: Int32
    var hOut: Int32
    var wOut: Int32
    var cOut: Int32
}

private struct CohereFlattenParams {
    var h: Int32
    var w: Int32
    var c: Int32
}

private struct CohereCrossKVPrepParams {
    var frames: Int32
    var totalHeadsPerFrame: Int32
}

struct CohereGEMMKey: Hashable, Sendable {
    let mTile: Int
    let k: Int
    let n: Int
    let bias: Bool
    let res: Bool
}

final class CohereEncoderRunner: @unchecked Sendable {
    private struct SubsamplerStage {
        let dwW: CohereBufferSlice
        let dwB: CohereBufferSlice?
        let pwW: CohereBufferSlice
        let pwB: CohereBufferSlice?
    }

    private struct GEMMSpec {
        let k: Int
        let n: Int
        let bias: Bool
        let res: Bool
    }

    struct EncodedCrossKV {
        /// Every decoder layer's keys, contiguous `(layers, heads, encodedFrames, headDim)` bf16.
        let keys: CohereBufferSlice
        /// Every decoder layer's values, laid out as `keys`.
        let values: CohereBufferSlice
        let encodedFrames: Int
        let encoderSeconds: Double
        let crossKVSeconds: Double
        let timingActivations: CohereWindowActivations?
    }

    private struct Scratch {
        let hiddenA: CohereBufferSlice
        let hiddenB: CohereBufferSlice
        let timingCapture: CohereBufferSlice?
        let boundaryCapture: CohereBufferSlice?
        let workspace: MTLBuffer

        // Stage 1 (subsampler) slices inside `workspace`.
        let featF32: CohereBufferSlice
        let featBF16: CohereBufferSlice
        let subA: CohereBufferSlice
        let subB: CohereBufferSlice

        // Stage 2 (Conformer blocks) slices inside `workspace` (aliases Stage 1).
        let normBuf: CohereBufferSlice
        let wideBuf: CohereBufferSlice
        let midBuf: CohereBufferSlice
        let qBuf: CohereBufferSlice
        let kBuf: CohereBufferSlice
        let vBuf: CohereBufferSlice

        // Stage 3 (cross-KV) slices inside `workspace` (aliases Stages 1 & 2;
        // `crossKeys`/`crossValues` remain live through the subsequent decoder call).
        let bridgeBuf: CohereBufferSlice
        let stackedCross: CohereBufferSlice
        let crossKeys: CohereBufferSlice
        let crossValues: CohereBufferSlice

        let residentBytes: Int
    }

    private struct SubsamplerWeights {
        let conv0W: CohereBufferSlice
        let conv0B: CohereBufferSlice?
        let stages: [SubsamplerStage]
        let outW: CohereBufferSlice
        let outB: CohereBufferSlice?
        let subMelBins: Int
    }

    /// One Conformer block; its eight linears are per-row symmetric int8.
    private struct BlockWeights {
        let normFF1: CohereBufferSlice
        let ff1GateUpW: CohereQuantizedMatrix
        let ff1GateUpB: CohereBufferSlice?
        let ff1DownW: CohereQuantizedMatrix
        let ff1DownB: CohereBufferSlice?

        let normAtt: CohereBufferSlice
        let attQKVW: CohereQuantizedMatrix
        let attQNorm: CohereBufferSlice
        let attKNorm: CohereBufferSlice
        let attOutW: CohereQuantizedMatrix
        let attOutB: CohereBufferSlice?

        let normConv: CohereBufferSlice
        let convPW1W: CohereQuantizedMatrix
        let convPW1B: CohereBufferSlice
        let convDWW: CohereBufferSlice
        let convDWB: CohereBufferSlice
        let convBNScale: CohereBufferSlice
        let convBNShift: CohereBufferSlice
        let convPW2W: CohereQuantizedMatrix
        let convPW2B: CohereBufferSlice

        let normFF2: CohereBufferSlice
        let ff2GateUpW: CohereQuantizedMatrix
        let ff2GateUpB: CohereBufferSlice?
        let ff2DownW: CohereQuantizedMatrix
        let ff2DownB: CohereBufferSlice?
    }

    /// Maximum log-mel frames in a single chunk (matches `CohereAudioFrontEnd.chunkRanges`'s 35 s cap).
    static let maxInputFrames: Int = Int(
        (CohereAudioFrontEnd.maxAudioClipSeconds * Double(CohereAudioFrontEnd.sampleRate)).rounded()
    ) / CohereAudioFrontEnd.hopLength

    let config: CohereConfig.Encoder
    let alignmentConfig: CohereConfig.AlignmentHead?
    let residentScratchBytes: Int
    private let decoderConfig: CohereConfig.Decoder
    private let subsampler: SubsamplerWeights
    private let blocks: [BlockWeights]
    private let finalNorm: CohereBufferSlice
    private let bridgeW: CohereBufferSlice
    private let crossKVW: CohereBufferSlice
    private let crossKNorm: CohereBufferSlice
    private let scratch: Scratch

    // Prebuilt compute pipelines.
    private let f32ToBF16PSO: MTLComputePipelineState
    private let conv2dS2SiLUPSO: MTLComputePipelineState
    private let dwConv2dS2PSO: MTLComputePipelineState
    private let siluInplacePSO: MTLComputePipelineState
    private let flattenPSO: MTLComputePipelineState
    private let rmsNormPSO: MTLComputePipelineState
    private let biasSwiGLUPSO: MTLComputePipelineState
    private let qkvPrepPSO: MTLComputePipelineState
    private let attentionPSO: MTLComputePipelineState
    private let gluDepthwisePSO: MTLComputePipelineState
    private let crossKVPrepPSO: MTLComputePipelineState
    private let gemmPSOs: [CohereGEMMKey: MTLComputePipelineState]
    private let gemmQ8PSOs: [CohereGEMMKey: MTLComputePipelineState]

    static func supports(_ config: CohereConfig) -> Bool {
        let enc = config.encoder
        let dec = config.decoder
        guard enc.layers > 0,
              enc.hiddenSize > 0,
              enc.intermediateSize > 0,
              enc.melBins > 0,
              enc.subsamplingConvChannels > 0,
              enc.subsamplingConvKernelSize == 3,
              enc.subsamplingConvStride == 2,
              enc.subsamplingFactor >= 2,
              (enc.subsamplingFactor & (enc.subsamplingFactor - 1)) == 0,
              enc.subsamplingStages >= 1,
              enc.subsampledLength(enc.melBins) > 0,
              enc.subsampledLength(Self.maxInputFrames) > 0,
              enc.heads > 0,
              enc.headDim > 0,
              enc.headDim % 32 == 0,
              enc.headDim <= 256,
              enc.heads * enc.headDim == enc.hiddenSize,
              enc.convKernelSize > 0,
              enc.convKernelSize % 2 == 1,
              dec.layers > 0,
              dec.hiddenSize > 0,
              dec.heads > 0,
              dec.headDim > 0,
              dec.headDim % 32 == 0,
              dec.headDim <= 256
        else {
            return false
        }
        return true
    }

    private static func align256(_ bytes: Int) -> Int {
        (max(bytes, 256) + 255) & ~255
    }

    init(
        config: CohereConfig,
        store: CohereWeightStore,
        device: MTLDevice,
        library: MTLLibrary
    ) throws {
        guard Self.supports(config) else {
            throw CohereError.unsupportedEncoderShape
        }
        self.config = config.encoder
        self.alignmentConfig = config.alignmentHead
        self.decoderConfig = config.decoder

        // Load weight slices.
        let enc = config.encoder
        let subStages = enc.subsamplingStages
        var subMel = enc.melBins
        for _ in 0 ..< subStages {
            subMel = (subMel + ((enc.subsamplingConvKernelSize - 1) / 2) * 2 - enc.subsamplingConvKernelSize)
                / enc.subsamplingConvStride + 1
        }
        var stages: [SubsamplerStage] = []
        for s in 1 ..< subStages {
            stages.append(SubsamplerStage(
                dwW: try store.slice("enc.sub.dw\(s).w"),
                dwB: store.optionalSlice("enc.sub.dw\(s).b"),
                pwW: try store.slice("enc.sub.pw\(s).w"),
                pwB: store.optionalSlice("enc.sub.pw\(s).b")
            ))
        }
        let sub = SubsamplerWeights(
            conv0W: try store.slice("enc.sub.conv0.w"),
            conv0B: store.optionalSlice("enc.sub.conv0.b"),
            stages: stages,
            outW: try store.slice("enc.sub.out.w"),
            outB: store.optionalSlice("enc.sub.out.b"),
            subMelBins: subMel
        )
        self.subsampler = sub

        var blockList: [BlockWeights] = []
        blockList.reserveCapacity(enc.layers)
        for i in 0 ..< enc.layers {
            let p = "enc.l\(i)"
            blockList.append(BlockWeights(
                normFF1: try store.slice(p + ".norm_ff1"),
                ff1GateUpW: try store.quantizedMatrix(p + ".ff1.gate_up.w"),
                ff1GateUpB: store.optionalSlice(p + ".ff1.gate_up.b"),
                ff1DownW: try store.quantizedMatrix(p + ".ff1.down.w"),
                ff1DownB: store.optionalSlice(p + ".ff1.down.b"),
                normAtt: try store.slice(p + ".norm_att"),
                attQKVW: try store.quantizedMatrix(p + ".att.qkv.w"),
                attQNorm: try store.slice(p + ".att.q_norm"),
                attKNorm: try store.slice(p + ".att.k_norm"),
                attOutW: try store.quantizedMatrix(p + ".att.out.w"),
                attOutB: store.optionalSlice(p + ".att.out.b"),
                normConv: try store.slice(p + ".norm_conv"),
                convPW1W: try store.quantizedMatrix(p + ".conv.pw1.w"),
                convPW1B: try store.slice(p + ".conv.pw1.b"),
                convDWW: try store.slice(p + ".conv.dw.w"),
                convDWB: try store.slice(p + ".conv.dw.b"),
                convBNScale: try store.slice(p + ".conv.bn_scale"),
                convBNShift: try store.slice(p + ".conv.bn_shift"),
                convPW2W: try store.quantizedMatrix(p + ".conv.pw2.w"),
                convPW2B: try store.slice(p + ".conv.pw2.b"),
                normFF2: try store.slice(p + ".norm_ff2"),
                ff2GateUpW: try store.quantizedMatrix(p + ".ff2.gate_up.w"),
                ff2GateUpB: store.optionalSlice(p + ".ff2.gate_up.b"),
                ff2DownW: try store.quantizedMatrix(p + ".ff2.down.w"),
                ff2DownB: store.optionalSlice(p + ".ff2.down.b")
            ))
        }
        self.blocks = blockList
        self.finalNorm = try store.slice("enc.final_norm")
        self.bridgeW = try store.slice("dec.bridge.w")
        self.crossKVW = try store.slice("dec.cross_kv.w")
        self.crossKNorm = try store.slice("dec.cross_k_norm")

        // Build all compute pipeline states upfront.
        func makePSO(_ name: String, constants: MTLFunctionConstantValues? = nil) throws -> MTLComputePipelineState {
            let fn: MTLFunction
            if let constants {
                fn = try library.makeFunction(name: name, constantValues: constants)
            } else if let plain = library.makeFunction(name: name) {
                fn = plain
            } else {
                throw CohereError.metalPipelineCreationFailed("missing function \(name)")
            }
            return try device.makeComputePipelineState(function: fn)
        }

        self.f32ToBF16PSO = try makePSO("cohere_f32_to_bf16")
        self.siluInplacePSO = try makePSO("cohere_silu_inplace")
        self.flattenPSO = try makePSO("cohere_subsampler_flatten")

        let conv0Const = MTLFunctionConstantValues()
        var hasConv0Bias = sub.conv0B != nil
        conv0Const.setConstantValue(&hasConv0Bias, type: .bool, index: 2)
        self.conv2dS2SiLUPSO = try makePSO("cohere_conv2d_s2_silu", constants: conv0Const)

        let dwConst = MTLFunctionConstantValues()
        var hasDWBias = sub.stages.first?.dwB != nil
        dwConst.setConstantValue(&hasDWBias, type: .bool, index: 2)
        self.dwConv2dS2PSO = try makePSO("cohere_dw_conv2d_s2", constants: dwConst)

        let normConst = MTLFunctionConstantValues()
        var encC = Int32(enc.hiddenSize)
        var encEps = enc.rmsNormEps
        normConst.setConstantValue(&encC, type: .int, index: 4)
        normConst.setConstantValue(&encEps, type: .float, index: 8)
        self.rmsNormPSO = try makePSO("cohere_enc_rmsnorm", constants: normConst)

        let swiConst = MTLFunctionConstantValues()
        var encI = Int32(enc.intermediateSize)
        var hasMLPBias = enc.mlpBias
        swiConst.setConstantValue(&encI, type: .int, index: 4)
        swiConst.setConstantValue(&hasMLPBias, type: .bool, index: 2)
        self.biasSwiGLUPSO = try makePSO("cohere_enc_bias_swiglu", constants: swiConst)

        let qkvConst = MTLFunctionConstantValues()
        var encHeads = Int32(enc.heads)
        var encHeadDim = Int32(enc.headDim)
        var encLog2Base = Float(log2(Double(enc.ropeTheta)))
        qkvConst.setConstantValue(&encHeads, type: .int, index: 6)
        qkvConst.setConstantValue(&encHeadDim, type: .int, index: 7)
        qkvConst.setConstantValue(&encEps, type: .float, index: 8)
        qkvConst.setConstantValue(&encLog2Base, type: .float, index: 9)
        self.qkvPrepPSO = try makePSO("cohere_enc_qkv_prep", constants: qkvConst)

        let attConst = MTLFunctionConstantValues()
        attConst.setConstantValue(&encHeads, type: .int, index: 6)
        attConst.setConstantValue(&encHeadDim, type: .int, index: 7)
        self.attentionPSO = try makePSO("cohere_enc_attention", constants: attConst)

        let gluConst = MTLFunctionConstantValues()
        var encKS = Int32(enc.convKernelSize)
        gluConst.setConstantValue(&encC, type: .int, index: 4)
        gluConst.setConstantValue(&encKS, type: .int, index: 5)
        self.gluDepthwisePSO = try makePSO("cohere_enc_glu_depthwise", constants: gluConst)

        let crossConst = MTLFunctionConstantValues()
        var decHeads = Int32(config.decoder.heads)
        var decHeadDim = Int32(config.decoder.headDim)
        var decEps = config.decoder.rmsNormEps
        crossConst.setConstantValue(&decHeads, type: .int, index: 6)
        crossConst.setConstantValue(&decHeadDim, type: .int, index: 7)
        crossConst.setConstantValue(&decEps, type: .float, index: 8)
        self.crossKVPrepPSO = try makePSO("cohere_dec_cross_kv_prep", constants: crossConst)

        // Prebuild all GEMM specializations used by subsampler, encoder blocks, and decoder cross-KV.
        let subC = enc.subsamplingConvChannels
        let hasPWBias = sub.stages.first?.pwB != nil
        let hasSubOutBias = sub.outB != nil
        let h = enc.hiddenSize
        let inter = enc.intermediateSize
        let dh = config.decoder.hiddenSize
        let crossOutDim = config.decoder.layers * 2 * config.decoder.heads * config.decoder.headDim

        let denseOnlySpecs: [GEMMSpec] = [
            GEMMSpec(k: subC, n: subC, bias: hasPWBias, res: false),
            GEMMSpec(k: subC * subMel, n: h, bias: hasSubOutBias, res: false),
            GEMMSpec(k: h, n: dh, bias: false, res: false),
            GEMMSpec(k: dh, n: crossOutDim, bias: false, res: false),
        ]
        let blockSpecs: [GEMMSpec] = [
            GEMMSpec(k: h, n: 2 * inter, bias: false, res: false),
            GEMMSpec(k: inter, n: h, bias: enc.mlpBias, res: true),
            GEMMSpec(k: h, n: 3 * h, bias: false, res: false),
            GEMMSpec(k: h, n: h, bias: enc.attentionOutputBias, res: true),
            GEMMSpec(k: h, n: 2 * h, bias: false, res: false),
            GEMMSpec(k: h, n: h, bias: true, res: true),
        ]

        func buildGEMMPSOs(specs: [GEMMSpec], m8Name: String, m16Name: String) throws -> [CohereGEMMKey: MTLComputePipelineState] {
            var map: [CohereGEMMKey: MTLComputePipelineState] = [:]
            for spec in specs {
                for mTile in [8, 16] {
                    let key = CohereGEMMKey(mTile: mTile, k: spec.k, n: spec.n, bias: spec.bias, res: spec.res)
                    if map[key] != nil { continue }
                    let cv = MTLFunctionConstantValues()
                    var kv = Int32(spec.k)
                    var nv = Int32(spec.n)
                    var bv = spec.bias
                    var rv = spec.res
                    cv.setConstantValue(&kv, type: .int, index: 0)
                    cv.setConstantValue(&nv, type: .int, index: 1)
                    cv.setConstantValue(&bv, type: .bool, index: 2)
                    cv.setConstantValue(&rv, type: .bool, index: 3)
                    map[key] = try makePSO(mTile == 8 ? m8Name : m16Name, constants: cv)
                }
            }
            return map
        }

        self.gemmPSOs = try buildGEMMPSOs(
            specs: denseOnlySpecs,
            m8Name: "cohere_enc_gemm_m8",
            m16Name: "cohere_enc_gemm_m16"
        )
        self.gemmQ8PSOs = try buildGEMMPSOs(
            specs: blockSpecs,
            m8Name: "cohere_enc_gemm_q8_m8",
            m16Name: "cohere_enc_gemm_q8_m16"
        )

        // Preallocate one reusable scratch set sized for the 35 s chunk cap so
        // `encodeAndBuildCrossKV` never allocates GPU buffers per chunk.
        let maxFrames = Self.maxInputFrames
        let maxEncoded = enc.subsampledLength(maxFrames)
        let melBins = enc.melBins

        func makeBuf(_ bytes: Int) throws -> MTLBuffer {
            let sz = Self.align256(bytes)
            guard let buf = device.makeBuffer(length: sz, options: .storageModeShared) else {
                throw CohereError.bufferAllocationFailed(sz)
            }
            return buf
        }

        let hiddenBytes = maxEncoded * h * 2
        let hiddenABuf = try makeBuf(hiddenBytes)
        let hiddenBBuf = try makeBuf(hiddenBytes)
        let timingCaptureBuf: MTLBuffer? = config.alignmentHead != nil ? try makeBuf(hiddenBytes) : nil
        let boundaryCaptureBuf: MTLBuffer? = config.alignmentHead != nil ? try makeBuf(hiddenBytes) : nil

        // Stage 1 (subsampler) layout inside `workspace`.
        var s1Cursor = 0
        func bump1(_ bytes: Int) -> (offset: Int, length: Int) {
            let off = s1Cursor
            let len = Self.align256(bytes)
            s1Cursor += len
            return (off, len)
        }
        let featF32Span = bump1(maxFrames * melBins * 4)
        let featBF16Span = bump1(maxFrames * melBins * 2)
        let s0H = (maxFrames - 1) / 2 + 1
        let s0W = (melBins - 1) / 2 + 1
        let subASpan = bump1(s0H * s0W * subC * 2)
        let s1H = (s0H - 1) / 2 + 1
        let s1W = (s0W - 1) / 2 + 1
        let subBBytes = max(s1H * s1W * subC * 2, maxEncoded * subMel * subC * 2, s0H * 16)
        let subBSpan = bump1(subBBytes)

        // Stage 2 (Conformer blocks) layout inside `workspace` (aliases Stage 1).
        var s2Cursor = 0
        func bump2(_ bytes: Int) -> (offset: Int, length: Int) {
            let off = s2Cursor
            let len = Self.align256(bytes)
            s2Cursor += len
            return (off, len)
        }
        let normSpan = bump2(maxEncoded * h * 2)
        let wideSpan = bump2(maxEncoded * max(2 * inter, 3 * h) * 2)
        let midSpan = bump2(maxEncoded * max(inter, h) * 2)
        let qSpan = bump2(maxEncoded * h * 2)
        let kSpan = bump2(maxEncoded * h * 2)
        let vSpan = bump2(maxEncoded * h * 2)

        // Stage 3 (cross-KV) layout inside `workspace` (aliases Stages 1 & 2).
        var s3Cursor = 0
        func bump3(_ bytes: Int) -> (offset: Int, length: Int) {
            let off = s3Cursor
            let len = Self.align256(bytes)
            s3Cursor += len
            return (off, len)
        }
        let bridgeSpan = bump3(maxEncoded * dh * 2)
        let stackedCrossSpan = bump3(maxEncoded * crossOutDim * 2)
        let maxKVBytes = config.decoder.layers * config.decoder.heads * maxEncoded * config.decoder.headDim * 2
        let crossKeySpan = bump3(maxKVBytes)
        let crossValueSpan = bump3(maxKVBytes)

        let workspaceBytes = max(s1Cursor, s2Cursor, s3Cursor)
        let workspace = try makeBuf(workspaceBytes)
        func sliceOf(_ buf: MTLBuffer, _ span: (offset: Int, length: Int)) -> CohereBufferSlice {
            CohereBufferSlice(buffer: buf, offset: span.offset, length: span.length, shape: [])
        }

        let totalScratchBytes = hiddenABuf.length + hiddenBBuf.length
            + (timingCaptureBuf?.length ?? 0) + (boundaryCaptureBuf?.length ?? 0)
            + workspace.length
        self.scratch = Scratch(
            hiddenA: CohereBufferSlice(buffer: hiddenABuf, offset: 0, length: hiddenABuf.length, shape: []),
            hiddenB: CohereBufferSlice(buffer: hiddenBBuf, offset: 0, length: hiddenBBuf.length, shape: []),
            timingCapture: timingCaptureBuf.map { CohereBufferSlice(buffer: $0, offset: 0, length: $0.length, shape: []) },
            boundaryCapture: boundaryCaptureBuf.map { CohereBufferSlice(buffer: $0, offset: 0, length: $0.length, shape: []) },
            workspace: workspace,
            featF32: sliceOf(workspace, featF32Span),
            featBF16: sliceOf(workspace, featBF16Span),
            subA: sliceOf(workspace, subASpan),
            subB: sliceOf(workspace, subBSpan),
            normBuf: sliceOf(workspace, normSpan),
            wideBuf: sliceOf(workspace, wideSpan),
            midBuf: sliceOf(workspace, midSpan),
            qBuf: sliceOf(workspace, qSpan),
            kBuf: sliceOf(workspace, kSpan),
            vBuf: sliceOf(workspace, vSpan),
            bridgeBuf: sliceOf(workspace, bridgeSpan),
            stackedCross: sliceOf(workspace, stackedCrossSpan),
            crossKeys: sliceOf(workspace, crossKeySpan),
            crossValues: sliceOf(workspace, crossValueSpan),
            residentBytes: totalScratchBytes
        )
        self.residentScratchBytes = totalScratchBytes
    }

    /// Runs the full encoder pass (subsampler + N Conformer blocks + final norm) and
    /// computes the decoder's per-layer cross-attention keys and values for `validFrames`
    /// log-mel frames (`features` row-major `(frames, melBins)` Float32).
    ///
    /// Returns `(keys, values)`, each `(layers, H, encodedFrames, D)` bf16, backed by
    /// the preallocated scratch workspace (valid until the next call) and timing splits.
    func encodeAndBuildCrossKV(
        features: [Float],
        validFrames: Int,
        commandQueue: MTLCommandQueue,
        captureTiming: Bool = false
    ) throws -> EncodedCrossKV {
        try Task.checkCancellation()
        guard validFrames <= Self.maxInputFrames else {
            throw CohereError.metalCommandFailed(
                "chunk length \(validFrames) frames exceeds preallocated cap \(Self.maxInputFrames)"
            )
        }
        let encStart = CFAbsoluteTimeGetCurrent()
        let melBins = config.melBins
        let subC = config.subsamplingConvChannels
        let hidden = config.hiddenSize
        let inter = config.intermediateSize
        let encodedFrames = config.subsampledLength(validFrames)
        let featCount = validFrames * melBins
        guard features.count >= featCount else {
            throw CohereError.metalCommandFailed(
                "feature buffer too small (\(features.count) < \(featCount))"
            )
        }

        let hiddenA = scratch.hiddenA
        let hiddenB = scratch.hiddenB

        // 1. Subsampler command buffer.
        try autoreleasepool {
            let featF32 = scratch.featF32
            let featBF16 = scratch.featBF16
            let subA = scratch.subA
            let subB = scratch.subB

            features.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(featF32.buffer.contents().advanced(by: featF32.offset), src, featCount * 4)
                }
            }

            var curH = validFrames
            var curW = melBins
            let s0H = (curH - 1) / 2 + 1
            let s0W = (curW - 1) / 2 + 1

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder()
            else {
                throw CohereError.metalCommandFailed("failed to create subsampler command buffer")
            }

            // f32 -> bf16
            var uCount = UInt32(featCount)
            enc.setComputePipelineState(f32ToBF16PSO)
            enc.setBuffer(featF32.buffer, offset: featF32.offset, index: 0)
            enc.setBuffer(featBF16.buffer, offset: featBF16.offset, index: 1)
            enc.setBytes(&uCount, length: 4, index: 2)
            dispatch1D(enc, count: featCount, pso: f32ToBF16PSO)

            // Stage 0: conv2d 3x3 s2 + bias + SiLU -> subA
            var p0 = CohereConv2dParams(
                hIn: Int32(curH), wIn: Int32(curW), hOut: Int32(s0H), wOut: Int32(s0W), cOut: Int32(subC)
            )
            enc.setComputePipelineState(conv2dS2SiLUPSO)
            enc.setBuffer(featBF16.buffer, offset: featBF16.offset, index: 0)
            enc.setBuffer(subsampler.conv0W.buffer, offset: subsampler.conv0W.offset, index: 1)
            let c0b = subsampler.conv0B ?? subsampler.conv0W
            enc.setBuffer(c0b.buffer, offset: c0b.offset, index: 2)
            enc.setBuffer(subA.buffer, offset: subA.offset, index: 3)
            enc.setBytes(&p0, length: MemoryLayout<CohereConv2dParams>.size, index: 4)
            dispatch3D(enc, x: subC, y: s0W, z: s0H, tgX: 32, tgY: 4, tgZ: 1)

            curH = s0H
            curW = s0W

            // Stages 1..subsamplingStages-1: depthwise 3x3 s2 -> pointwise 1x1 GEMM -> SiLU
            for stage in subsampler.stages {
                let nextH = (curH - 1) / 2 + 1
                let nextW = (curW - 1) / 2 + 1
                var pd = CohereConv2dParams(
                    hIn: Int32(curH), wIn: Int32(curW), hOut: Int32(nextH), wOut: Int32(nextW), cOut: Int32(subC)
                )
                enc.setComputePipelineState(dwConv2dS2PSO)
                enc.setBuffer(subA.buffer, offset: subA.offset, index: 0)
                enc.setBuffer(stage.dwW.buffer, offset: stage.dwW.offset, index: 1)
                let dwb = stage.dwB ?? stage.dwW
                enc.setBuffer(dwb.buffer, offset: dwb.offset, index: 2)
                enc.setBuffer(subB.buffer, offset: subB.offset, index: 3)
                enc.setBytes(&pd, length: MemoryLayout<CohereConv2dParams>.size, index: 4)
                dispatch3D(enc, x: subC, y: nextW, z: nextH, tgX: 32, tgY: 4, tgZ: 1)

                // Pointwise 1x1 as GEMM: (nextH * nextW, subC) @ (subC, subC)^T -> subA
                let rows = nextH * nextW
                try encodeGEMM(
                    enc, x: subB, w: stage.pwW, bias: stage.pwB, res: nil, y: subA,
                    m: rows, k: subC, n: subC
                )

                // In-place SiLU
                var siluCount = UInt32(rows * subC)
                enc.setComputePipelineState(siluInplacePSO)
                enc.setBuffer(subA.buffer, offset: subA.offset, index: 0)
                enc.setBytes(&siluCount, length: 4, index: 1)
                dispatch1D(enc, count: rows * subC, pso: siluInplacePSO)

                curH = nextH
                curW = nextW
            }

            // Flatten (H, W, C) -> (H, C * W) into subB, then linear out -> hiddenA
            var fp = CohereFlattenParams(h: Int32(curH), w: Int32(curW), c: Int32(subC))
            enc.setComputePipelineState(flattenPSO)
            enc.setBuffer(subA.buffer, offset: subA.offset, index: 0)
            enc.setBuffer(subB.buffer, offset: subB.offset, index: 1)
            enc.setBytes(&fp, length: MemoryLayout<CohereFlattenParams>.size, index: 2)
            dispatch3D(enc, x: subC, y: curW, z: curH, tgX: 32, tgY: 4, tgZ: 1)

            try encodeGEMM(
                enc, x: subB, w: subsampler.outW, bias: subsampler.outB, res: nil, y: hiddenA,
                m: curH, k: subC * subsampler.subMelBins, n: hidden
            )

            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error {
                throw CohereError.metalCommandFailed("subsampler: \(error.localizedDescription)")
            }
        }

        try Task.checkCancellation()

        // 2. Encode all Conformer blocks + final norm in one command buffer.
        return try autoreleasepool {
            let normBuf = scratch.normBuf
            let wideBuf = scratch.wideBuf
            let midBuf = scratch.midBuf
            let qBuf = scratch.qBuf
            let kBuf = scratch.kBuf
            let vBuf = scratch.vBuf

            guard let cmd = commandQueue.makeCommandBuffer(),
                  var enc = cmd.makeComputeCommandEncoder()
            else {
                throw CohereError.metalCommandFailed("failed to create encoder command buffer")
            }

            let shouldCapture = captureTiming
                && alignmentConfig != nil
                && scratch.timingCapture != nil
                && scratch.boundaryCapture != nil
            let timingLayer = alignmentConfig?.wordTimestampLayer ?? -1
            let boundaryLayer = alignmentConfig?.wordBoundaryLayer ?? -1
            let captureBytes = encodedFrames * hidden * 2

            var xBuf = hiddenA
            var outBuf = hiddenB
            var mVal = Int32(encodedFrames)

            for (blockIndex, block) in blocks.enumerated() {
                // --- Feed-forward 1 ---
                encodeRMSNorm(enc, x: xBuf, w: block.normFF1, y: normBuf, m: encodedFrames)
                try encodeGEMM(enc, x: normBuf, w: block.ff1GateUpW, bias: nil, res: nil, y: wideBuf, m: encodedFrames, k: hidden, n: 2 * inter)
                encodeBiasSwiGLU(enc, p: wideBuf, bias: block.ff1GateUpB ?? block.normFF1, y: midBuf, m: encodedFrames)
                try encodeGEMM(enc, x: midBuf, w: block.ff1DownW, bias: block.ff1DownB, res: xBuf, y: outBuf, m: encodedFrames, k: inter, n: hidden)
                swap(&xBuf, &outBuf)

                // --- Self-Attention ---
                encodeRMSNorm(enc, x: xBuf, w: block.normAtt, y: normBuf, m: encodedFrames)
                try encodeGEMM(enc, x: normBuf, w: block.attQKVW, bias: nil, res: nil, y: wideBuf, m: encodedFrames, k: hidden, n: 3 * hidden)

                enc.setComputePipelineState(qkvPrepPSO)
                enc.setBuffer(wideBuf.buffer, offset: wideBuf.offset, index: 0)
                enc.setBuffer(block.attQNorm.buffer, offset: block.attQNorm.offset, index: 1)
                enc.setBuffer(block.attKNorm.buffer, offset: block.attKNorm.offset, index: 2)
                enc.setBuffer(qBuf.buffer, offset: qBuf.offset, index: 3)
                enc.setBuffer(kBuf.buffer, offset: kBuf.offset, index: 4)
                enc.setBuffer(vBuf.buffer, offset: vBuf.offset, index: 5)
                enc.setBytes(&mVal, length: 4, index: 6)
                enc.dispatchThreadgroups(
                    MTLSize(width: encodedFrames, height: config.heads, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 96, height: 1, depth: 1)
                )

                enc.setComputePipelineState(attentionPSO)
                enc.setBuffer(qBuf.buffer, offset: qBuf.offset, index: 0)
                enc.setBuffer(kBuf.buffer, offset: kBuf.offset, index: 1)
                enc.setBuffer(vBuf.buffer, offset: vBuf.offset, index: 2)
                enc.setBuffer(midBuf.buffer, offset: midBuf.offset, index: 3)
                enc.setBytes(&mVal, length: 4, index: 4)
                enc.dispatchThreadgroups(
                    MTLSize(width: (encodedFrames + 3) / 4, height: config.heads, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )

                try encodeGEMM(enc, x: midBuf, w: block.attOutW, bias: block.attOutB, res: xBuf, y: outBuf, m: encodedFrames, k: hidden, n: hidden)
                swap(&xBuf, &outBuf)

                // --- Convolution module ---
                encodeRMSNorm(enc, x: xBuf, w: block.normConv, y: normBuf, m: encodedFrames)
                try encodeGEMM(enc, x: normBuf, w: block.convPW1W, bias: nil, res: nil, y: wideBuf, m: encodedFrames, k: hidden, n: 2 * hidden)

                enc.setComputePipelineState(gluDepthwisePSO)
                enc.setBuffer(wideBuf.buffer, offset: wideBuf.offset, index: 0)
                enc.setBuffer(block.convPW1B.buffer, offset: block.convPW1B.offset, index: 1)
                enc.setBuffer(block.convDWW.buffer, offset: block.convDWW.offset, index: 2)
                enc.setBuffer(block.convDWB.buffer, offset: block.convDWB.offset, index: 3)
                enc.setBuffer(block.convBNScale.buffer, offset: block.convBNScale.offset, index: 4)
                enc.setBuffer(block.convBNShift.buffer, offset: block.convBNShift.offset, index: 5)
                enc.setBuffer(midBuf.buffer, offset: midBuf.offset, index: 6)
                enc.setBytes(&mVal, length: 4, index: 7)
                let tgC = min(hidden, 256)
                enc.dispatchThreadgroups(
                    MTLSize(width: (hidden + tgC - 1) / tgC, height: encodedFrames, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgC, height: 1, depth: 1)
                )

                try encodeGEMM(enc, x: midBuf, w: block.convPW2W, bias: block.convPW2B, res: xBuf, y: outBuf, m: encodedFrames, k: hidden, n: hidden)
                swap(&xBuf, &outBuf)

                // --- Feed-forward 2 ---
                encodeRMSNorm(enc, x: xBuf, w: block.normFF2, y: normBuf, m: encodedFrames)
                try encodeGEMM(enc, x: normBuf, w: block.ff2GateUpW, bias: nil, res: nil, y: wideBuf, m: encodedFrames, k: hidden, n: 2 * inter)
                encodeBiasSwiGLU(enc, p: wideBuf, bias: block.ff2GateUpB ?? block.normFF2, y: midBuf, m: encodedFrames)
                try encodeGEMM(enc, x: midBuf, w: block.ff2DownW, bias: block.ff2DownB, res: xBuf, y: outBuf, m: encodedFrames, k: inter, n: hidden)
                swap(&xBuf, &outBuf)

                if shouldCapture && (blockIndex == timingLayer || blockIndex == boundaryLayer) {
                    enc.endEncoding()
                    guard let blit = cmd.makeBlitCommandEncoder() else {
                        throw CohereError.metalCommandFailed("failed to create timing capture blit encoder")
                    }
                    if blockIndex == timingLayer, let dst = scratch.timingCapture {
                        blit.copy(
                            from: xBuf.buffer, sourceOffset: xBuf.offset,
                            to: dst.buffer, destinationOffset: dst.offset,
                            size: captureBytes
                        )
                    }
                    if blockIndex == boundaryLayer, let dst = scratch.boundaryCapture {
                        blit.copy(
                            from: xBuf.buffer, sourceOffset: xBuf.offset,
                            to: dst.buffer, destinationOffset: dst.offset,
                            size: captureBytes
                        )
                    }
                    blit.endEncoding()
                    guard let nextEnc = cmd.makeComputeCommandEncoder() else {
                        throw CohereError.metalCommandFailed("failed to resume encoder compute encoder")
                    }
                    enc = nextEnc
                }
            }

            // Final encoder RMSNorm -> outBuf
            encodeRMSNorm(enc, x: xBuf, w: finalNorm, y: outBuf, m: encodedFrames)

            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error {
                throw CohereError.metalCommandFailed("encoder blocks: \(error.localizedDescription)")
            }

            try Task.checkCancellation()

            let timingActivations: CohereWindowActivations?
            if shouldCapture, let tCap = scratch.timingCapture, let bCap = scratch.boundaryCapture {
                let elemCount = encodedFrames * hidden
                let timingF32 = Self.readBF16SliceAsFloat32(tCap, count: elemCount)
                let boundaryF32 = Self.readBF16SliceAsFloat32(bCap, count: elemCount)
                timingActivations = CohereWindowActivations(
                    timingHidden: timingF32,
                    boundaryHidden: boundaryF32,
                    encoderFrames: encodedFrames,
                    hiddenSize: hidden,
                    features: features,
                    melFrames: features.count / melBins,
                    melBins: melBins,
                    validFrames: validFrames
                )
            } else {
                timingActivations = nil
            }

            let encoderSeconds = CFAbsoluteTimeGetCurrent() - encStart
            let crossStart = CFAbsoluteTimeGetCurrent()

            // 3. Build decoder cross-attention keys and values from encoder output `outBuf`.
            let decH = decoderConfig.hiddenSize
            let decLayers = decoderConfig.layers
            let decHeads = decoderConfig.heads
            let decHeadDim = decoderConfig.headDim
            let crossOutDim = decLayers * 2 * decHeads * decHeadDim

            let bridgeBuf = scratch.bridgeBuf
            let stackedCross = scratch.stackedCross
            let crossKeys = scratch.crossKeys
            let crossValues = scratch.crossValues

            guard let crossCmd = commandQueue.makeCommandBuffer(),
                  let cEnc = crossCmd.makeComputeCommandEncoder()
            else {
                throw CohereError.metalCommandFailed("failed to create cross-KV command buffer")
            }

            try encodeGEMM(cEnc, x: outBuf, w: bridgeW, bias: nil, res: nil, y: bridgeBuf, m: encodedFrames, k: hidden, n: decH)
            try encodeGEMM(cEnc, x: bridgeBuf, w: crossKVW, bias: nil, res: nil, y: stackedCross, m: encodedFrames, k: decH, n: crossOutDim)

            var cp = CohereCrossKVPrepParams(
                frames: Int32(encodedFrames),
                totalHeadsPerFrame: Int32(2 * decLayers * decHeads)
            )
            cEnc.setComputePipelineState(crossKVPrepPSO)
            cEnc.setBuffer(stackedCross.buffer, offset: stackedCross.offset, index: 0)
            cEnc.setBuffer(crossKNorm.buffer, offset: crossKNorm.offset, index: 1)
            cEnc.setBuffer(crossKeys.buffer, offset: crossKeys.offset, index: 2)
            cEnc.setBuffer(crossValues.buffer, offset: crossValues.offset, index: 3)
            cEnc.setBytes(&cp, length: MemoryLayout<CohereCrossKVPrepParams>.size, index: 4)
            cEnc.dispatchThreadgroups(
                MTLSize(width: encodedFrames, height: decHeads, depth: decLayers),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
            )

            cEnc.endEncoding()
            crossCmd.commit()
            crossCmd.waitUntilCompleted()
            if let error = crossCmd.error {
                throw CohereError.metalCommandFailed("cross KV: \(error.localizedDescription)")
            }

            let crossKVSeconds = CFAbsoluteTimeGetCurrent() - crossStart
            return EncodedCrossKV(
                keys: crossKeys,
                values: crossValues,
                encodedFrames: encodedFrames,
                encoderSeconds: encoderSeconds,
                crossKVSeconds: crossKVSeconds,
                timingActivations: timingActivations
            )
        }
    }

    private static func readBF16SliceAsFloat32(_ slice: CohereBufferSlice, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        let ptr = slice.buffer.contents().advanced(by: slice.offset).assumingMemoryBound(to: UInt16.self)
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            for i in 0 ..< count {
                base[i] = CohereBFloat16.toFloat(ptr[i])
            }
        }
        return out
    }

    // MARK: - Dispatch helpers

    private func encodeGEMM(
        _ enc: MTLComputeCommandEncoder,
        x: CohereBufferSlice,
        w: CohereQuantizedMatrix,
        bias: CohereBufferSlice?,
        res: CohereBufferSlice?,
        y: CohereBufferSlice,
        m: Int,
        k: Int,
        n: Int
    ) throws {
        let tm = m <= 100 ? 8 : 16
        let tn = 32
        let key = CohereGEMMKey(mTile: tm, k: k, n: n, bias: bias != nil, res: res != nil)
        guard let pso = gemmQ8PSOs[key] else {
            throw CohereError.metalPipelineCreationFailed("missing Q8 GEMM pipeline \(key)")
        }
        var m32 = Int32(m)
        enc.setComputePipelineState(pso)
        enc.setBuffer(x.buffer, offset: x.offset, index: 0)
        enc.setBuffer(w.wq.buffer, offset: w.wq.offset, index: 1)
        enc.setBuffer(w.scales.buffer, offset: w.scales.offset, index: 2)
        let bSlice = bias ?? x
        enc.setBuffer(bSlice.buffer, offset: bSlice.offset, index: 3)
        let rSlice = res ?? x
        enc.setBuffer(rSlice.buffer, offset: rSlice.offset, index: 4)
        enc.setBuffer(y.buffer, offset: y.offset, index: 5)
        enc.setBytes(&m32, length: 4, index: 6)
        enc.dispatchThreadgroups(
            MTLSize(width: (n + tn - 1) / tn, height: (m + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
        )
    }

    private func encodeGEMM(
        _ enc: MTLComputeCommandEncoder,
        x: CohereBufferSlice,
        w: CohereBufferSlice,
        bias: CohereBufferSlice?,
        res: CohereBufferSlice?,
        y: CohereBufferSlice,
        m: Int,
        k: Int,
        n: Int
    ) throws {
        let tm = m <= 100 ? 8 : 16
        let tn = 32
        let key = CohereGEMMKey(mTile: tm, k: k, n: n, bias: bias != nil, res: res != nil)
        guard let pso = gemmPSOs[key] else {
            throw CohereError.metalPipelineCreationFailed("missing GEMM pipeline \(key)")
        }
        var m32 = Int32(m)
        enc.setComputePipelineState(pso)
        enc.setBuffer(x.buffer, offset: x.offset, index: 0)
        enc.setBuffer(w.buffer, offset: w.offset, index: 1)
        let bSlice = bias ?? w
        enc.setBuffer(bSlice.buffer, offset: bSlice.offset, index: 2)
        let rSlice = res ?? w
        enc.setBuffer(rSlice.buffer, offset: rSlice.offset, index: 3)
        enc.setBuffer(y.buffer, offset: y.offset, index: 4)
        enc.setBytes(&m32, length: 4, index: 5)
        enc.dispatchThreadgroups(
            MTLSize(width: (n + tn - 1) / tn, height: (m + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
        )
    }

    private func encodeRMSNorm(
        _ enc: MTLComputeCommandEncoder,
        x: CohereBufferSlice,
        w: CohereBufferSlice,
        y: CohereBufferSlice,
        m: Int
    ) {
        var m32 = Int32(m)
        enc.setComputePipelineState(rmsNormPSO)
        enc.setBuffer(x.buffer, offset: x.offset, index: 0)
        enc.setBuffer(w.buffer, offset: w.offset, index: 1)
        enc.setBuffer(y.buffer, offset: y.offset, index: 2)
        enc.setBytes(&m32, length: 4, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: m, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encodeBiasSwiGLU(
        _ enc: MTLComputeCommandEncoder,
        p: CohereBufferSlice,
        bias: CohereBufferSlice,
        y: CohereBufferSlice,
        m: Int
    ) {
        var m32 = Int32(m)
        enc.setComputePipelineState(biasSwiGLUPSO)
        enc.setBuffer(p.buffer, offset: p.offset, index: 0)
        enc.setBuffer(bias.buffer, offset: bias.offset, index: 1)
        enc.setBuffer(y.buffer, offset: y.offset, index: 2)
        enc.setBytes(&m32, length: 4, index: 3)
        let tgX = min(config.intermediateSize, 256)
        enc.dispatchThreadgroups(
            MTLSize(width: (config.intermediateSize + tgX - 1) / tgX, height: m, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgX, height: 1, depth: 1)
        )
    }

    private func dispatch1D(_ enc: MTLComputeCommandEncoder, count: Int, pso: MTLComputePipelineState) {
        let tg = min(256, pso.maxTotalThreadsPerThreadgroup)
        enc.dispatchThreadgroups(
            MTLSize(width: (count + tg - 1) / tg, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1)
        )
    }

    private func dispatch3D(
        _ enc: MTLComputeCommandEncoder,
        x: Int,
        y: Int,
        z: Int,
        tgX: Int,
        tgY: Int,
        tgZ: Int
    ) {
        enc.dispatchThreadgroups(
            MTLSize(width: (x + tgX - 1) / tgX, height: (y + tgY - 1) / tgY, depth: (z + tgZ - 1) / tgZ),
            threadsPerThreadgroup: MTLSize(width: tgX, height: tgY, depth: tgZ)
        )
    }
}
