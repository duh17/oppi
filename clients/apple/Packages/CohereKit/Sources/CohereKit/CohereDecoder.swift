// Cohere Transcribe 2 — Transformer decoder Metal 4 runtime (per-row int8 weights).
//
// Port of Yuwp's decoder (`CohereDecoder`, `CohereDecoderKernels`: the per-row int8
// step and prompt prefill it took from cohere-metal 03ee5b8) and greedy loop
// (`CohereTranscriber.greedyDecode`; the repetition stop grows its `isRepeating`)
// onto Metal 4 without MLX.
//
// Runs the prompt in one prefill pass (each matrix read once for every prompt
// token), then the greedy generation loop through the single-token step kernels,
// with 4-step GPU lookahead and repetition detection. The self-attention cache is
// one contiguous `(layers, keyValueHeads, maxSequenceLength, headDim)` pair of
// buffers written in place; the cross-attention keys and values arrive contiguous
// `(layers, heads, frames, headDim)` from the encoder runner.

import Foundation
import Metal

final class CohereDecoderRunner: @unchecked Sendable {
    static let maxSequenceLengthCap = 512
    static let decodeLookahead = 4
    private static let attentionSimdgroups = 32
    private static let matvecSimdgroups = 2
    private static let argmaxSimdgroups = 8
    /// Prefill product tiles: 2 simdgroups of 2 weight rows, 8 tokens.
    private static let prefillRowsPerThreadgroup = 4
    private static let prefillTokensPerThreadgroup = 8
    /// Stride in bytes per token slot in `tokensBuf` (16-byte aligned).
    private static let tokenSlotStride = 16
    /// Stride in bytes per slot in `positionsBuf` (`[first position, frames, tokens]`, 16-byte aligned).
    private static let posSlotStride = 16
    /// Output slots whose scoring partials can be in flight at once (the lookahead plus the one read).
    private static let scoreRing = decodeLookahead + 2

    private struct LayerWeights {
        let selfNorm: CohereBufferSlice
        let selfQKV: CohereQuantizedMatrix
        let selfQNorm: CohereBufferSlice
        let selfKNorm: CohereBufferSlice
        let selfO: CohereQuantizedMatrix

        let crossNorm: CohereBufferSlice
        let crossQ: CohereQuantizedMatrix
        let crossQNorm: CohereBufferSlice
        let crossO: CohereQuantizedMatrix

        let ffnNorm: CohereBufferSlice
        let ffnGateUp: CohereQuantizedMatrix
        let ffnDown: CohereQuantizedMatrix
    }

    let config: CohereConfig.Decoder
    let maxSequenceLength: Int
    /// Prompt tokens the prefill buffers hold (the model's prompt template length).
    let maxPromptTokens: Int
    let residentScratchBytes: Int

    private let device: MTLDevice
    private let library: MTLLibrary
    private let vocabSize: Int

    private let embedTable: CohereBufferSlice
    private let lmHead: CohereQuantizedMatrix
    private let finalNorm: CohereBufferSlice
    private let layers: [LayerWeights]

    // Resident scratch + self-attention KV cache buffers (reused across calls). The
    // activation buffers hold `maxPromptTokens` rows for the prefill; a step uses row 0.
    private let cacheKeys: MTLBuffer
    private let cacheValues: MTLBuffer
    private let cacheLayerBytes: Int
    private let hiddenBufA: MTLBuffer
    private let hiddenBufB: MTLBuffer
    private let normBuf: MTLBuffer
    private let qkvBuf: MTLBuffer
    private let attOutBuf: MTLBuffer
    private let gateUpBuf: MTLBuffer
    private let swiGLUBuf: MTLBuffer
    private let tokensBuf: MTLBuffer
    private let positionsBuf: MTLBuffer
    /// Per argmax threadgroup `(logit max, sum of exp(logit - max), RMS factor)` for scored
    /// decodes, one block of `scoreGroups` per ring slot.
    private let scorePartialsBuf: MTLBuffer
    private let scoreGroups: Int
    /// One byte per vocabulary row, all zero: the argmax mask of a decode that suppresses nothing.
    private let noSuppression: MTLBuffer

    // Prebuilt compute pipelines: the step.
    private let embedNormQKVPSO: MTLComputePipelineState
    private let normSelfQKVPSO: MTLComputePipelineState
    private let selfAttentionPSO: MTLComputePipelineState
    private let residualOPSO: MTLComputePipelineState
    private let normCrossQPSO: MTLComputePipelineState
    private let crossAttentionPSO: MTLComputePipelineState
    private let normSwiGLUPSO: MTLComputePipelineState
    private let residualDownPSO: MTLComputePipelineState
    private let normArgmaxPSO: MTLComputePipelineState
    /// Built lazily on the first scored decode so engine load never compiles the scoring kernel.
    private var normArgmaxScorePSO: MTLComputePipelineState?
    // The prefill.
    private let rmsNormRowsPSO: MTLComputePipelineState
    private let prefillQKVPSO: MTLComputePipelineState
    private let prefillOPSO: MTLComputePipelineState
    private let prefillCrossQPSO: MTLComputePipelineState
    private let prefillGateUpPSO: MTLComputePipelineState
    private let swiGLURowsPSO: MTLComputePipelineState
    private let prefillDownPSO: MTLComputePipelineState

    private let attentionTGBytes: Int

    static func supports(_ config: CohereConfig.Decoder, vocabSize: Int) -> Bool {
        config.layers > 0
            && config.heads > 0
            && config.keyValueHeads > 0
            && config.heads % config.keyValueHeads == 0
            && config.hiddenSize > 0
            && config.hiddenSize % 1024 == 0
            && config.intermediateSize > 0
            && config.intermediateSize % 1024 == 0
            && config.headDim > 0
            && config.headDim % 32 == 0
            && config.headDim <= 256
            && (config.heads * config.headDim) > 0
            && (config.heads * config.headDim) % 1024 == 0
            && config.maxPositionEmbeddings > 0
            && vocabSize > 0
            && vocabSize <= 65_536
            && vocabSize % argmaxSimdgroups == 0
            && ((config.headDim + attentionSimdgroups * (config.headDim + 2)) * 4) <= 32 * 1024
    }

    init(
        config: CohereConfig.Decoder,
        maxPromptTokens: Int,
        store: CohereWeightStore,
        device: MTLDevice,
        library: MTLLibrary
    ) throws {
        self.config = config
        self.maxSequenceLength = min(Self.maxSequenceLengthCap, config.maxPositionEmbeddings)
        self.maxPromptTokens = maxPromptTokens

        let embed = try store.slice("dec.embed.w")
        guard embed.shape.count == 2 else {
            throw CohereError.invalidManifest("dec.embed.w must be 2D")
        }
        let vocabSize = embed.shape[0]
        guard Self.supports(config, vocabSize: vocabSize), maxPromptTokens < maxSequenceLength else {
            throw CohereError.unsupportedDecoderShape
        }

        self.device = device
        self.library = library
        self.vocabSize = vocabSize
        self.embedTable = embed
        self.lmHead = try store.quantizedMatrix("dec.head")
        self.finalNorm = try store.slice("dec.final_norm")

        var layerList: [LayerWeights] = []
        layerList.reserveCapacity(config.layers)
        for i in 0 ..< config.layers {
            let p = "dec.l\(i)"
            layerList.append(LayerWeights(
                selfNorm: try store.slice(p + ".self_norm"),
                selfQKV: try store.quantizedMatrix(p + ".self.qkv"),
                selfQNorm: try store.slice(p + ".self.q_norm"),
                selfKNorm: try store.slice(p + ".self.k_norm"),
                selfO: try store.quantizedMatrix(p + ".self.o"),
                crossNorm: try store.slice(p + ".cross_norm"),
                crossQ: try store.quantizedMatrix(p + ".cross.q"),
                crossQNorm: try store.slice(p + ".cross.q_norm"),
                crossO: try store.quantizedMatrix(p + ".cross.o"),
                ffnNorm: try store.slice(p + ".ffn_norm"),
                ffnGateUp: try store.quantizedMatrix(p + ".ffn.gate_up"),
                ffnDown: try store.quantizedMatrix(p + ".ffn.down")
            ))
        }
        self.layers = layerList

        // Allocate reusable decoder scratch + KV cache buffers.
        func alloc(_ bytes: Int) throws -> MTLBuffer {
            let sz = max(bytes, 256)
            guard let buf = device.makeBuffer(length: sz, options: .storageModeShared) else {
                throw CohereError.bufferAllocationFailed(sz)
            }
            return buf
        }

        let rows = maxPromptTokens
        let qkvCols = (config.heads + 2 * config.keyValueHeads) * config.headDim
        self.cacheLayerBytes = config.keyValueHeads * maxSequenceLength * config.headDim * 2
        self.cacheKeys = try alloc(config.layers * cacheLayerBytes)
        self.cacheValues = try alloc(config.layers * cacheLayerBytes)
        self.hiddenBufA = try alloc(rows * config.hiddenSize * 2)
        self.hiddenBufB = try alloc(rows * config.hiddenSize * 2)
        self.normBuf = try alloc(rows * config.hiddenSize * 2)
        self.qkvBuf = try alloc(rows * qkvCols * 2)
        self.attOutBuf = try alloc(rows * config.heads * config.headDim * 2)
        self.gateUpBuf = try alloc(rows * 2 * config.intermediateSize * 2)
        self.swiGLUBuf = try alloc(rows * config.intermediateSize * 2)
        self.tokensBuf = try alloc((maxSequenceLength + 2) * Self.tokenSlotStride)
        self.positionsBuf = try alloc((maxSequenceLength + 2) * Self.posSlotStride)
        self.scoreGroups = (vocabSize + Self.argmaxSimdgroups - 1) / Self.argmaxSimdgroups
        self.scorePartialsBuf = try alloc(Self.scoreRing * scoreGroups * MemoryLayout<SIMD4<Float>>.stride)
        self.noSuppression = try alloc(vocabSize)
        memset(noSuppression.contents(), 0, noSuppression.length)

        self.residentScratchBytes = [
            cacheKeys, cacheValues, hiddenBufA, hiddenBufB, normBuf, qkvBuf, attOutBuf, gateUpBuf, swiGLUBuf,
            tokensBuf, positionsBuf, scorePartialsBuf, noSuppression,
        ].reduce(0) { $0 + $1.length }
        self.attentionTGBytes = (config.headDim + Self.attentionSimdgroups * (config.headDim + 2)) * 4

        func makePSO(
            _ name: String,
            k: Int? = nil,
            n: Int? = nil,
            residual: Bool? = nil,
            withEps: Bool = false,
            scoring: Bool = false
        ) throws -> MTLComputePipelineState {
            try Self.makePSO(
                device: device,
                library: library,
                name: name,
                k: k,
                n: n,
                residual: residual,
                eps: withEps ? config.rmsNormEps : nil,
                scoring: scoring
            )
        }

        let h = config.hiddenSize
        let qDim = config.heads * config.headDim
        let inter = config.intermediateSize

        self.embedNormQKVPSO = try makePSO("cohere_dec_embed_norm_matvec_q8", k: h, n: qkvCols, withEps: true)
        self.normSelfQKVPSO = try makePSO("cohere_dec_norm_matvec_q8", k: h, n: qkvCols, withEps: true)
        self.residualOPSO = try makePSO("cohere_dec_matvec_residual_q8", k: qDim, n: h)
        self.normCrossQPSO = try makePSO("cohere_dec_norm_matvec_q8", k: h, n: qDim, withEps: true)
        self.normSwiGLUPSO = try makePSO("cohere_dec_norm_matvec_swiglu_q8", k: h, n: inter, withEps: true)
        self.residualDownPSO = try makePSO("cohere_dec_matvec_residual_q8", k: inter, n: h)
        self.normArgmaxPSO = try makePSO("cohere_dec_norm_matvec_argmax_q8", k: h, n: vocabSize, withEps: true)

        self.rmsNormRowsPSO = try makePSO("cohere_dec_rmsnorm_rows", k: h, withEps: true)
        self.prefillQKVPSO = try makePSO("cohere_dec_prefill_q8", k: h, n: qkvCols, residual: false)
        self.prefillOPSO = try makePSO("cohere_dec_prefill_q8", k: qDim, n: h, residual: true)
        self.prefillCrossQPSO = try makePSO("cohere_dec_prefill_q8", k: h, n: qDim, residual: false)
        self.prefillGateUpPSO = try makePSO("cohere_dec_prefill_q8", k: h, n: 2 * inter, residual: false)
        self.swiGLURowsPSO = try makePSO("cohere_dec_swiglu_rows", n: inter)
        self.prefillDownPSO = try makePSO("cohere_dec_prefill_q8", k: inter, n: h, residual: true)

        var eps = config.rmsNormEps

        let attCV = MTLFunctionConstantValues()
        var hq = Int32(config.heads)
        var hkv = Int32(config.keyValueHeads)
        var d = Int32(config.headDim)
        var lMax = Int32(maxSequenceLength)
        var log2Base = Float(log2(Double(config.ropeTheta)))
        attCV.setConstantValue(&hq, type: .int, index: 4)
        attCV.setConstantValue(&hkv, type: .int, index: 5)
        attCV.setConstantValue(&d, type: .int, index: 6)
        attCV.setConstantValue(&lMax, type: .int, index: 7)
        attCV.setConstantValue(&eps, type: .float, index: 8)
        attCV.setConstantValue(&log2Base, type: .float, index: 9)
        let selfAttFn = try library.makeFunction(name: "cohere_dec_self_attention", constantValues: attCV)
        self.selfAttentionPSO = try device.makeComputePipelineState(function: selfAttFn)
        let crossAttFn = try library.makeFunction(name: "cohere_dec_cross_attention", constantValues: attCV)
        self.crossAttentionPSO = try device.makeComputePipelineState(function: crossAttFn)
    }

    private static func makePSO(
        device: MTLDevice,
        library: MTLLibrary,
        name: String,
        k: Int? = nil,
        n: Int? = nil,
        residual: Bool? = nil,
        eps: Float? = nil,
        scoring: Bool = false
    ) throws -> MTLComputePipelineState {
        let cv = MTLFunctionConstantValues()
        if let k {
            var kv = Int32(k)
            cv.setConstantValue(&kv, type: .int, index: 0)
        }
        if let n {
            var nv = Int32(n)
            cv.setConstantValue(&nv, type: .int, index: 1)
        }
        if var rv = residual { cv.setConstantValue(&rv, type: .bool, index: 2) }
        if var ev = eps { cv.setConstantValue(&ev, type: .float, index: 8) }
        if scoring {
            var score = true
            cv.setConstantValue(&score, type: .bool, index: 10)
        }
        let fn = try library.makeFunction(name: name, constantValues: cv)
        return try device.makeComputePipelineState(function: fn)
    }

    /// An argmax mask that never picks `tokenIDs`: one byte per vocabulary row, nonzero for
    /// a suppressed token.
    func suppressionMask(_ tokenIDs: [Int]) throws -> MTLBuffer {
        guard let mask = device.makeBuffer(length: max(vocabSize, 256), options: .storageModeShared) else {
            throw CohereError.bufferAllocationFailed(vocabSize)
        }
        let bytes = mask.contents().assumingMemoryBound(to: UInt8.self)
        memset(bytes, 0, mask.length)
        for id in tokenIDs where id >= 0 && id < vocabSize {
            bytes[id] = 1
        }
        return mask
    }

    private func scoringArgmaxPSO() throws -> MTLComputePipelineState {
        if let existing = normArgmaxScorePSO { return existing }
        let pso = try Self.makePSO(
            device: device,
            library: library,
            name: "cohere_dec_norm_matvec_argmax_q8",
            k: config.hiddenSize,
            n: vocabSize,
            eps: config.rmsNormEps,
            scoring: true
        )
        normArgmaxScorePSO = pso
        return pso
    }

    /// Greedy decode for one encoded chunk: the prompt's prefill (one command buffer),
    /// then greedy decoding with 4-step GPU lookahead. `crossKeys`/`crossValues` are
    /// every layer's `(heads, encodedFrames, headDim)` keys and values, contiguous.
    /// `scoring` also returns each chosen token's log-probability (log-softmax of its logit
    /// over the vocabulary), the end-of-text token included when the decode reaches it.
    /// `suppressed` (`suppressionMask`) names tokens the argmax never picks.
    func decode(
        prompt: [Int],
        crossKeys: CohereBufferSlice,
        crossValues: CohereBufferSlice,
        encodedFrames: Int,
        commandQueue: MTLCommandQueue,
        maxNewTokens: Int? = nil,
        stopOnRepetition: Bool = true,
        scoring: Bool = false,
        suppressed: MTLBuffer? = nil
    ) throws -> (tokens: [Int], decoderSeconds: Double, logProbs: [Float]) {
        try Task.checkCancellation()
        let startTime = CFAbsoluteTimeGetCurrent()
        let limit = min(
            maxNewTokens ?? Self.maxSequenceLengthCap,
            max(0, maxSequenceLength - prompt.count)
        )
        guard !prompt.isEmpty, limit > 0, encodedFrames > 0 else {
            return ([], 0, [])
        }
        precondition(prompt.count <= maxPromptTokens, "prompt longer than the model's prompt template")
        let argmaxPSO = scoring ? try scoringArgmaxPSO() : normArgmaxPSO
        let suppressed = suppressed ?? noSuppression

        // Zero token slots so atomic_fetch_max starts from 0 for every generated slot.
        // Slot `prompt.count + k` holds generated token `k`.
        memset(tokensBuf.contents(), 0, (prompt.count + limit + 1) * Self.tokenSlotStride)
        let tokBase = tokensBuf.contents()

        // Positions `[first, frames, tokens]`: slot 0 is the prefill (the whole
        // prompt from position 0), slot `p >= prompt.count` the step at position `p`.
        let totalSteps = prompt.count + limit
        let posBase = positionsBuf.contents()
        func setPositions(_ slot: Int, first: Int, tokens: Int) {
            let off = slot * Self.posSlotStride
            posBase.storeBytes(of: Int32(first), toByteOffset: off, as: Int32.self)
            posBase.storeBytes(of: Int32(encodedFrames), toByteOffset: off + 4, as: Int32.self)
            posBase.storeBytes(of: Int32(tokens), toByteOffset: off + 8, as: Int32.self)
        }
        setPositions(0, first: 0, tokens: prompt.count)
        for pos in prompt.count ..< totalSteps {
            setPositions(pos, first: pos, tokens: 1)
        }

        // The prompt's embeddings, one row each.
        let rowBytes = config.hiddenSize * 2
        let table = embedTable.buffer.contents().advanced(by: embedTable.offset)
        for (row, tokenID) in prompt.enumerated() {
            memcpy(hiddenBufA.contents().advanced(by: row * rowBytes), table.advanced(by: tokenID * rowBytes), rowBytes)
        }

        // 1. The prefill: every layer over all prompt tokens, then the LM head and argmax of the
        // last one, producing generated slot 0 (at `tokensBuf` index `prompt.count`).
        guard let promptCmd = commandQueue.makeCommandBuffer(),
              let promptEnc = promptCmd.makeComputeCommandEncoder()
        else {
            throw CohereError.metalCommandFailed("failed to create prompt command buffer")
        }
        encodePrefill(
            promptEnc,
            rows: prompt.count,
            crossKeys: crossKeys,
            crossValues: crossValues,
            frames: encodedFrames,
            argmaxPSO: argmaxPSO,
            scoring: scoring,
            suppressed: suppressed
        )
        promptEnc.endEncoding()
        promptCmd.commit()

        // 2. Greedy loop with 4-step GPU lookahead.
        // Always drain any in-flight command buffers before leaving `decode` (on error or
        // cancellation) so the next call never overwrites `tokensBuf`/`positionsBuf` while
        // the GPU is still reading them.
        var pending: [(cmd: MTLCommandBuffer, slot: Int)] = [(promptCmd, prompt.count)]
        defer {
            for item in pending {
                item.cmd.waitUntilCompleted()
            }
        }
        var produced = 1 // slot `prompt.count` is the 1st generated token
        var generated: [Int] = []
        generated.reserveCapacity(min(limit, 128))
        var logProbs: [Float] = []
        var stoppedEarly = false

        while !pending.isEmpty {
            try Task.checkCancellation()

            while !stoppedEarly && pending.count <= Self.decodeLookahead && produced < limit {
                try Task.checkCancellation()
                let inSlot = prompt.count + produced - 1
                let outSlot = prompt.count + produced
                let pos = prompt.count + produced - 1
                guard let stepCmd = commandQueue.makeCommandBuffer(),
                      let stepEnc = stepCmd.makeComputeCommandEncoder()
                else {
                    throw CohereError.metalCommandFailed("failed to create decoder step command buffer")
                }
                encodeStep(
                    stepEnc,
                    inputTokenSlot: inSlot,
                    outputTokenSlot: outSlot,
                    posIndex: pos,
                    crossKeys: crossKeys,
                    crossValues: crossValues,
                    frames: encodedFrames,
                    argmaxPSO: argmaxPSO,
                    scoring: scoring,
                    suppressed: suppressed
                )
                stepEnc.endEncoding()
                stepCmd.commit()
                pending.append((stepCmd, outSlot))
                produced += 1
            }

            let oldest = pending.removeFirst()
            oldest.cmd.waitUntilCompleted()
            try Task.checkCancellation()
            if let error = oldest.cmd.error {
                throw CohereError.metalCommandFailed("decoder step: \(error.localizedDescription)")
            }

            if stoppedEarly {
                continue
            }

            let packed = tokBase.load(fromByteOffset: oldest.slot * Self.tokenSlotStride, as: UInt32.self)
            let tokenID = Int(0xFFFF - (packed & 0xFFFF))
            if scoring {
                logProbs.append(chosenLogProb(packed: packed, slot: oldest.slot))
            }
            if tokenID == config.eosTokenID {
                stoppedEarly = true
                continue
            }
            generated.append(tokenID)
            if stopOnRepetition && Self.isRepeating(generated) {
                stoppedEarly = true
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return (generated, elapsed, logProbs)
    }

    /// The chosen token's logit, unpacked from its argmax word and scaled by the RMS factor
    /// the argmax skips, minus the log-sum-exp the scoring kernel left per threadgroup.
    private func chosenLogProb(packed: UInt32, slot: Int) -> Float {
        let ordered = packed >> 16
        let bits = (ordered & 0x8000) != 0 ? ordered & 0x7FFF : ~ordered & 0xFFFF
        let partials = scorePartialsBuf.contents()
            .advanced(by: (slot % Self.scoreRing) * scoreGroups * MemoryLayout<SIMD4<Float>>.stride)
            .assumingMemoryBound(to: SIMD4<Float>.self)
        var maximum = -Float.infinity
        var factor: Float = 0
        for group in 0 ..< scoreGroups {
            maximum = max(maximum, partials[group].x)
            factor = max(factor, partials[group].z)
        }
        var sum: Float = 0
        for group in 0 ..< scoreGroups where partials[group].x > -Float.infinity {
            sum += partials[group].y * exp(partials[group].x - maximum)
        }
        return Float(bitPattern: bits << 16) * factor - (maximum + log(sum))
    }

    /// Whether the last `span` generated tokens repeat one cycle of at most `maxCycle` tokens:
    /// a 4-token phrase 4 times, a 3-token phrase 5⅓ times, a 2-token phrase 8 times, a token 16 times.
    /// Only cycles above `maxCycle / 2` are tested: a shorter cycle repeats with each of its multiples.
    public static func isRepeating(_ tokens: [Int], maxCycle: Int = 4, span: Int = 16) -> Bool {
        guard tokens.count >= span else { return false }
        let start = tokens.count - span
        return (maxCycle / 2 + 1 ... maxCycle).contains { cycle in
            (start ..< tokens.count - cycle).allSatisfy { tokens[$0] == tokens[$0 + cycle] }
        }
    }

    // MARK: - Prompt prefill encoding (12 kernels per layer + argmax)

    private func encodePrefill(
        _ enc: MTLComputeCommandEncoder,
        rows: Int,
        crossKeys: CohereBufferSlice,
        crossValues: CohereBufferSlice,
        frames: Int,
        argmaxPSO: MTLComputePipelineState,
        scoring: Bool,
        suppressed: MTLBuffer
    ) {
        var curHidden = hiddenBufA
        var nextHidden = hiddenBufB
        for (layerIndex, layer) in layers.enumerated() {
            // Self-attention: norm, q/k/v, q/k norm + RoPE + cache write + causal attention, o + residual.
            encodeRMSNormRows(enc, x: curHidden, norm: layer.selfNorm, rows: rows)
            encodePrefillProduct(enc, prefillQKVPSO, layer.selfQKV, x: normBuf, residual: nil, y: qkvBuf, rows: rows)
            encodeSelfAttention(enc, layer: layer, layerIndex: layerIndex, posSlot: 0)
            encodePrefillProduct(enc, prefillOPSO, layer.selfO, x: attOutBuf, residual: curHidden, y: nextHidden, rows: rows)
            swap(&curHidden, &nextHidden)

            // Cross-attention: norm, q, attention over the encoder frames, o + residual.
            encodeRMSNormRows(enc, x: curHidden, norm: layer.crossNorm, rows: rows)
            encodePrefillProduct(enc, prefillCrossQPSO, layer.crossQ, x: normBuf, residual: nil, y: qkvBuf, rows: rows)
            encodeCrossAttention(
                enc, layer: layer, layerIndex: layerIndex, posSlot: 0, rows: rows,
                crossKeys: crossKeys, crossValues: crossValues, frames: frames
            )
            encodePrefillProduct(enc, prefillOPSO, layer.crossO, x: attOutBuf, residual: curHidden, y: nextHidden, rows: rows)
            swap(&curHidden, &nextHidden)

            // Feed-forward: norm, gate/up, SwiGLU, down + residual.
            encodeRMSNormRows(enc, x: curHidden, norm: layer.ffnNorm, rows: rows)
            encodePrefillProduct(enc, prefillGateUpPSO, layer.ffnGateUp, x: normBuf, residual: nil, y: gateUpBuf, rows: rows)
            enc.setComputePipelineState(swiGLURowsPSO)
            enc.setBuffer(gateUpBuf, offset: 0, index: 0)
            enc.setBuffer(swiGLUBuf, offset: 0, index: 1)
            enc.dispatchThreads(
                MTLSize(width: config.intermediateSize, height: rows, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
            encodePrefillProduct(enc, prefillDownPSO, layer.ffnDown, x: swiGLUBuf, residual: curHidden, y: nextHidden, rows: rows)
            swap(&curHidden, &nextHidden)
        }
        encodeArgmax(
            enc,
            hidden: curHidden,
            offset: (rows - 1) * config.hiddenSize * 2,
            outputTokenSlot: rows,
            argmaxPSO: argmaxPSO,
            scoring: scoring,
            suppressed: suppressed
        )
    }

    private func encodeRMSNormRows(_ enc: MTLComputeCommandEncoder, x: MTLBuffer, norm: CohereBufferSlice, rows: Int) {
        enc.setComputePipelineState(rmsNormRowsPSO)
        enc.setBuffer(x, offset: 0, index: 0)
        enc.setBuffer(norm.buffer, offset: norm.offset, index: 1)
        enc.setBuffer(normBuf, offset: 0, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: rows, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
        )
    }

    private func encodePrefillProduct(
        _ enc: MTLComputeCommandEncoder,
        _ pso: MTLComputePipelineState,
        _ matrix: CohereQuantizedMatrix,
        x: MTLBuffer,
        residual: MTLBuffer?,
        y: MTLBuffer,
        rows: Int
    ) {
        var m = Int32(rows)
        enc.setComputePipelineState(pso)
        bindQuantized(enc, matrix)
        enc.setBuffer(x, offset: 0, index: 2)
        enc.setBuffer(residual ?? y, offset: 0, index: 3)
        enc.setBuffer(y, offset: 0, index: 4)
        enc.setBytes(&m, length: 4, index: 5)
        enc.dispatchThreadgroups(
            MTLSize(
                width: (matrix.rows + Self.prefillRowsPerThreadgroup - 1) / Self.prefillRowsPerThreadgroup,
                height: (rows + Self.prefillTokensPerThreadgroup - 1) / Self.prefillTokensPerThreadgroup,
                depth: 1
            ),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
        )
    }

    // MARK: - One-token step encoding (8 kernels per layer + argmax)

    private func encodeStep(
        _ enc: MTLComputeCommandEncoder,
        inputTokenSlot: Int,
        outputTokenSlot: Int,
        posIndex: Int,
        crossKeys: CohereBufferSlice,
        crossValues: CohereBufferSlice,
        frames: Int,
        argmaxPSO: MTLComputePipelineState,
        scoring: Bool,
        suppressed: MTLBuffer
    ) {
        var curHidden = hiddenBufA
        var nextHidden = hiddenBufB

        for (layerIndex, layer) in layers.enumerated() {
            // 1. Norm (+ embed lookup for layer 0) + Self-Attention QKV matvec
            if layerIndex == 0 {
                enc.setComputePipelineState(embedNormQKVPSO)
                bindQuantized(enc, layer.selfQKV)
                enc.setBuffer(embedTable.buffer, offset: embedTable.offset, index: 2)
                enc.setBuffer(tokensBuf, offset: inputTokenSlot * Self.tokenSlotStride, index: 3)
                enc.setBuffer(layer.selfNorm.buffer, offset: layer.selfNorm.offset, index: 4)
                enc.setBuffer(qkvBuf, offset: 0, index: 5)
                enc.setBuffer(curHidden, offset: 0, index: 6)
                dispatchMatvec(enc, rows: layer.selfQKV.rows)
            } else {
                enc.setComputePipelineState(normSelfQKVPSO)
                bindQuantized(enc, layer.selfQKV)
                enc.setBuffer(curHidden, offset: 0, index: 2)
                enc.setBuffer(layer.selfNorm.buffer, offset: layer.selfNorm.offset, index: 3)
                enc.setBuffer(qkvBuf, offset: 0, index: 4)
                dispatchMatvec(enc, rows: layer.selfQKV.rows)
            }

            // 2. Self-attention (QK norm, RoPE, in-place KV cache write, causal attention)
            encodeSelfAttention(enc, layer: layer, layerIndex: layerIndex, posSlot: posIndex)

            // 3. Self-attention O projection + residual -> nextHidden
            encodeResidual(enc, residualOPSO, layer.selfO, x: attOutBuf, residual: curHidden, y: nextHidden)
            swap(&curHidden, &nextHidden)

            // 4. Cross-attention norm + Q projection -> qkvBuf
            enc.setComputePipelineState(normCrossQPSO)
            bindQuantized(enc, layer.crossQ)
            enc.setBuffer(curHidden, offset: 0, index: 2)
            enc.setBuffer(layer.crossNorm.buffer, offset: layer.crossNorm.offset, index: 3)
            enc.setBuffer(qkvBuf, offset: 0, index: 4)
            dispatchMatvec(enc, rows: layer.crossQ.rows)

            // 5. Cross-attention -> attOutBuf
            encodeCrossAttention(
                enc, layer: layer, layerIndex: layerIndex, posSlot: posIndex, rows: 1,
                crossKeys: crossKeys, crossValues: crossValues, frames: frames
            )

            // 6. Cross-attention O projection + residual -> nextHidden
            encodeResidual(enc, residualOPSO, layer.crossO, x: attOutBuf, residual: curHidden, y: nextHidden)
            swap(&curHidden, &nextHidden)

            // 7. FFN norm + gate/up + SwiGLU -> swiGLUBuf
            enc.setComputePipelineState(normSwiGLUPSO)
            bindQuantized(enc, layer.ffnGateUp)
            enc.setBuffer(curHidden, offset: 0, index: 2)
            enc.setBuffer(layer.ffnNorm.buffer, offset: layer.ffnNorm.offset, index: 3)
            enc.setBuffer(swiGLUBuf, offset: 0, index: 4)
            dispatchMatvec(enc, rows: layer.ffnGateUp.rows / 2)

            // 8. FFN down projection + residual -> nextHidden
            encodeResidual(enc, residualDownPSO, layer.ffnDown, x: swiGLUBuf, residual: curHidden, y: nextHidden)
            swap(&curHidden, &nextHidden)
        }

        // 9. Final norm + tied LM head + atomic argmax -> tokensBuf[outputTokenSlot]
        encodeArgmax(
            enc,
            hidden: curHidden,
            offset: 0,
            outputTokenSlot: outputTokenSlot,
            argmaxPSO: argmaxPSO,
            scoring: scoring,
            suppressed: suppressed
        )
    }

    private func encodeSelfAttention(
        _ enc: MTLComputeCommandEncoder, layer: LayerWeights, layerIndex: Int, posSlot: Int
    ) {
        enc.setComputePipelineState(selfAttentionPSO)
        enc.setBuffer(qkvBuf, offset: 0, index: 0)
        enc.setBuffer(layer.selfQNorm.buffer, offset: layer.selfQNorm.offset, index: 1)
        enc.setBuffer(layer.selfKNorm.buffer, offset: layer.selfKNorm.offset, index: 2)
        enc.setBuffer(cacheKeys, offset: layerIndex * cacheLayerBytes, index: 3)
        enc.setBuffer(cacheValues, offset: layerIndex * cacheLayerBytes, index: 4)
        enc.setBuffer(positionsBuf, offset: posSlot * Self.posSlotStride, index: 5)
        enc.setBuffer(attOutBuf, offset: 0, index: 6)
        enc.setThreadgroupMemoryLength(attentionTGBytes, index: 0)
        enc.dispatchThreadgroups(
            MTLSize(width: config.heads, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: Self.attentionSimdgroups * 32, height: 1, depth: 1)
        )
    }

    private func encodeCrossAttention(
        _ enc: MTLComputeCommandEncoder,
        layer: LayerWeights,
        layerIndex: Int,
        posSlot: Int,
        rows: Int,
        crossKeys: CohereBufferSlice,
        crossValues: CohereBufferSlice,
        frames: Int
    ) {
        let layerBytes = config.heads * frames * config.headDim * 2
        enc.setComputePipelineState(crossAttentionPSO)
        enc.setBuffer(qkvBuf, offset: 0, index: 0)
        enc.setBuffer(layer.crossQNorm.buffer, offset: layer.crossQNorm.offset, index: 1)
        enc.setBuffer(crossKeys.buffer, offset: crossKeys.offset + layerIndex * layerBytes, index: 2)
        enc.setBuffer(crossValues.buffer, offset: crossValues.offset + layerIndex * layerBytes, index: 3)
        enc.setBuffer(positionsBuf, offset: posSlot * Self.posSlotStride, index: 4)
        enc.setBuffer(attOutBuf, offset: 0, index: 5)
        enc.setThreadgroupMemoryLength(attentionTGBytes, index: 0)
        enc.dispatchThreadgroups(
            MTLSize(width: config.heads, height: rows, depth: 1),
            threadsPerThreadgroup: MTLSize(width: Self.attentionSimdgroups * 32, height: 1, depth: 1)
        )
    }

    private func encodeResidual(
        _ enc: MTLComputeCommandEncoder,
        _ pso: MTLComputePipelineState,
        _ matrix: CohereQuantizedMatrix,
        x: MTLBuffer,
        residual: MTLBuffer,
        y: MTLBuffer
    ) {
        enc.setComputePipelineState(pso)
        bindQuantized(enc, matrix)
        enc.setBuffer(x, offset: 0, index: 2)
        enc.setBuffer(residual, offset: 0, index: 3)
        enc.setBuffer(y, offset: 0, index: 4)
        dispatchMatvec(enc, rows: matrix.rows)
    }

    private func encodeArgmax(
        _ enc: MTLComputeCommandEncoder,
        hidden: MTLBuffer,
        offset: Int,
        outputTokenSlot: Int,
        argmaxPSO: MTLComputePipelineState,
        scoring: Bool,
        suppressed: MTLBuffer
    ) {
        enc.setComputePipelineState(argmaxPSO)
        bindQuantized(enc, lmHead)
        enc.setBuffer(hidden, offset: offset, index: 2)
        enc.setBuffer(finalNorm.buffer, offset: finalNorm.offset, index: 3)
        enc.setBuffer(tokensBuf, offset: outputTokenSlot * Self.tokenSlotStride, index: 4)
        enc.setBuffer(suppressed, offset: 0, index: 6)
        if scoring {
            let blockBytes = scoreGroups * MemoryLayout<SIMD4<Float>>.stride
            enc.setBuffer(scorePartialsBuf, offset: (outputTokenSlot % Self.scoreRing) * blockBytes, index: 5)
        }
        let sgs = Self.argmaxSimdgroups
        enc.dispatchThreadgroups(
            MTLSize(width: (lmHead.rows + sgs - 1) / sgs, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: sgs * 32, height: 1, depth: 1)
        )
    }

    private func bindQuantized(_ enc: MTLComputeCommandEncoder, _ matrix: CohereQuantizedMatrix) {
        enc.setBuffer(matrix.wq.buffer, offset: matrix.wq.offset, index: 0)
        enc.setBuffer(matrix.scales.buffer, offset: matrix.scales.offset, index: 1)
    }

    private func dispatchMatvec(_ enc: MTLComputeCommandEncoder, rows: Int) {
        let sgs = min(rows, Self.matvecSimdgroups)
        enc.dispatchThreadgroups(
            MTLSize(width: (rows + sgs - 1) / sgs, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: sgs * 32, height: 1, depth: 1)
        )
    }
}
