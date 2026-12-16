// Cohere Transcribe 2 — streaming safetensors -> packed model converter.
//
// Writes once the layout Yuwp builds at every load (`CohereWeights`, `CohereEncoder`,
// `CohereDecoder`): q/k/v and gate/up stacked into one matrix each, every decoder
// layer's cross-attention keys and values in one stack, and BatchNorm folded into a
// scale and shift (`CohereBatchNorm`). The decoder's matrices and the encoder blocks'
// linears are per-row int8 (`CohereInt8RowQuantizer`), as Yuwp's `cohere_quantize_q8`
// quantizes its decoder after cohere-metal's `quantize_rows`.
//
// Reads a Hugging Face snapshot directory (model.safetensors + JSON config/tokenizer
// files) tensor by tensor, writes to `<output>.partial`, and atomically renames to
// `<output>`. Packs fp32 `aux_ctc.*` timing heads into `timing-heads.bin` when
// present, and drops `preprocessor.featurizer.*` and `*.num_batches_tracked`.

import Foundation

public enum CohereConverter {
    /// Marker file written inside `<output>.partial` right before the atomic swap
    /// so the swap into `<output>` is the single commit point for a ready model.
    public static let readyMarkerFileName = ".cohere-ready"

    private static let alignment: UInt64 = 256

    /// Current converted-model manifest version; bump whenever packed format or companion files change.
    public static let currentFormatVersion = CoherePackedManifest.currentVersion

    /// Reads the `version` field from `<directory>/cohere-packed.json`, or `nil` if absent/unreadable.
    public static func manifestVersion(at directory: URL) -> Int? {
        let url = directory.appendingPathComponent("cohere-packed.json")
        guard let data = FileManager.default.contents(atPath: url.path),
              let manifest = try? JSONDecoder().decode(CoherePackedManifest.self, from: data)
        else {
            return nil
        }
        return manifest.version
    }

    /// Converts a downloaded HF snapshot dir (`model.safetensors` bf16 + JSON files +
    /// `tokenizer.json`) into a packed model dir. Streams tensor by tensor, writes
    /// `<out>.partial` then renames; packs fp32 `aux_ctc.*` into `timing-heads.bin`.
    public static func convert(
        snapshot: URL,
        to output: URL,
        format: CohereModelFormat,
        progress: @Sendable (Double) -> Void
    ) throws {
        progress(0.0)
        let fm = FileManager.default
        let config = try CohereConfig.load(from: snapshot)
        let tokenizer = try CohereTokenizer(directory: snapshot)
        try tokenizer.validate(against: config)

        let reader = try SafetensorsReader(directory: snapshot)

        // Prepare staging directory `<output>.partial`.
        let parentDir = output.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let partialDir = parentDir.appendingPathComponent(output.lastPathComponent + ".partial")
        if fm.fileExists(atPath: partialDir.path) {
            try fm.removeItem(at: partialDir)
        }
        try fm.createDirectory(at: partialDir, withIntermediateDirectories: true)

        do {
            // Copy runtime JSON metadata files and optional alignment tokenizer directory. HF
            // snapshot files are relative symlinks into `blobs/`: copy what they point to.
            for filename in ["config.json", "tokenizer.json", "processor_config.json", "generation_config.json"] {
                try Task.checkCancellation()
                let src = snapshot.appendingPathComponent(filename)
                if fm.fileExists(atPath: src.path) {
                    try fm.copyItem(at: src.resolvingSymlinksInPath(), to: partialDir.appendingPathComponent(filename))
                } else if filename == "config.json" || filename == "tokenizer.json" {
                    throw CohereError.missingFile(src.path)
                }
            }
            let alignSrc = snapshot.appendingPathComponent(CohereWordTimer.alignmentTokenizerDirectory)
            if fm.fileExists(atPath: alignSrc.path) {
                let alignDst = partialDir.appendingPathComponent(CohereWordTimer.alignmentTokenizerDirectory)
                try fm.createDirectory(at: alignDst, withIntermediateDirectories: true)
                for filename in ["tokenizer.json", "tokenizer_config.json"] {
                    let srcFile = alignSrc.appendingPathComponent(filename)
                    if fm.fileExists(atPath: srcFile.path) {
                        try fm.copyItem(at: srcFile.resolvingSymlinksInPath(), to: alignDst.appendingPathComponent(filename))
                    }
                }
            }

            let weightsURL = partialDir.appendingPathComponent("weights.bin")
            guard fm.createFile(atPath: weightsURL.path, contents: nil) else {
                throw CohereError.invalidManifest("could not create \(weightsURL.path)")
            }
            let handle = try FileHandle(forWritingTo: weightsURL)
            defer { try? handle.close() }

            var entries: [CoherePackedManifest.TensorEntry] = []
            var cursor: UInt64 = 0

            func padToAlignment() throws {
                let rem = cursor % alignment
                if rem != 0 {
                    let pad = Int(alignment - rem)
                    try handle.write(contentsOf: Data(count: pad))
                    cursor += UInt64(pad)
                }
            }

            func writeData(name: String, dtype: String, shape: [Int], data: Data) throws {
                try Task.checkCancellation()
                try padToAlignment()
                let start = cursor
                try handle.write(contentsOf: data)
                cursor += UInt64(data.count)
                entries.append(CoherePackedManifest.TensorEntry(
                    name: name, dtype: dtype, shape: shape, offset: start, length: data.count
                ))
            }

            func writeBF16(name: String, shape: [Int], bits: [UInt16]) throws {
                try Task.checkCancellation()
                let data = bits.withUnsafeBytes { Data($0) }
                try writeData(name: name, dtype: "bf16", shape: shape, data: data)
            }

            func writeFloat32(name: String, shape: [Int], values: [Float]) throws {
                try Task.checkCancellation()
                let data = values.withUnsafeBytes { Data($0) }
                try writeData(name: name, dtype: "f32", shape: shape, data: data)
            }

            func writeQuantized8(name: String, bf16: [UInt16], rows: Int, cols: Int) throws {
                try Task.checkCancellation()
                let q = CohereInt8RowQuantizer.quantize(bf16Weights: bf16, rows: rows, cols: cols)
                try writeData(name: name + ".wq", dtype: "i8", shape: [rows, cols], data: q.wq.withUnsafeBytes { Data($0) })
                try writeFloat32(name: name + ".scales", shape: [rows], values: q.scales)
            }

            // Progress accounting: 1 (subsampler) + encoder.layers + 1 (enc final) + 1 (dec shared) + decoder.layers
            let totalUnits = Double(1 + config.encoder.layers + 1 + 1 + config.decoder.layers)
            var doneUnits = 0.0
            func bumpProgress() {
                doneUnits += 1.0
                progress(min(0.98, doneUnits / totalUnits))
            }

            // MARK: Encoder subsampler
            try writeSubsampler(config: config.encoder, reader: reader, writeBF16: writeBF16)
            bumpProgress()

            // MARK: Encoder blocks (per-row int8 linears + bf16 norms, biases and depthwise convs)
            for layer in 0 ..< config.encoder.layers {
                try writeEncoderBlock(
                    layer: layer,
                    config: config.encoder,
                    reader: reader,
                    writeBF16: writeBF16,
                    writeFloat32: writeFloat32,
                    writeEncoderLinear: { name, bits, rows, cols in
                        try writeQuantized8(name: name, bf16: bits, rows: rows, cols: cols)
                    }
                )
                bumpProgress()
            }

            // Encoder final norm
            let (encFinalBits, encFinalShape) = try reader.readBF16("encoder.final_norm.weight")
            try writeBF16(name: "enc.final_norm", shape: encFinalShape, bits: encFinalBits)
            bumpProgress()

            // MARK: Decoder shared weights (embedding dense + 8-bit LM head, bridge, final norm, stacked cross KV)
            let decPrefix = "transf_decoder._decoder"
            let (embedBits, embedShape) = try reader.readBF16(decPrefix + ".embedding.token_embedding.weight")
            guard embedShape.count == 2 else {
                throw CohereError.invalidSafetensors("token_embedding.weight must be 2D")
            }
            try writeBF16(name: "dec.embed.w", shape: embedShape, bits: embedBits)
            try writeQuantized8(name: "dec.head", bf16: embedBits, rows: embedShape[0], cols: embedShape[1])

            let (bridgeBits, bridgeShape) = try reader.readBF16(decPrefix + ".encoder_bridge.weight")
            try writeBF16(name: "dec.bridge.w", shape: bridgeShape, bits: bridgeBits)

            let (decFinalBits, decFinalShape) = try reader.readBF16(decPrefix + ".final_norm.weight")
            try writeBF16(name: "dec.final_norm", shape: decFinalShape, bits: decFinalBits)

            // Stack all decoder layers' cross_attention k_proj + v_proj along axis 0 (streaming per layer),
            // and their key norms as `(layers, headDim)`: one kernel builds every layer's keys and values.
            try padToAlignment()
            let crossKVStart = cursor
            var crossKVTotalRows = 0
            var crossKVCols = 0
            var crossKNorms: [UInt16] = []
            for layer in 0 ..< config.decoder.layers {
                try Task.checkCancellation()
                let cross = "\(decPrefix).layers.\(layer).cross_attention"
                let (kNorm, kNormShape) = try reader.readBF16(cross + ".k_norm.weight")
                guard kNormShape == [config.decoder.headDim] else {
                    throw CohereError.invalidSafetensors("unexpected cross_attention k_norm shape \(kNormShape) at layer \(layer)")
                }
                crossKNorms.append(contentsOf: kNorm)
                let (kBits, kShape) = try reader.readBF16(cross + ".k_proj.weight")
                let (vBits, vShape) = try reader.readBF16(cross + ".v_proj.weight")
                guard kShape.count == 2, vShape.count == 2, kShape[1] == vShape[1] else {
                    throw CohereError.invalidSafetensors("mismatched cross_attention k/v shapes at layer \(layer)")
                }
                crossKVCols = kShape[1]
                crossKVTotalRows += kShape[0] + vShape[0]
                try handle.write(contentsOf: kBits.withUnsafeBytes { Data($0) })
                try handle.write(contentsOf: vBits.withUnsafeBytes { Data($0) })
                cursor += UInt64((kBits.count + vBits.count) * 2)
            }
            entries.append(CoherePackedManifest.TensorEntry(
                name: "dec.cross_kv.w",
                dtype: "bf16",
                shape: [crossKVTotalRows, crossKVCols],
                offset: crossKVStart,
                length: Int(cursor - crossKVStart)
            ))
            try writeBF16(
                name: "dec.cross_k_norm", shape: [config.decoder.layers, config.decoder.headDim], bits: crossKNorms
            )
            bumpProgress()

            // MARK: Decoder layers (per-row int8 matrices + bf16 norms)
            for layer in 0 ..< config.decoder.layers {
                let lp = "\(decPrefix).layers.\(layer)"
                let outPrefix = "dec.l\(layer)"

                for (srcSuffix, dstSuffix) in [
                    (".self_norm.weight", ".self_norm"),
                    (".cross_norm.weight", ".cross_norm"),
                    (".ffn_norm.weight", ".ffn_norm"),
                    (".self_attention.q_norm.weight", ".self.q_norm"),
                    (".self_attention.k_norm.weight", ".self.k_norm"),
                    (".cross_attention.q_norm.weight", ".cross.q_norm"),
                ] {
                    let (bits, shape) = try reader.readBF16(lp + srcSuffix)
                    try writeBF16(name: outPrefix + dstSuffix, shape: shape, bits: bits)
                }

                // Stacked self_attention q/k/v
                let (sq, sqShape) = try reader.readBF16(lp + ".self_attention.q_proj.weight")
                let (sk, skShape) = try reader.readBF16(lp + ".self_attention.k_proj.weight")
                let (sv, svShape) = try reader.readBF16(lp + ".self_attention.v_proj.weight")
                let selfQKVRows = sqShape[0] + skShape[0] + svShape[0]
                let selfQKVCols = sqShape[1]
                var selfQKV: [UInt16] = []
                selfQKV.reserveCapacity(sq.count + sk.count + sv.count)
                selfQKV.append(contentsOf: sq)
                selfQKV.append(contentsOf: sk)
                selfQKV.append(contentsOf: sv)
                try writeQuantized8(name: outPrefix + ".self.qkv", bf16: selfQKV, rows: selfQKVRows, cols: selfQKVCols)

                // self_attention o_proj
                let (so, soShape) = try reader.readBF16(lp + ".self_attention.o_proj.weight")
                try writeQuantized8(name: outPrefix + ".self.o", bf16: so, rows: soShape[0], cols: soShape[1])

                // cross_attention q_proj & o_proj
                let (cq, cqShape) = try reader.readBF16(lp + ".cross_attention.q_proj.weight")
                try writeQuantized8(name: outPrefix + ".cross.q", bf16: cq, rows: cqShape[0], cols: cqShape[1])

                let (co, coShape) = try reader.readBF16(lp + ".cross_attention.o_proj.weight")
                try writeQuantized8(name: outPrefix + ".cross.o", bf16: co, rows: coShape[0], cols: coShape[1])

                // ffn gate_proj + up_proj stacked, and down_proj
                let (fg, fgShape) = try reader.readBF16(lp + ".ffn.gate_proj.weight")
                let (fu, fuShape) = try reader.readBF16(lp + ".ffn.up_proj.weight")
                var gateUp: [UInt16] = []
                gateUp.reserveCapacity(fg.count + fu.count)
                gateUp.append(contentsOf: fg)
                gateUp.append(contentsOf: fu)
                try writeQuantized8(
                    name: outPrefix + ".ffn.gate_up", bf16: gateUp, rows: fgShape[0] + fuShape[0], cols: fgShape[1]
                )

                let (fd, fdShape) = try reader.readBF16(lp + ".ffn.down_proj.weight")
                try writeQuantized8(name: outPrefix + ".ffn.down", bf16: fd, rows: fdShape[0], cols: fdShape[1])

                bumpProgress()
            }

            let timingEntries: [CoherePackedManifest.TensorEntry]?
            if let alignmentHead = config.alignmentHead {
                timingEntries = try writeTimingHeads(
                    config: alignmentHead,
                    reader: reader,
                    partialDir: partialDir
                )
            } else {
                timingEntries = nil
            }

            try reader.validateUnused()
            try handle.synchronize()
            try handle.close()

            let manifest = CoherePackedManifest(
                version: CoherePackedManifest.currentVersion,
                format: format,
                totalWeightBytes: cursor,
                tensors: entries,
                timingTensors: timingEntries
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let manifestData = try encoder.encode(manifest)
            try manifestData.write(to: partialDir.appendingPathComponent("cohere-packed.json"), options: .atomic)
            try Data("ready\n".utf8).write(
                to: partialDir.appendingPathComponent(Self.readyMarkerFileName),
                options: .atomic
            )

            // Atomic swap `<out>.partial` -> `<out>` is the single commit point.
            try Task.checkCancellation()
            if fm.fileExists(atPath: output.path) {
                _ = try fm.replaceItemAt(output, withItemAt: partialDir)
            } else {
                try fm.moveItem(at: partialDir, to: output)
            }
            progress(1.0)
        } catch {
            try? fm.removeItem(at: partialDir)
            throw error
        }
    }

    // MARK: - Subsampler & encoder block helpers

    private static func writeSubsampler(
        config: CohereConfig.Encoder,
        reader: SafetensorsReader,
        writeBF16: (String, [Int], [UInt16]) throws -> Void
    ) throws {
        // Stage 0: conv.0 (256, 1, 3, 3) + optional bias
        let (c0w, c0Shape) = try reader.readBF16("encoder.pre_encode.conv.0.weight")
        guard c0Shape.count == 4, c0Shape[1] == 1 else {
            throw CohereError.invalidSafetensors("unexpected conv.0 weight shape \(c0Shape)")
        }
        try writeBF16("enc.sub.conv0.w", [c0Shape[0], c0Shape[2], c0Shape[3]], c0w)
        if let biasInfo = reader.optionalInfo("encoder.pre_encode.conv.0.bias") {
            try writeBF16("enc.sub.conv0.b", biasInfo.shape, try reader.readBF16(biasInfo))
        }

        // Subsequent stride-2 stages: depthwise conv + pointwise 1x1 conv
        for stage in 1 ..< config.subsamplingStages {
            let idx = 2 + 3 * (stage - 1)
            let (dw, dwShape) = try reader.readBF16("encoder.pre_encode.conv.\(idx).weight")
            guard dwShape.count == 4, dwShape[1] == 1 else {
                throw CohereError.invalidSafetensors("unexpected depthwise conv.\(idx) shape \(dwShape)")
            }
            try writeBF16("enc.sub.dw\(stage).w", [dwShape[0], dwShape[2], dwShape[3]], dw)
            if let biasInfo = reader.optionalInfo("encoder.pre_encode.conv.\(idx).bias") {
                try writeBF16("enc.sub.dw\(stage).b", biasInfo.shape, try reader.readBF16(biasInfo))
            }

            let (pw, pwShape) = try reader.readBF16("encoder.pre_encode.conv.\(idx + 1).weight")
            guard pwShape.count == 4, pwShape[2] == 1, pwShape[3] == 1 else {
                throw CohereError.invalidSafetensors("unexpected pointwise conv.\(idx + 1) shape \(pwShape)")
            }
            try writeBF16("enc.sub.pw\(stage).w", [pwShape[0], pwShape[1]], pw)
            if let biasInfo = reader.optionalInfo("encoder.pre_encode.conv.\(idx + 1).bias") {
                try writeBF16("enc.sub.pw\(stage).b", biasInfo.shape, try reader.readBF16(biasInfo))
            }
        }

        let (outW, outShape) = try reader.readBF16("encoder.pre_encode.out.weight")
        try writeBF16("enc.sub.out.w", outShape, outW)
        if let biasInfo = reader.optionalInfo("encoder.pre_encode.out.bias") {
            try writeBF16("enc.sub.out.b", biasInfo.shape, try reader.readBF16(biasInfo))
        }
    }

    private static func writeEncoderBlock(
        layer: Int,
        config: CohereConfig.Encoder,
        reader: SafetensorsReader,
        writeBF16: (String, [Int], [UInt16]) throws -> Void,
        writeFloat32: (String, [Int], [Float]) throws -> Void,
        writeEncoderLinear: (String, [UInt16], Int, Int) throws -> Void
    ) throws {
        let lp = "encoder.layers.\(layer)"
        let dst = "enc.l\(layer)"

        // Norms
        for (srcSuffix, dstSuffix) in [
            (".norm_feed_forward1.weight", ".norm_ff1"),
            (".norm_self_att.weight", ".norm_att"),
            (".norm_conv.weight", ".norm_conv"),
            (".norm_feed_forward2.weight", ".norm_ff2"),
        ] {
            let (bits, shape) = try reader.readBF16(lp + srcSuffix)
            try writeBF16(dst + dstSuffix, shape, bits)
        }

        // Feed-forwards 1 and 2
        for (srcFF, dstFF) in [(".feed_forward1", ".ff1"), (".feed_forward2", ".ff2")] {
            let (gw, gShape) = try reader.readBF16(lp + srcFF + ".gate_proj.weight")
            let (uw, uShape) = try reader.readBF16(lp + srcFF + ".up_proj.weight")
            var gateUp: [UInt16] = []
            gateUp.reserveCapacity(gw.count + uw.count)
            gateUp.append(contentsOf: gw)
            gateUp.append(contentsOf: uw)
            try writeEncoderLinear(dst + dstFF + ".gate_up.w", gateUp, gShape[0] + uShape[0], gShape[1])

            if config.mlpBias {
                let (gb, gbShape) = try reader.readBF16(lp + srcFF + ".gate_proj.bias")
                let (ub, ubShape) = try reader.readBF16(lp + srcFF + ".up_proj.bias")
                var gateUpBias: [UInt16] = []
                gateUpBias.reserveCapacity(gb.count + ub.count)
                gateUpBias.append(contentsOf: gb)
                gateUpBias.append(contentsOf: ub)
                try writeBF16(dst + dstFF + ".gate_up.b", [gbShape[0] + ubShape[0]], gateUpBias)
            }

            let scale = config.feedForwardResidualScale
            let (dw, dShape) = try reader.readBF16(lp + srcFF + ".down_proj.weight")
            let scaledDW = scale == 1 ? dw : dw.map { CohereBFloat16.fromFloat(CohereBFloat16.toFloat($0) * scale) }
            try writeEncoderLinear(dst + dstFF + ".down.w", scaledDW, dShape[0], dShape[1])

            if config.mlpBias {
                let (db, dbShape) = try reader.readBF16(lp + srcFF + ".down_proj.bias")
                let scaledDB = scale == 1 ? db : db.map { CohereBFloat16.fromFloat(CohereBFloat16.toFloat($0) * scale) }
                try writeBF16(dst + dstFF + ".down.b", dbShape, scaledDB)
            }
        }

        // Self-attention
        let (qw, qShape) = try reader.readBF16(lp + ".self_attn.linear_q.weight")
        let (kw, kShape) = try reader.readBF16(lp + ".self_attn.linear_k.weight")
        let (vw, vShape) = try reader.readBF16(lp + ".self_attn.linear_v.weight")
        var qkv: [UInt16] = []
        qkv.reserveCapacity(qw.count + kw.count + vw.count)
        qkv.append(contentsOf: qw)
        qkv.append(contentsOf: kw)
        qkv.append(contentsOf: vw)
        try writeEncoderLinear(dst + ".att.qkv.w", qkv, qShape[0] + kShape[0] + vShape[0], qShape[1])

        let (qn, qnShape) = try reader.readBF16(lp + ".self_attn.q_norm.weight")
        try writeBF16(dst + ".att.q_norm", qnShape, qn)
        let (kn, knShape) = try reader.readBF16(lp + ".self_attn.k_norm.weight")
        try writeBF16(dst + ".att.k_norm", knShape, kn)

        let (ow, oShape) = try reader.readBF16(lp + ".self_attn.linear_out.weight")
        try writeEncoderLinear(dst + ".att.out.w", ow, oShape[0], oShape[1])
        if config.attentionOutputBias {
            let (ob, obShape) = try reader.readBF16(lp + ".self_attn.linear_out.bias")
            try writeBF16(dst + ".att.out.b", obShape, ob)
        }

        // Convolution module
        let (pw1, pw1Shape) = try reader.readBF16(lp + ".conv.pointwise_conv1.weight")
        guard pw1Shape.count == 3, pw1Shape[2] == 1 else {
            throw CohereError.invalidSafetensors("unexpected pointwise_conv1 shape \(pw1Shape)")
        }
        try writeEncoderLinear(dst + ".conv.pw1.w", pw1, pw1Shape[0], pw1Shape[1])
        if config.convolutionBias {
            let (b, bShape) = try reader.readBF16(lp + ".conv.pointwise_conv1.bias")
            try writeBF16(dst + ".conv.pw1.b", bShape, b)
        } else {
            try writeBF16(dst + ".conv.pw1.b", [2 * config.hiddenSize], [UInt16](repeating: 0, count: 2 * config.hiddenSize))
        }

        let (cdw, cdwShape) = try reader.readBF16(lp + ".conv.depthwise_conv.weight")
        guard cdwShape.count == 3, cdwShape[1] == 1 else {
            throw CohereError.invalidSafetensors("unexpected depthwise_conv shape \(cdwShape)")
        }
        try writeBF16(dst + ".conv.dw.w", [cdwShape[0], cdwShape[2]], cdw)
        if config.convolutionBias {
            let (b, bShape) = try reader.readBF16(lp + ".conv.depthwise_conv.bias")
            try writeBF16(dst + ".conv.dw.b", bShape, b)
        } else {
            try writeBF16(dst + ".conv.dw.b", [config.hiddenSize], [UInt16](repeating: 0, count: config.hiddenSize))
        }

        // Fold BatchNorm1d into float32 scale & shift (exact match with Yuwp CohereBatchNorm).
        let (bnW, _) = try reader.readFloat32(lp + ".conv.batch_norm.weight")
        let (bnB, _) = try reader.readFloat32(lp + ".conv.batch_norm.bias")
        let (bnMean, _) = try reader.readFloat32(lp + ".conv.batch_norm.running_mean")
        let (bnVar, _) = try reader.readFloat32(lp + ".conv.batch_norm.running_var")
        let bnEps: Float = 1e-5
        var bnScale = [Float](repeating: 0, count: bnW.count)
        var bnShift = [Float](repeating: 0, count: bnW.count)
        for c in 0 ..< bnW.count {
            let s = bnW[c] / sqrt(bnVar[c] + bnEps)
            bnScale[c] = s
            bnShift[c] = bnB[c] - bnMean[c] * s
        }
        try writeFloat32(dst + ".conv.bn_scale", [bnScale.count], bnScale)
        try writeFloat32(dst + ".conv.bn_shift", [bnShift.count], bnShift)

        let (pw2, pw2Shape) = try reader.readBF16(lp + ".conv.pointwise_conv2.weight")
        guard pw2Shape.count == 3, pw2Shape[2] == 1 else {
            throw CohereError.invalidSafetensors("unexpected pointwise_conv2 shape \(pw2Shape)")
        }
        try writeEncoderLinear(dst + ".conv.pw2.w", pw2, pw2Shape[0], pw2Shape[1])
        if config.convolutionBias {
            let (b, bShape) = try reader.readBF16(lp + ".conv.pointwise_conv2.bias")
            try writeBF16(dst + ".conv.pw2.b", bShape, b)
        } else {
            try writeBF16(dst + ".conv.pw2.b", [config.hiddenSize], [UInt16](repeating: 0, count: config.hiddenSize))
        }
    }

    // MARK: - Word timing heads (fp32 sidecar)

    private static func writeTimingHeads(
        config: CohereConfig.AlignmentHead,
        reader: SafetensorsReader,
        partialDir: URL
    ) throws -> [CoherePackedManifest.TensorEntry]? {
        let headPrefix = "aux_ctc.heads.\(config.wordTimestampLayer).net.1"
        guard reader.tensors[headPrefix + ".weight"] != nil else {
            return nil
        }

        let fm = FileManager.default
        let timingURL = partialDir.appendingPathComponent(CohereAlignmentHeads.weightsFileName)
        guard fm.createFile(atPath: timingURL.path, contents: nil) else {
            throw CohereError.invalidManifest("could not create \(timingURL.path)")
        }
        let handle = try FileHandle(forWritingTo: timingURL)
        defer { try? handle.close() }

        var entries: [CoherePackedManifest.TensorEntry] = []
        var cursor: UInt64 = 0

        func writeF32(_ name: String, shape: [Int], values: [Float]) throws {
            let rem = cursor % alignment
            if rem != 0 {
                let pad = Int(alignment - rem)
                try handle.write(contentsOf: Data(count: pad))
                cursor += UInt64(pad)
            }
            let data = values.withUnsafeBytes { Data($0) }
            let start = cursor
            try handle.write(contentsOf: data)
            cursor += UInt64(data.count)
            entries.append(CoherePackedManifest.TensorEntry(
                name: name, dtype: "f32", shape: shape, offset: start, length: data.count
            ))
        }

        // Timestamp head: 1x1 conv (V, encH, 1) -> linear (V, encH)
        let (tsW, tsWShape) = try reader.readFloat32(headPrefix + ".weight")
        guard tsWShape.count == 3, tsWShape[2] == 1 else {
            throw CohereError.invalidSafetensors("unexpected timestamp head weight shape \(tsWShape)")
        }
        try writeF32("timing.timestamp.w", shape: [tsWShape[0], tsWShape[1]], values: tsW)
        let (tsB, tsBShape) = try reader.readFloat32(headPrefix + ".bias")
        try writeF32("timing.timestamp.b", shape: tsBShape, values: tsB)

        // Boundary head
        let bp = "aux_ctc.boundary_head"
        let (encW, encWShape) = try reader.readFloat32(bp + ".enc_proj.weight")
        try writeF32("timing.boundary.enc_proj.w", shape: encWShape, values: encW)
        let (encB, encBShape) = try reader.readFloat32(bp + ".enc_proj.bias")
        try writeF32("timing.boundary.enc_proj.b", shape: encBShape, values: encB)

        let (sub, subShape) = try reader.readFloat32(bp + ".sub")
        try writeF32("timing.boundary.sub", shape: subShape, values: sub)

        let (melW, melWShape) = try reader.readFloat32(bp + ".mel_proj.weight")
        guard melWShape.count == 3 else {
            throw CohereError.invalidSafetensors("unexpected mel_proj weight shape \(melWShape)")
        }
        let melTapW = CohereAlignmentHeads.transposeConv1dToTapMajor(
            melW, outChannels: melWShape[0], inChannels: melWShape[1], kernelSize: melWShape[2]
        )
        try writeF32("timing.boundary.mel_proj.w", shape: [melWShape[2], melWShape[0], melWShape[1]], values: melTapW)
        let (melB, melBShape) = try reader.readFloat32(bp + ".mel_proj.bias")
        try writeF32("timing.boundary.mel_proj.b", shape: melBShape, values: melB)

        for i in 0 ..< config.wordBoundaryDilations.count {
            let src = "\(bp).blocks.\(i)"
            let dst = "timing.boundary.b\(i)"

            let (nw, nwShape) = try reader.readFloat32(src + ".norm.weight")
            try writeF32(dst + ".norm.w", shape: nwShape, values: nw)
            let (nb, nbShape) = try reader.readFloat32(src + ".norm.bias")
            try writeF32(dst + ".norm.b", shape: nbShape, values: nb)

            let (cw, cwShape) = try reader.readFloat32(src + ".conv.weight")
            guard cwShape.count == 3 else {
                throw CohereError.invalidSafetensors("unexpected boundary block conv weight shape \(cwShape)")
            }
            let convTapW = CohereAlignmentHeads.transposeConv1dToTapMajor(
                cw, outChannels: cwShape[0], inChannels: cwShape[1], kernelSize: cwShape[2]
            )
            try writeF32(dst + ".conv.w", shape: [cwShape[2], cwShape[0], cwShape[1]], values: convTapW)
            let (cb, cbShape) = try reader.readFloat32(src + ".conv.bias")
            try writeF32(dst + ".conv.b", shape: cbShape, values: cb)

            let (pw, pwShape) = try reader.readFloat32(src + ".pw.weight")
            guard pwShape.count == 3, pwShape[2] == 1 else {
                throw CohereError.invalidSafetensors("unexpected boundary block pw weight shape \(pwShape)")
            }
            try writeF32(dst + ".pw.w", shape: [pwShape[0], pwShape[1]], values: pw)
            let (pb, pbShape) = try reader.readFloat32(src + ".pw.bias")
            try writeF32(dst + ".pw.b", shape: pbShape, values: pb)
        }

        let (outW, outWShape) = try reader.readFloat32(bp + ".out.weight")
        guard outWShape.count == 3, outWShape[2] == 1 else {
            throw CohereError.invalidSafetensors("unexpected boundary out weight shape \(outWShape)")
        }
        try writeF32("timing.boundary.out.w", shape: [outWShape[0], outWShape[1]], values: outW)
        let (outB, outBShape) = try reader.readFloat32(bp + ".out.bias")
        try writeF32("timing.boundary.out.b", shape: outBShape, values: outB)

        try handle.synchronize()
        try handle.close()
        return entries
    }
}
