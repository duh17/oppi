import Foundation
import Testing
@testable import Oppi

@Suite("Cohere tokenizer")
struct CohereTokenizerTests {
    private static func makeFixtureTokenizer() throws -> CohereTokenizer {
        let tokenizerDict: [String: Any] = [
            "added_tokens": [
                ["id": 0, "content": "<unk>", "special": true],
                ["id": 1, "content": "<|nospeech|>", "special": true],
                ["id": 3, "content": "<|endoftext|>", "special": true],
                ["id": 4, "content": "<|startoftranscript|>", "special": true],
                ["id": 5, "content": "<|pnc|>", "special": true],
                ["id": 7, "content": "<|startofcontext|>", "special": true],
                ["id": 20, "content": "<|unklang|>", "special": true],
                ["id": 21, "content": "<|en|>", "special": true],
                ["id": 22, "content": "<|zh|>", "special": true],
                ["id": 23, "content": "<|ja|>", "special": true],
                ["id": 221, "content": "<|verbatim|>", "special": true],
                ["id": 222, "content": "<|clean|>", "special": true],
            ],
            "model": [
                "type": "BPE",
                "vocab": [
                    "<unk>": 0,
                    "<|endoftext|>": 3,
                    "<|startoftranscript|>": 4,
                    "<|pnc|>": 5,
                    "<|startofcontext|>": 7,
                    "<|unklang|>": 20,
                    "<|en|>": 21,
                    "<|zh|>": 22,
                    "<|ja|>": 23,
                    "<|verbatim|>": 221,
                    "<|clean|>": 222,
                    "▁": 300,
                    "▁Hello": 301,
                    ",": 302,
                    "▁world": 303,
                    "!": 304,
                    // UTF-8 bytes for "你" = 0xE4 0xBD 0xA0
                    "<0xE4>": 400,
                    "<0xBD>": 401,
                    "<0xA0>": 402,
                    // UTF-8 bytes for "好" = 0xE5 0xA5 0xBD
                    "<0xE5>": 403,
                    "<0xA5>": 404,
                    // Leading double space check
                    "▁▁two": 410,
                ],
            ],
        ]
        let processorDict: [String: Any] = [
            "prompt_template": [
                "▁",
                "<|startofcontext|>",
                "<|startoftranscript|>",
                "<|pnc|>",
                "<|{transcript_mode}|>",
                "<|{language}|>",
            ],
            "prompt_slots": [
                "language": [
                    "values": ["en", "zh", "ja"],
                    "auto": "unklang",
                ],
                "transcript_mode": [
                    "values": ["verbatim", "clean"],
                    "default": "verbatim",
                ],
            ],
        ]
        let tokData = try JSONSerialization.data(withJSONObject: tokenizerDict)
        let procData = try JSONSerialization.data(withJSONObject: processorDict)
        return try CohereTokenizer(tokenizerJSON: tokData, processorConfigJSON: procData)
    }

    @Test func decodeReplacesSentencePieceSpaceAndStripsOneLeadingSpace() throws {
        let tok = try Self.makeFixtureTokenizer()
        let text = tok.decode(tokens: [301, 302, 303, 304])
        #expect(text == "Hello, world!")
    }

    @Test func decodeStripsAtMostOneLeadingSpace() throws {
        let tok = try Self.makeFixtureTokenizer()
        let text = tok.decode(tokens: [410])
        #expect(text == " two")
    }

    @Test func decodeFusesByteFallbackToUTF8() throws {
        let tok = try Self.makeFixtureTokenizer()
        // "你好" = [E4, BD, A0, E5, A5, BD]
        let text = tok.decode(tokens: [400, 401, 402, 403, 404, 401])
        #expect(text == "你好")
    }

    @Test func decodeEmitsOneReplacementCharPerInvalidByteToken() throws {
        let tok = try Self.makeFixtureTokenizer()
        // Truncated 2-byte prefix of "你" (<0xE4>, <0xBD>) -> two U+FFFD chars, matching HF ByteFallback.
        #expect(tok.decode(tokens: [400, 401]) == "\u{FFFD}\u{FFFD}")
        #expect(tok.decode(tokens: [400, 401, 303]) == "\u{FFFD}\u{FFFD} world")
        // Valid char + truncated tail inside a single contiguous byte run -> 5 U+FFFD chars.
        #expect(tok.decode(tokens: [400, 401, 402, 403, 404]) == "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}")
        // Valid byte run separated by a normal token from a truncated byte run flushes independently.
        #expect(tok.decode(tokens: [400, 401, 402, 303, 403, 404]) == "你 world\u{FFFD}\u{FFFD}")
    }

    @Test func decodeSkipsSpecialTokensWhenRequested() throws {
        let tok = try Self.makeFixtureTokenizer()
        let skipped = tok.decode(tokens: [4, 221, 21, 301, 303, 3], skipSpecialTokens: true)
        #expect(skipped == "Hello world")
        let kept = tok.decode(tokens: [4, 301, 3], skipSpecialTokens: false)
        #expect(kept.contains("<|startoftranscript|>"))
        #expect(kept.contains("<|endoftext|>"))
    }

    @Test func promptTokenIDsSupportVerbatimCleanAutoAndRejectUnsupportedLanguages() throws {
        let tok = try Self.makeFixtureTokenizer()
        let verbatimEn = try tok.promptTokenIDs(language: "en-US", mode: "verbatim")
        #expect(verbatimEn == [300, 7, 4, 5, 221, 21])

        let simplifiedZh = try tok.promptTokenIDs(language: "zh-Hans-CN", mode: "verbatim")
        #expect(simplifiedZh == [300, 7, 4, 5, 221, 22])
        #expect(try tok.normalizedLanguage("zh-CN") == "zh")
        #expect(try tok.normalizedLanguage("zh") == "zh")
        #expect(try tok.normalizedLanguage("   ") == nil)
        #expect(try tok.normalizedLanguage(nil) == nil)

        let cleanAuto = try tok.promptTokenIDs(language: nil, mode: "clean")
        #expect(cleanAuto == [300, 7, 4, 5, 222, 20])

        for unsupported in ["sv", "zh-Hant", "zh-Hant-TW", "zh_Hant_HK", "zh-TW", "zh-HK", "zh-MO", "zh-yue", "yue", "yue-HK"] {
            #expect(throws: CohereError.unsupportedLanguage(unsupported)) {
                _ = try tok.promptTokenIDs(language: unsupported, mode: "verbatim")
            }
        }

        #expect(throws: CohereError.unsupportedMode("invalid")) {
            _ = try tok.promptTokenIDs(language: "en", mode: "invalid")
        }
    }

    @Test func chunkJoiningRespectsCJKAndSpaceLanguages() {
        #expect(CohereTokenizer.joinChunks(["Hello", "world"], language: "en") == "Hello world")
        #expect(CohereTokenizer.joinChunks(["你好", "世界"], language: "zh") == "你好世界")
        #expect(CohereTokenizer.joinChunks(["こんにちは", "世界"], language: "ja") == "こんにちは世界")
        #expect(CohereTokenizer.joinChunks(["你好", "世界"], language: nil) == "你好世界")
        #expect(CohereTokenizer.joinChunks(["Hello", "world"], language: nil) == "Hello world")
    }
}

@Suite("Cohere audio front end")
struct CohereFrontEndTests {
    @Test func frontEndConstantsMatchReference() {
        #expect(CohereAudioFrontEnd.sampleRate == 16_000)
        #expect(CohereAudioFrontEnd.nFFT == 512)
        #expect(CohereAudioFrontEnd.winLength == 400)
        #expect(CohereAudioFrontEnd.hopLength == 160)
        #expect(CohereAudioFrontEnd.melBins == 128)
        #expect(CohereAudioFrontEnd.frequencyBins == 257)
        #expect(abs(CohereAudioFrontEnd.preemphasis - 0.97) < 1e-7)
        #expect(abs(CohereAudioFrontEnd.logGuard - pow(2.0 as Float, -24)) < 1e-12)
        #expect(abs(CohereAudioFrontEnd.normalizeEpsilon - 1e-5) < 1e-10)
    }

    @Test func hannWindowIsCenteredAndSymmetric() {
        let win = CohereAudioFrontEnd.window
        #expect(win.count == 512)
        // Zero padded 56 samples on each side
        for i in 0 ..< 56 {
            #expect(win[i] == 0)
            #expect(win[511 - i] == 0)
        }
        // Periodic=False Hann endpoints are 0 and center peaks near 1
        #expect(abs(win[56]) < 1e-6)
        #expect(abs(win[56 + 399]) < 1e-6)
        #expect(win[56 + 200] > 0.999)
        for i in 0 ..< 200 {
            #expect(abs(win[56 + i] - win[56 + 399 - i]) < 1e-6)
        }
    }

    @Test func melBankHasExpectedDimensionsAndSlaneyProperties() {
        let bank = CohereAudioFrontEnd.melBank
        #expect(bank.count == 128 * 257)
        for v in bank {
            #expect(v >= 0 && v.isFinite)
        }
        // Every mel filter has positive energy
        for m in 0 ..< 128 {
            let rowSum = bank[m * 257 ..< (m + 1) * 257].reduce(0, +)
            #expect(rowSum > 0)
        }
    }

    @Test func featuresProduceNormalizedValidFramesAndZeroTrailer() {
        let fe = CohereAudioFrontEnd()
        // 1 second of 440 Hz tone + small harmonic
        let samples = (0 ..< 16_000).map { i -> Float in
            let t = Float(i) / 16_000.0
            return 0.3 * sin(2 * Float.pi * 440 * t) + 0.1 * cos(2 * Float.pi * 1200 * t)
        }
        let (feats, frames, validFrames) = fe.features(samples)
        #expect(validFrames == 100)
        #expect(frames == 101)
        #expect(feats.count == 101 * 128)

        // Frame 100 (trailing invalid frame) is all zeros
        for b in 0 ..< 128 {
            #expect(feats[100 * 128 + b] == 0)
        }
        // Valid frames have zero mean per bin
        for b in [0, 32, 64, 127] {
            var sum: Float = 0
            for f in 0 ..< validFrames {
                sum += feats[f * 128 + b]
            }
            #expect(abs(sum / Float(validFrames)) < 1e-4)
        }
    }

    @Test func chunkRangesShortAudioReturnsSingleRange() {
        let short = [Float](repeating: 0.1, count: 16_000 * 10)
        let ranges = CohereAudioFrontEnd.chunkRanges(short)
        #expect(ranges == [0 ..< short.count])
    }

    @Test func chunkRangesSplitsLongAudioAtQuietestWindowInLookback() {
        let sr = 16_000
        let total = sr * 50 // 50 s -> must split once inside [30s, 35s]
        var audio = [Float](repeating: 0.5, count: total)
        // Plant a 1-second silence at 32.0s ..< 33.0s
        let quietStart = sr * 32
        for i in quietStart ..< quietStart + sr {
            audio[i] = 0.0
        }
        let ranges = CohereAudioFrontEnd.chunkRanges(audio, sampleRate: sr)
        #expect(ranges.count == 2)
        #expect(ranges[0].lowerBound == 0)
        #expect(ranges[0].upperBound == ranges[1].lowerBound)
        #expect(ranges[1].upperBound == total)
        #expect(ranges[0].upperBound >= quietStart && ranges[0].upperBound < quietStart + sr)
    }
}

@Suite("Cohere converter header & quantization")
struct CohereConverterHeaderTests {
    private static func makeSafetensorsBlob(header: [String: Any], payloadBytes: Int) throws -> Data {
        let jsonData = try JSONSerialization.data(withJSONObject: header)
        var len = UInt64(jsonData.count).littleEndian
        var blob = Data(bytes: &len, count: 8)
        blob.append(jsonData)
        blob.append(Data(count: payloadBytes))
        return blob
    }

    @Test func parsesValidSafetensorsHeaderAndIgnoresMetadata() throws {
        let header: [String: Any] = [
            "__metadata__": ["format": "pt"],
            "encoder.final_norm.weight": [
                "dtype": "BF16",
                "shape": [768],
                "data_offsets": [0, 1536],
            ],
            "encoder.layers.0.conv.batch_norm.num_batches_tracked": [
                "dtype": "I64",
                "shape": [],
                "data_offsets": [1536, 1544],
            ],
        ]
        let blob = try Self.makeSafetensorsBlob(header: header, payloadBytes: 1544)
        let parsed = try SafetensorsHeader.parse(headerData: blob, fileSize: UInt64(blob.count))
        #expect(parsed.tensors.count == 2)
        let norm = parsed.tensors["encoder.final_norm.weight"]
        #expect(norm?.dtype == "BF16")
        #expect(norm?.shape == [768])
        #expect(norm?.byteLength == 1536)
        #expect(norm?.fileOffset == parsed.dataBaseOffset)
    }

    @Test func rejectsMalformedOrOutOfBoundsSafetensorsHeader() throws {
        // Too small
        #expect(throws: CohereError.self) {
            _ = try SafetensorsHeader.parse(headerData: Data([1, 2, 3]), fileSize: 3)
        }
        // Offsets past EOF
        let badOffsets: [String: Any] = [
            "w": ["dtype": "BF16", "shape": [4], "data_offsets": [0, 8]],
        ]
        let shortBlob = try Self.makeSafetensorsBlob(header: badOffsets, payloadBytes: 4)
        #expect(throws: CohereError.self) {
            _ = try SafetensorsHeader.parse(headerData: shortBlob, fileSize: UInt64(shortBlob.count))
        }
        // Shape byte-length mismatch
        let badLen: [String: Any] = [
            "w": ["dtype": "BF16", "shape": [10], "data_offsets": [0, 8]],
        ]
        let mismatchBlob = try Self.makeSafetensorsBlob(header: badLen, payloadBytes: 8)
        #expect(throws: CohereError.self) {
            _ = try SafetensorsHeader.parse(headerData: mismatchBlob, fileSize: UInt64(mismatchBlob.count))
        }
    }

    @Test func affineQuantize8BitGroup32RoundTripsAccuratelyAndPreservesZero() {
        // Mix of symmetric, all-positive, and all-negative groups of 32 values
        var weights: [UInt16] = []
        for g in 0 ..< 3 {
            for i in 0 ..< 32 {
                let v: Float
                switch g {
                case 0: v = (Float(i) - 16.0) * 0.1 // spans negative, exact 0, positive
                case 1: v = Float(i + 1) * 0.05     // all positive
                default: v = -Float(i + 1) * 0.05   // all negative
                }
                weights.append(CohereBFloat16.fromFloat(v))
            }
        }
        let q = CohereAffineQuantizer.quantize8BitGroup32(bf16Weights: weights, rows: 1, cols: 96)
        #expect(q.wq.count == 96)
        #expect(q.scales.count == 3)
        #expect(q.biases.count == 3)

        var maxErr: Float = 0
        for g in 0 ..< 3 {
            let s = CohereBFloat16.toFloat(q.scales[g])
            let b = CohereBFloat16.toFloat(q.biases[g])
            for i in 0 ..< 32 {
                let orig = CohereBFloat16.toFloat(weights[g * 32 + i])
                let deq = s * Float(q.wq[g * 32 + i]) + b
                maxErr = max(maxErr, abs(orig - deq))
            }
        }
        #expect(maxErr < 0.02)
        // Exact zero in group 0 (index 16) dequantizes very close to zero
        let s0 = CohereBFloat16.toFloat(q.scales[0])
        let b0 = CohereBFloat16.toFloat(q.biases[0])
        let zeroDeq = s0 * Float(q.wq[16]) + b0
        #expect(abs(zeroDeq) < 0.01)
    }

    @Test func configParserRejectsQuantizedCheckpointsAndParsesNanoDefaults() throws {
        let quantizedRoot: [String: Any] = ["quantization_config": ["bits": 4]]
        #expect(throws: CohereError.quantizedConfig("test")) {
            _ = try CohereConfig.parse(root: quantizedRoot, sourcePath: "test")
        }

        let nanoRoot: [String: Any] = [
            "encoder_config": [
                "hidden_size": 768,
                "num_hidden_layers": 24,
                "num_attention_heads": 8,
                "intermediate_size": 2304,
            ],
            "decoder_config": [
                "hidden_size": 1024,
                "num_hidden_layers": 4,
                "num_attention_heads": 8,
                "num_key_value_heads": 4,
                "head_dim": 128,
            ],
            "eos_token_id": 3,
            "decoder_start_token_id": 13_764,
        ]
        let cfg = try CohereConfig.parse(root: nanoRoot)
        #expect(cfg.encoder.hiddenSize == 768)
        #expect(cfg.encoder.headDim == 96)
        #expect(cfg.encoder.layers == 24)
        #expect(cfg.decoder.layers == 4)
        #expect(cfg.decoder.eosTokenID == 3)
        #expect(cfg.encoder.subsampledLength(100) == 13)
    }

    @Test func affineQuantize8BitGroup32MatchesMLXGoldenBytes() {
        // Golden groups generated with `mlx.core.quantize(w, group_size=32, bits=8)` (bfloat16)
        // covering both `abs(w_min) < abs(w_max)` (negative scale) and `abs(w_min) > abs(w_max)` (positive scale).
        let groupPosEdge: [UInt16] = [
            0xBFD3, 0xBFC2, 0xBFB0, 0xBF9E, 0xBF8D, 0xBF76, 0xBF53, 0xBF30,
            0xBF0D, 0xBED3, 0xBE8D, 0xBE0D, 0x0000, 0x3E0D, 0x3E8D, 0x3ED3,
            0x3F0D, 0x3F30, 0x3F53, 0x3F76, 0x3F8D, 0x3F9E, 0x3FB0, 0x3FC2,
            0x3FD3, 0x3FE5, 0x3FF6, 0x4004, 0x400D, 0x4016, 0x401E, 0x4027,
        ]
        let expectedWQPosEdge: [UInt8] = [
            255, 247, 238, 230, 222, 213, 205, 197,
            189, 181, 172, 164, 156, 148, 140, 131,
            123, 115, 107, 99, 90, 82, 74, 65,
            57, 49, 41, 33, 24, 16, 8, 0,
        ]
        let groupNegEdge: [UInt16] = [
            0xC030, 0xC027, 0xC01E, 0xC016, 0xC00D, 0xC004, 0xBFF6, 0xBFE5,
            0xBFD3, 0xBFC2, 0xBFB0, 0xBF9E, 0xBF8D, 0xBF76, 0xBF53, 0xBF30,
            0xBF0D, 0xBED3, 0xBE8D, 0xBE0D, 0x0000, 0x3E0D, 0x3E8D, 0x3ED3,
            0x3F0D, 0x3F30, 0x3F53, 0x3F76, 0x3F8D, 0x3F9E, 0x3FB0, 0x3FC2,
        ]
        let expectedWQNegEdge: [UInt8] = [
            0, 8, 17, 24, 33, 41, 49, 57,
            66, 74, 82, 90, 98, 107, 115, 123,
            131, 139, 148, 156, 164, 172, 180, 189,
            197, 205, 213, 221, 230, 238, 246, 254,
        ]

        let q = CohereAffineQuantizer.quantize8BitGroup32(
            bf16Weights: groupPosEdge + groupNegEdge,
            rows: 2,
            cols: 32
        )
        #expect(q.wq == expectedWQPosEdge + expectedWQNegEdge)
        #expect(q.scales == [0xBC89, 0x3C89])
        #expect(q.biases == [0x4027, 0xC030])
    }

    @Test func encoderAndDecoderShapeGuardsEnforceKernelLimits() {
        var nano = CohereConfig()
        nano.encoder.hiddenSize = 768
        nano.encoder.layers = 24
        nano.encoder.heads = 8
        nano.encoder.headDim = 96
        nano.encoder.intermediateSize = 2304
        nano.decoder.hiddenSize = 1024
        nano.decoder.layers = 4
        nano.decoder.heads = 8
        nano.decoder.keyValueHeads = 4
        nano.decoder.headDim = 128
        nano.decoder.intermediateSize = 3072

        #expect(CohereEncoderRunner.supports(nano))
        #expect(CohereDecoderRunner.supports(nano.decoder, vocabSize: 16_384))

        // Encoder guards: headDim % 32 == 0, <= 256, heads * headDim == hiddenSize, 3x3 s2 subsampler.
        var badEncHeadDim = nano
        badEncHeadDim.encoder.headDim = 288
        badEncHeadDim.encoder.hiddenSize = 8 * 288
        #expect(!CohereEncoderRunner.supports(badEncHeadDim))

        var badEncHeadAlign = nano
        badEncHeadAlign.encoder.headDim = 80
        badEncHeadAlign.encoder.hiddenSize = 8 * 80
        #expect(!CohereEncoderRunner.supports(badEncHeadAlign))

        var badSubKernel = nano
        badSubKernel.encoder.subsamplingConvKernelSize = 5
        #expect(!CohereEncoderRunner.supports(badSubKernel))

        var badSubStride = nano
        badSubStride.encoder.subsamplingConvStride = 1
        #expect(!CohereEncoderRunner.supports(badSubStride))

        var badCrossHeadDim = nano
        badCrossHeadDim.decoder.headDim = 288
        #expect(!CohereEncoderRunner.supports(badCrossHeadDim))

        // Decoder guards: hiddenSize <= 4096 (`xs[4][32]`), headDim <= 256 (`x[8]/qv[8]/o[8]`) and % 32 == 0.
        var badDecHidden = nano.decoder
        badDecHidden.hiddenSize = 5120
        #expect(!CohereDecoderRunner.supports(badDecHidden, vocabSize: 16_384))

        var badDecHeadDim = nano.decoder
        badDecHeadDim.headDim = 288
        #expect(!CohereDecoderRunner.supports(badDecHeadDim, vocabSize: 16_384))

        var badDecHeadAlign = nano.decoder
        badDecHeadAlign.headDim = 48
        #expect(!CohereDecoderRunner.supports(badDecHeadAlign, vocabSize: 16_384))
    }

    @Test func repetitionDetectorCatches4GramLoops() {
        #expect(!CohereDecoderRunner.isRepeating([1, 2, 3, 4, 1, 2, 3, 4]))
        #expect(CohereDecoderRunner.isRepeating([99, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4]))
        #expect(CohereDecoderRunner.isRepeating([Int](repeating: 7, count: 16)))
        #expect(!CohereDecoderRunner.isRepeating([Int](repeating: 7, count: 15)))
    }

    @Test func locateMetallibReadsOnlyFromBundleAndIgnoresCurrentWorkingDirectory() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cohere-metallib-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let emptyBundleDir = tempDir.appendingPathComponent("Empty.bundle", isDirectory: true)
        try fm.createDirectory(at: emptyBundleDir, withIntermediateDirectories: true)
        let emptyBundle = try #require(Bundle(url: emptyBundleDir))

        // Plant a Cohere.metallib in a separate directory and switch CWD there;
        // locateMetallib must still refuse it and throw .metalLibraryNotFound.
        let fakeCwdMetallib = tempDir.appendingPathComponent("Cohere.metallib")
        try Data("fake".utf8).write(to: fakeCwdMetallib)

        let previousCwd = fm.currentDirectoryPath
        #expect(fm.changeCurrentDirectoryPath(tempDir.path))
        defer { _ = fm.changeCurrentDirectoryPath(previousCwd) }

        #expect(throws: CohereError.metalLibraryNotFound) {
            _ = try CohereEngine.locateMetallib(in: emptyBundle)
        }
    }

    @Test func converterChecksCancellationAndRemovesPartialDirectory() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cohere-conv-cancel-\(UUID().uuidString)", isDirectory: true)
        let snapshotDir = tempDir.appendingPathComponent("snapshot", isDirectory: true)
        let outputDir = tempDir.appendingPathComponent("packed", isDirectory: true)
        let partialDir = tempDir.appendingPathComponent("packed.partial", isDirectory: true)
        try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Write valid minimal config, tokenizer, processor_config, and safetensors header
        // so CohereConverter reaches the copy/tensor loop and checks Task.checkCancellation().
        let configJSON: [String: Any] = [
            "encoder_config": [
                "hidden_size": 32,
                "num_hidden_layers": 1,
                "num_attention_heads": 1,
                "intermediate_size": 32,
            ],
            "decoder_config": [
                "hidden_size": 32,
                "num_hidden_layers": 1,
                "num_attention_heads": 1,
                "num_key_value_heads": 1,
                "head_dim": 32,
            ],
            "eos_token_id": 3,
            "decoder_start_token_id": 300,
        ]
        try JSONSerialization.data(withJSONObject: configJSON)
            .write(to: snapshotDir.appendingPathComponent("config.json"))

        let tokenizerJSON: [String: Any] = [
            "added_tokens": [
                ["id": 0, "content": "<unk>", "special": true],
                ["id": 3, "content": "<|endoftext|>", "special": true],
                ["id": 4, "content": "<|startoftranscript|>", "special": true],
                ["id": 5, "content": "<|pnc|>", "special": true],
                ["id": 7, "content": "<|startofcontext|>", "special": true],
                ["id": 20, "content": "<|unklang|>", "special": true],
                ["id": 21, "content": "<|en|>", "special": true],
                ["id": 221, "content": "<|verbatim|>", "special": true],
                ["id": 222, "content": "<|clean|>", "special": true],
            ],
            "model": [
                "type": "BPE",
                "vocab": [
                    "<unk>": 0, "<|endoftext|>": 3, "<|startoftranscript|>": 4,
                    "<|pnc|>": 5, "<|startofcontext|>": 7, "<|unklang|>": 20,
                    "<|en|>": 21, "<|verbatim|>": 221, "<|clean|>": 222, "▁": 300,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: tokenizerJSON)
            .write(to: snapshotDir.appendingPathComponent("tokenizer.json"))

        let procJSON: [String: Any] = [
            "prompt_template": ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|{transcript_mode}|>", "<|{language}|>"],
            "prompt_slots": [
                "language": ["values": ["en"], "auto": "unklang"],
                "transcript_mode": ["values": ["verbatim", "clean"], "default": "verbatim"],
            ],
        ]
        try JSONSerialization.data(withJSONObject: procJSON)
            .write(to: snapshotDir.appendingPathComponent("processor_config.json"))

        let safetensors = try Self.makeSafetensorsBlob(
            header: [
                "encoder.final_norm.weight": [
                    "dtype": "BF16",
                    "shape": [32],
                    "data_offsets": [0, 64],
                ],
            ],
            payloadBytes: 64
        )
        try safetensors.write(to: snapshotDir.appendingPathComponent("model.safetensors"))

        // Run inside an already-cancelled task; converter must throw CancellationError
        // and leave neither outputDir nor packed.partial behind.
        let task = Task<Void, Error> {
            await withTaskCancellationHandler {
                while !Task.isCancelled {
                    await Task.yield()
                }
            } onCancel: {}
            try CohereConverter.convert(snapshot: snapshotDir, to: outputDir, format: .nano8) { _ in }
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(!fm.fileExists(atPath: partialDir.path))
        #expect(!fm.fileExists(atPath: outputDir.path))
        #expect(!fm.fileExists(atPath: outputDir.appendingPathComponent(CohereConverter.readyMarkerFileName).path))
    }

    @Test @MainActor func converterWritesReadyMarkerBeforeSwapSoSwappedFolderRestoresReady() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cohere-conv-ready-\(UUID().uuidString)", isDirectory: true)
        let snapshotDir = tempDir.appendingPathComponent("snapshot", isDirectory: true)
        let outputDir = tempDir.appendingPathComponent("packed", isDirectory: true)
        let partialDir = tempDir.appendingPathComponent("packed.partial", isDirectory: true)
        try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let configJSON: [String: Any] = [
            "encoder_config": [
                "hidden_size": 32,
                "num_hidden_layers": 0,
                "num_attention_heads": 1,
                "intermediate_size": 32,
                "subsampling_factor": 2,
                "subsampling_conv_channels": 32,
            ],
            "decoder_config": [
                "vocab_size": 32,
                "hidden_size": 32,
                "num_hidden_layers": 0,
                "num_attention_heads": 1,
                "num_key_value_heads": 1,
                "head_dim": 32,
            ],
            "eos_token_id": 3,
            "decoder_start_token_id": 300,
        ]
        try JSONSerialization.data(withJSONObject: configJSON)
            .write(to: snapshotDir.appendingPathComponent("config.json"))

        let tokenizerJSON: [String: Any] = [
            "added_tokens": [
                ["id": 0, "content": "<unk>", "special": true],
                ["id": 3, "content": "<|endoftext|>", "special": true],
                ["id": 4, "content": "<|startoftranscript|>", "special": true],
                ["id": 5, "content": "<|pnc|>", "special": true],
                ["id": 7, "content": "<|startofcontext|>", "special": true],
                ["id": 20, "content": "<|unklang|>", "special": true],
                ["id": 21, "content": "<|en|>", "special": true],
                ["id": 221, "content": "<|verbatim|>", "special": true],
                ["id": 222, "content": "<|clean|>", "special": true],
            ],
            "model": [
                "type": "BPE",
                "vocab": [
                    "<unk>": 0, "<|endoftext|>": 3, "<|startoftranscript|>": 4,
                    "<|pnc|>": 5, "<|startofcontext|>": 7, "<|unklang|>": 20,
                    "<|en|>": 21, "<|verbatim|>": 221, "<|clean|>": 222, "▁": 300,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: tokenizerJSON)
            .write(to: snapshotDir.appendingPathComponent("tokenizer.json"))

        let procJSON: [String: Any] = [
            "prompt_template": ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|{transcript_mode}|>", "<|{language}|>"],
            "prompt_slots": [
                "language": ["values": ["en"], "auto": "unklang"],
                "transcript_mode": ["values": ["verbatim", "clean"], "default": "verbatim"],
            ],
        ]
        try JSONSerialization.data(withJSONObject: procJSON)
            .write(to: snapshotDir.appendingPathComponent("processor_config.json"))

        // Minimal 0-layer safetensors payload covering subsampler + encoder final norm + decoder shared weights.
        var offset = 0
        var header: [String: Any] = [:]
        func addBF16(_ name: String, shape: [Int]) {
            let count = shape.reduce(1, *)
            let bytes = count * 2
            header[name] = [
                "dtype": "BF16",
                "shape": shape,
                "data_offsets": [offset, offset + bytes],
            ]
            offset += bytes
        }
        addBF16("encoder.pre_encode.conv.0.weight", shape: [32, 1, 3, 3])
        addBF16("encoder.pre_encode.out.weight", shape: [32, 32])
        addBF16("encoder.final_norm.weight", shape: [32])
        addBF16("transf_decoder._decoder.embedding.token_embedding.weight", shape: [32, 32])
        addBF16("transf_decoder._decoder.encoder_bridge.weight", shape: [32, 32])
        addBF16("transf_decoder._decoder.final_norm.weight", shape: [32])

        let safetensors = try Self.makeSafetensorsBlob(header: header, payloadBytes: offset)
        try safetensors.write(to: snapshotDir.appendingPathComponent("model.safetensors"))

        try CohereConverter.convert(snapshot: snapshotDir, to: outputDir, format: .nano8) { _ in }

        #expect(!fm.fileExists(atPath: partialDir.path))
        #expect(fm.fileExists(atPath: outputDir.appendingPathComponent("weights.bin").path))
        #expect(fm.fileExists(atPath: outputDir.appendingPathComponent("cohere-packed.json").path))
        #expect(fm.fileExists(atPath: outputDir.appendingPathComponent(CohereConverter.readyMarkerFileName).path))

        // Restoring CohereModelStore directly from the swapped folder is immediately Ready.
        let store = CohereModelStore(
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fatalError("load unused") },
                convert: { _, _, _ in }
            ),
            storageDirectory: outputDir,
            isPlatformEnabled: true
        )
        #expect(store.state.isReady)
    }
}
