// Cohere Transcribe 2 — Transformer decoder Metal 4 runtime (8-bit quantized step kernels).
//
// Runs both the 6-token prompt and the greedy generation loop through the same
// single-token step kernels (no separate prefill path), with 4-step GPU lookahead
// and repetition detection.

import Foundation
import Metal

final class CohereDecoderRunner: @unchecked Sendable {
    static let maxSequenceLengthCap = 512
    static let decodeLookahead = 4
    private static let attentionSimdgroups = 32
    private static let matvecSimdgroups = 2
    private static let argmaxSimdgroups = 8
    /// Stride in bytes per token slot in `tokensBuf` (16-byte aligned).
    private static let tokenSlotStride = 16
    /// Stride in bytes per step in `positionsBuf` (`[pos, frames, capacity, 0]`, 16 bytes).
    private static let posSlotStride = 16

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
    let residentScratchBytes: Int

    private let embedTable: CohereBufferSlice
    private let lmHead: CohereQuantizedMatrix
    private let finalNorm: CohereBufferSlice
    private let layers: [LayerWeights]

    // Resident scratch + self-attention KV cache buffers (reused across calls).
    private let cacheKeys: [MTLBuffer]
    private let cacheValues: [MTLBuffer]
    private let hiddenBufA: MTLBuffer
    private let hiddenBufB: MTLBuffer
    private let qkvBuf: MTLBuffer
    private let attOutBuf: MTLBuffer
    private let swiGLUBuf: MTLBuffer
    private let tokensBuf: MTLBuffer
    private let positionsBuf: MTLBuffer

    // Prebuilt compute pipelines.
    private let embedNormQKVPSO: MTLComputePipelineState
    private let normSelfQKVPSO: MTLComputePipelineState
    private let selfAttentionPSO: MTLComputePipelineState
    private let residualOPSO: MTLComputePipelineState
    private let normCrossQPSO: MTLComputePipelineState
    private let crossAttentionPSO: MTLComputePipelineState
    private let normSwiGLUPSO: MTLComputePipelineState
    private let residualDownPSO: MTLComputePipelineState
    private let normArgmaxPSO: MTLComputePipelineState

    private let attentionTGBytes: Int

    static func supports(_ config: CohereConfig.Decoder, vocabSize: Int) -> Bool {
        config.layers > 0
            && config.heads > 0
            && config.keyValueHeads > 0
            && config.heads % config.keyValueHeads == 0
            && config.hiddenSize > 0
            && config.hiddenSize % 1024 == 0
            && config.hiddenSize <= 4096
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
        store: CohereWeightStore,
        device: MTLDevice,
        library: MTLLibrary
    ) throws {
        self.config = config
        self.maxSequenceLength = min(Self.maxSequenceLengthCap, config.maxPositionEmbeddings)

        let embed = try store.slice("dec.embed.w")
        guard embed.shape.count == 2 else {
            throw CohereError.invalidManifest("dec.embed.w must be 2D")
        }
        let vocabSize = embed.shape[0]
        guard Self.supports(config, vocabSize: vocabSize) else {
            throw CohereError.unsupportedDecoderShape
        }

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

        let kvBytes = config.keyValueHeads * maxSequenceLength * config.headDim * 2
        var ck: [MTLBuffer] = []
        var cv: [MTLBuffer] = []
        var scratchBytes = 0
        for _ in 0 ..< config.layers {
            let k = try alloc(kvBytes)
            let v = try alloc(kvBytes)
            ck.append(k)
            cv.append(v)
            scratchBytes += k.length + v.length
        }
        self.cacheKeys = ck
        self.cacheValues = cv

        let qkvCols = (config.heads + 2 * config.keyValueHeads) * config.headDim
        self.hiddenBufA = try alloc(config.hiddenSize * 2)
        self.hiddenBufB = try alloc(config.hiddenSize * 2)
        self.qkvBuf = try alloc(qkvCols * 2)
        self.attOutBuf = try alloc(config.heads * config.headDim * 2)
        self.swiGLUBuf = try alloc(config.intermediateSize * 2)
        self.tokensBuf = try alloc((maxSequenceLength + 2) * Self.tokenSlotStride)
        self.positionsBuf = try alloc((maxSequenceLength + 2) * Self.posSlotStride)

        scratchBytes += hiddenBufA.length + hiddenBufB.length + qkvBuf.length
            + attOutBuf.length + swiGLUBuf.length + tokensBuf.length + positionsBuf.length
        self.residentScratchBytes = scratchBytes
        self.attentionTGBytes = (config.headDim + Self.attentionSimdgroups * (config.headDim + 2)) * 4

        // Build all quantized decoder pipelines (8-bit group 32).
        func makeQuantizedPSO(_ name: String, k: Int, n: Int, withEps: Bool) throws -> MTLComputePipelineState {
            let cv = MTLFunctionConstantValues()
            var kv = Int32(k)
            var nv = Int32(n)
            var group = Int32(CohereAffineQuantizer.groupSize)
            cv.setConstantValue(&kv, type: .int, index: 0)
            cv.setConstantValue(&nv, type: .int, index: 1)
            cv.setConstantValue(&group, type: .int, index: 3)
            if withEps {
                var eps = config.rmsNormEps
                cv.setConstantValue(&eps, type: .float, index: 8)
            }
            let fn = try library.makeFunction(name: name, constantValues: cv)
            return try device.makeComputePipelineState(function: fn)
        }

        let h = config.hiddenSize
        let qDim = config.heads * config.headDim
        let inter = config.intermediateSize

        self.embedNormQKVPSO = try makeQuantizedPSO("cohere_dec_embed_norm_matvec_q", k: h, n: qkvCols, withEps: true)
        self.normSelfQKVPSO = try makeQuantizedPSO("cohere_dec_norm_matvec_q", k: h, n: qkvCols, withEps: true)
        self.residualOPSO = try makeQuantizedPSO("cohere_dec_matvec_residual_q", k: qDim, n: h, withEps: false)
        self.normCrossQPSO = try makeQuantizedPSO("cohere_dec_norm_matvec_q", k: h, n: qDim, withEps: true)
        self.normSwiGLUPSO = try makeQuantizedPSO("cohere_dec_norm_matvec_swiglu_q", k: h, n: inter, withEps: true)
        self.residualDownPSO = try makeQuantizedPSO("cohere_dec_matvec_residual_q", k: inter, n: h, withEps: false)
        self.normArgmaxPSO = try makeQuantizedPSO("cohere_dec_norm_matvec_argmax_q", k: h, n: vocabSize, withEps: true)

        let selfAttCV = MTLFunctionConstantValues()
        var hq = Int32(config.heads)
        var hkv = Int32(config.keyValueHeads)
        var d = Int32(config.headDim)
        var lMax = Int32(maxSequenceLength)
        var eps = config.rmsNormEps
        var log2Base = Float(log2(Double(config.ropeTheta)))
        selfAttCV.setConstantValue(&hq, type: .int, index: 4)
        selfAttCV.setConstantValue(&hkv, type: .int, index: 5)
        selfAttCV.setConstantValue(&d, type: .int, index: 6)
        selfAttCV.setConstantValue(&lMax, type: .int, index: 7)
        selfAttCV.setConstantValue(&eps, type: .float, index: 8)
        selfAttCV.setConstantValue(&log2Base, type: .float, index: 9)
        let selfAttFn = try library.makeFunction(name: "cohere_dec_self_attention", constantValues: selfAttCV)
        self.selfAttentionPSO = try device.makeComputePipelineState(function: selfAttFn)

        let crossAttCV = MTLFunctionConstantValues()
        crossAttCV.setConstantValue(&d, type: .int, index: 6)
        crossAttCV.setConstantValue(&eps, type: .float, index: 8)
        let crossAttFn = try library.makeFunction(name: "cohere_dec_cross_attention", constantValues: crossAttCV)
        self.crossAttentionPSO = try device.makeComputePipelineState(function: crossAttFn)
    }

    /// Greedy decode for one encoded chunk. Runs the 6-token prompt through the step
    /// kernels (one command buffer), then runs greedy decoding with 4-step GPU lookahead.
    func decode(
        prompt: [Int],
        crossKeys: [CohereBufferSlice],
        crossValues: [CohereBufferSlice],
        encodedFrames: Int,
        commandQueue: MTLCommandQueue,
        maxNewTokens: Int? = nil,
        stopOnRepetition: Bool = true
    ) throws -> (tokens: [Int], decoderSeconds: Double) {
        try Task.checkCancellation()
        let startTime = CFAbsoluteTimeGetCurrent()
        let limit = min(
            maxNewTokens ?? Self.maxSequenceLengthCap,
            max(0, maxSequenceLength - prompt.count)
        )
        guard !prompt.isEmpty, limit > 0, encodedFrames > 0 else {
            return ([], 0)
        }

        // Zero token slots so atomic_fetch_max starts from 0 for every generated slot.
        memset(tokensBuf.contents(), 0, (prompt.count + limit + 1) * Self.tokenSlotStride)
        let tokBase = tokensBuf.contents()
        for (i, tokenID) in prompt.enumerated() {
            let packed = UInt32(0xFFFF) &- UInt32(tokenID)
            tokBase.storeBytes(of: packed, toByteOffset: i * Self.tokenSlotStride, as: UInt32.self)
        }

        // Prefill positions table `[pos, frames, capacity, 0]` for all possible steps.
        let totalSteps = prompt.count + limit
        let posBase = positionsBuf.contents()
        for pos in 0 ..< totalSteps {
            let off = pos * Self.posSlotStride
            posBase.storeBytes(of: Int32(pos), toByteOffset: off, as: Int32.self)
            posBase.storeBytes(of: Int32(encodedFrames), toByteOffset: off + 4, as: Int32.self)
            posBase.storeBytes(of: Int32(encodedFrames), toByteOffset: off + 8, as: Int32.self)
            posBase.storeBytes(of: Int32(0), toByteOffset: off + 12, as: Int32.self)
        }

        // 1. Run all prompt tokens through the step kernels in a single command buffer.
        // Only the last prompt token runs the LM head + argmax, producing generated slot 0
        // (stored at `tokensBuf` index `prompt.count`).
        guard let promptCmd = commandQueue.makeCommandBuffer(),
              let promptEnc = promptCmd.makeComputeCommandEncoder()
        else {
            throw CohereError.metalCommandFailed("failed to create prompt command buffer")
        }
        for i in 0 ..< prompt.count {
            let isLast = (i == prompt.count - 1)
            encodeStep(
                promptEnc,
                inputTokenSlot: i,
                outputTokenSlot: isLast ? prompt.count : nil,
                posIndex: i,
                crossKeys: crossKeys,
                crossValues: crossValues
            )
        }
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
                    crossValues: crossValues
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
        return (generated, elapsed)
    }

    /// Detect a repeating N-gram cycle in generated tokens (4-token phrase repeated 4 times).
    public static func isRepeating(_ tokens: [Int], cycle: Int = 4, repeats: Int = 4) -> Bool {
        let span = cycle * repeats
        guard tokens.count >= span else { return false }
        let startBase = tokens.count - span
        for rep in 1 ..< repeats {
            let offset = startBase + rep * cycle
            for i in 0 ..< cycle where tokens[startBase + i] != tokens[offset + i] {
                return false
            }
        }
        return true
    }

    // MARK: - One-token step encoding (8 kernels per layer + optional argmax)

    private func encodeStep(
        _ enc: MTLComputeCommandEncoder,
        inputTokenSlot: Int,
        outputTokenSlot: Int?,
        posIndex: Int,
        crossKeys: [CohereBufferSlice],
        crossValues: [CohereBufferSlice]
    ) {
        let posOffset = posIndex * Self.posSlotStride
        let heads = config.heads
        var curHidden = hiddenBufA
        var nextHidden = hiddenBufB

        for (layerIndex, layer) in layers.enumerated() {
            // 1. Norm (+ embed lookup for layer 0) + Self-Attention QKV matvec
            if layerIndex == 0 {
                enc.setComputePipelineState(embedNormQKVPSO)
                bindQuantized(enc, layer.selfQKV)
                enc.setBuffer(embedTable.buffer, offset: embedTable.offset, index: 3)
                enc.setBuffer(tokensBuf, offset: inputTokenSlot * Self.tokenSlotStride, index: 4)
                enc.setBuffer(layer.selfNorm.buffer, offset: layer.selfNorm.offset, index: 5)
                enc.setBuffer(qkvBuf, offset: 0, index: 6)
                enc.setBuffer(curHidden, offset: 0, index: 7)
                dispatchMatvec(enc, rows: layer.selfQKV.rows)
            } else {
                enc.setComputePipelineState(normSelfQKVPSO)
                bindQuantized(enc, layer.selfQKV)
                enc.setBuffer(curHidden, offset: 0, index: 3)
                enc.setBuffer(layer.selfNorm.buffer, offset: layer.selfNorm.offset, index: 4)
                enc.setBuffer(qkvBuf, offset: 0, index: 5)
                dispatchMatvec(enc, rows: layer.selfQKV.rows)
            }

            // 2. Self-attention (QK norm, RoPE, in-place KV cache write, causal attention)
            enc.setComputePipelineState(selfAttentionPSO)
            enc.setBuffer(qkvBuf, offset: 0, index: 0)
            enc.setBuffer(layer.selfQNorm.buffer, offset: layer.selfQNorm.offset, index: 1)
            enc.setBuffer(layer.selfKNorm.buffer, offset: layer.selfKNorm.offset, index: 2)
            enc.setBuffer(cacheKeys[layerIndex], offset: 0, index: 3)
            enc.setBuffer(cacheValues[layerIndex], offset: 0, index: 4)
            enc.setBuffer(positionsBuf, offset: posOffset, index: 5)
            enc.setBuffer(attOutBuf, offset: 0, index: 6)
            enc.setThreadgroupMemoryLength(attentionTGBytes, index: 0)
            enc.dispatchThreadgroups(
                MTLSize(width: heads, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: Self.attentionSimdgroups * 32, height: 1, depth: 1)
            )

            // 3. Self-attention O projection + residual -> nextHidden
            enc.setComputePipelineState(residualOPSO)
            bindQuantized(enc, layer.selfO)
            enc.setBuffer(attOutBuf, offset: 0, index: 3)
            enc.setBuffer(curHidden, offset: 0, index: 4)
            enc.setBuffer(nextHidden, offset: 0, index: 5)
            dispatchMatvec(enc, rows: layer.selfO.rows)
            swap(&curHidden, &nextHidden)

            // 4. Cross-attention norm + Q projection -> qkvBuf
            enc.setComputePipelineState(normCrossQPSO)
            bindQuantized(enc, layer.crossQ)
            enc.setBuffer(curHidden, offset: 0, index: 3)
            enc.setBuffer(layer.crossNorm.buffer, offset: layer.crossNorm.offset, index: 4)
            enc.setBuffer(qkvBuf, offset: 0, index: 5)
            dispatchMatvec(enc, rows: layer.crossQ.rows)

            // 5. Cross-attention -> attOutBuf
            enc.setComputePipelineState(crossAttentionPSO)
            enc.setBuffer(qkvBuf, offset: 0, index: 0)
            enc.setBuffer(layer.crossQNorm.buffer, offset: layer.crossQNorm.offset, index: 1)
            enc.setBuffer(crossKeys[layerIndex].buffer, offset: crossKeys[layerIndex].offset, index: 2)
            enc.setBuffer(crossValues[layerIndex].buffer, offset: crossValues[layerIndex].offset, index: 3)
            enc.setBuffer(positionsBuf, offset: posOffset, index: 4)
            enc.setBuffer(attOutBuf, offset: 0, index: 5)
            enc.setThreadgroupMemoryLength(attentionTGBytes, index: 0)
            enc.dispatchThreadgroups(
                MTLSize(width: heads, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: Self.attentionSimdgroups * 32, height: 1, depth: 1)
            )

            // 6. Cross-attention O projection + residual -> nextHidden
            enc.setComputePipelineState(residualOPSO)
            bindQuantized(enc, layer.crossO)
            enc.setBuffer(attOutBuf, offset: 0, index: 3)
            enc.setBuffer(curHidden, offset: 0, index: 4)
            enc.setBuffer(nextHidden, offset: 0, index: 5)
            dispatchMatvec(enc, rows: layer.crossO.rows)
            swap(&curHidden, &nextHidden)

            // 7. FFN norm + gate/up + SwiGLU -> swiGLUBuf
            enc.setComputePipelineState(normSwiGLUPSO)
            bindQuantized(enc, layer.ffnGateUp)
            enc.setBuffer(curHidden, offset: 0, index: 3)
            enc.setBuffer(layer.ffnNorm.buffer, offset: layer.ffnNorm.offset, index: 4)
            enc.setBuffer(swiGLUBuf, offset: 0, index: 5)
            dispatchMatvec(enc, rows: layer.ffnGateUp.rows / 2)

            // 8. FFN down projection + residual -> nextHidden
            enc.setComputePipelineState(residualDownPSO)
            bindQuantized(enc, layer.ffnDown)
            enc.setBuffer(swiGLUBuf, offset: 0, index: 3)
            enc.setBuffer(curHidden, offset: 0, index: 4)
            enc.setBuffer(nextHidden, offset: 0, index: 5)
            dispatchMatvec(enc, rows: layer.ffnDown.rows)
            swap(&curHidden, &nextHidden)
        }

        // 9. Final norm + tied LM head + atomic argmax -> tokensBuf[outputTokenSlot]
        if let outSlot = outputTokenSlot {
            enc.setComputePipelineState(normArgmaxPSO)
            bindQuantized(enc, lmHead)
            enc.setBuffer(curHidden, offset: 0, index: 3)
            enc.setBuffer(finalNorm.buffer, offset: finalNorm.offset, index: 4)
            enc.setBuffer(tokensBuf, offset: outSlot * Self.tokenSlotStride, index: 5)
            let sgs = Self.argmaxSimdgroups
            enc.dispatchThreadgroups(
                MTLSize(width: (lmHead.rows + sgs - 1) / sgs, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: sgs * 32, height: 1, depth: 1)
            )
        }
    }

    private func bindQuantized(_ enc: MTLComputeCommandEncoder, _ matrix: CohereQuantizedMatrix) {
        enc.setBuffer(matrix.wq.buffer, offset: matrix.wq.offset, index: 0)
        enc.setBuffer(matrix.scales.buffer, offset: matrix.scales.offset, index: 1)
        enc.setBuffer(matrix.biases.buffer, offset: matrix.biases.offset, index: 2)
    }

    private func dispatchMatvec(_ enc: MTLComputeCommandEncoder, rows: Int) {
        let sgs = min(rows, Self.matvecSimdgroups)
        enc.dispatchThreadgroups(
            MTLSize(width: (rows + sgs - 1) / sgs, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: sgs * 32, height: 1, depth: 1)
        )
    }
}
