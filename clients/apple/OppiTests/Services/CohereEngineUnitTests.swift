import Foundation
import Metal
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

    @Test func decodeKeepsValidCharactersAroundIllFormedBytesInOneRun() throws {
        let tok = try Self.makeFixtureTokenizer()
        // A truncated "你" (<0xE4>, <0xBD>) is one ill-formed subsequence: one U+FFFD.
        #expect(tok.decode(tokens: [400, 401]) == "\u{FFFD}")
        #expect(tok.decode(tokens: [400, 401, 303]) == "\u{FFFD} world")
        // A decoder loop on a byte-fallback character that drops a byte mid-run (你, 你 without
        // its last byte, 你): the valid characters stay, only the broken one is replaced.
        #expect(tok.decode(tokens: [400, 401, 402, 400, 401, 400, 401, 402]) == "你\u{FFFD}你")
        // Valid char + truncated tail in one run, as when a stop cuts a character short.
        #expect(tok.decode(tokens: [400, 401, 402, 403, 404]) == "你\u{FFFD}")
        #expect(tok.decode(tokens: [400, 401, 402, 303, 403, 404]) == "你 world\u{FFFD}")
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

    @Test func int8RowQuantizerMatchesYuwpFormula() {
        // Row 0: max |w| = 127, so q = rint(w) with ties to even, the GPU's `rint`.
        // Row 1: a negative extreme maps to -127. Row 2: all zero keeps scale 0.
        let row0: [Float] = [127, 2.5, 3.5, -2.5, -0.5, 1.5, 0, -127]
        let row1: [Float] = [-4, 1, 2, 3, 0, 0, 0, 0]
        let row2 = [Float](repeating: 0, count: 8)
        let weights = (row0 + row1 + row2).map(CohereBFloat16.fromFloat)
        let q = CohereInt8RowQuantizer.quantize(bf16Weights: weights, rows: 3, cols: 8)

        #expect(q.scales == [1, Float(4) / 127, 0])
        #expect(Array(q.wq[0 ..< 8]) == [127, 2, 4, -2, 0, 2, 0, -127])
        // 127/4 = 31.75: 1 -> 31.75 -> 32, 2 -> 63.5 -> 64, 3 -> 95.25 -> 95.
        #expect(Array(q.wq[8 ..< 16]) == [-127, 32, 64, 95, 0, 0, 0, 0])
        #expect(Array(q.wq[16 ..< 24]) == [Int8](repeating: 0, count: 8))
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

        // Decoder guards: each simdgroup pass of the int8 products streams 512 columns (32 lanes
        // x 16 weights); the guard keeps the stricter % 1024 it had before the int8 port, since
        // no model between the two has run through these kernels. headDim <= 256
        // (`x[8]/qv[8]/o[8]`) and % 32 == 0.
        var badDecHidden = nano.decoder
        badDecHidden.hiddenSize = 1536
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

    @Test func repetitionDetectorCatches3TokenCycles() {
        let cycle = [1, 2, 3]
        let fiveCycles = Array(Array(repeating: cycle, count: 5).joined())
        #expect(!CohereDecoderRunner.isRepeating([99] + fiveCycles))
        #expect(CohereDecoderRunner.isRepeating([99] + fiveCycles + [1]))
        #expect(!CohereDecoderRunner.isRepeating([99] + fiveCycles + [4]))
    }

    /// The greedy tokens of the live window that put "what's" 21 times into the live text of
    /// mix-en_us-1852+ja_jp-1961 (HFP, dictated as en): "What", then "'s what" as a 3-token cycle
    /// up to the live window's 64-token cap. The decode stops on the first prefix that repeats.
    @Test func repetitionDetectorStopsLiveWindowWhatsLoop() {
        let window = [1669] + Array(Array(repeating: [13789, 13771, 761], count: 21).joined())
        let stop = (1 ... window.count).first { CohereDecoderRunner.isRepeating(Array(window.prefix($0))) }
        #expect(stop == 17)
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

    @Test func rowSymmetricInt8QuantizerHandlesZeroRowsAndRoundTripsAccurately() {
        var weights: [UInt16] = []
        let cols = 64
        // Row 0: symmetric values spanning [-1.27, +1.27]
        for c in 0 ..< cols {
            let v = (Float(c) - 31.5) * 0.04
            weights.append(CohereBFloat16.fromFloat(v))
        }
        // Row 1: exact all-zero row
        weights.append(contentsOf: [UInt16](repeating: 0, count: cols))
        // Row 2: negative-dominated asymmetric row
        for c in 0 ..< cols {
            let v = -Float(c + 1) * 0.015 + 0.1
            weights.append(CohereBFloat16.fromFloat(v))
        }

        let q = CohereInt8RowQuantizer.quantize(bf16Weights: weights, rows: 3, cols: cols)
        #expect(q.wq.count == 3 * cols)
        #expect(q.scales.count == 3)

        // Zero row stays exact zero with scale 0
        #expect(q.scales[1] == 0)
        for c in 0 ..< cols {
            #expect(q.wq[cols + c] == 0)
        }

        // Non-zero rows stay clamped in [-127, 127] and round-trip within half a quantization step
        for r in [0, 2] {
            let scale = q.scales[r]
            #expect(scale > 0)
            for c in 0 ..< cols {
                let qi = q.wq[r * cols + c]
                #expect(qi >= -127 && qi <= 127)
                let orig = CohereBFloat16.toFloat(weights[r * cols + c])
                let deq = Float(qi) * scale
                #expect(abs(orig - deq) <= scale * 0.5001 + 1e-6)
            }
        }
    }

    @Test func converterWritesEncoderBlockLinearsAsPerRowInt8AndKeepsOtherEncoderWeightsDense() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cohere-conv-int8-\(UUID().uuidString)", isDirectory: true)
        let snapshotDir = tempDir.appendingPathComponent("snapshot", isDirectory: true)
        let outputDir = tempDir.appendingPathComponent("converted", isDirectory: true)
        try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let configJSON: [String: Any] = [
            "encoder_config": [
                "hidden_size": 32,
                "num_hidden_layers": 1,
                "num_attention_heads": 1,
                "intermediate_size": 32,
                "conv_kernel_size": 3,
                "subsampling_factor": 2,
                "subsampling_conv_channels": 32,
                "num_mel_bins": 32,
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

        var offset = 0
        var header: [String: Any] = [:]
        func addTensor(_ name: String, dtype: String, elemBytes: Int, shape: [Int]) {
            let bytes = shape.reduce(1, *) * elemBytes
            header[name] = [
                "dtype": dtype,
                "shape": shape,
                "data_offsets": [offset, offset + bytes],
            ]
            offset += bytes
        }
        // Subsampler + encoder final norm
        addTensor("encoder.pre_encode.conv.0.weight", dtype: "BF16", elemBytes: 2, shape: [32, 1, 3, 3])
        addTensor("encoder.pre_encode.out.weight", dtype: "BF16", elemBytes: 2, shape: [32, 512])
        addTensor("encoder.final_norm.weight", dtype: "BF16", elemBytes: 2, shape: [32])
        // 1 encoder block
        let lp = "encoder.layers.0"
        for n in [".norm_feed_forward1.weight", ".norm_self_att.weight", ".norm_conv.weight", ".norm_feed_forward2.weight"] {
            addTensor(lp + n, dtype: "BF16", elemBytes: 2, shape: [32])
        }
        for ff in [".feed_forward1", ".feed_forward2"] {
            addTensor(lp + ff + ".gate_proj.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
            addTensor(lp + ff + ".up_proj.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
            addTensor(lp + ff + ".gate_proj.bias", dtype: "BF16", elemBytes: 2, shape: [32])
            addTensor(lp + ff + ".up_proj.bias", dtype: "BF16", elemBytes: 2, shape: [32])
            addTensor(lp + ff + ".down_proj.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
            addTensor(lp + ff + ".down_proj.bias", dtype: "BF16", elemBytes: 2, shape: [32])
        }
        addTensor(lp + ".self_attn.linear_q.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor(lp + ".self_attn.linear_k.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor(lp + ".self_attn.linear_v.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor(lp + ".self_attn.q_norm.weight", dtype: "BF16", elemBytes: 2, shape: [32])
        addTensor(lp + ".self_attn.k_norm.weight", dtype: "BF16", elemBytes: 2, shape: [32])
        addTensor(lp + ".self_attn.linear_out.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor(lp + ".self_attn.linear_out.bias", dtype: "BF16", elemBytes: 2, shape: [32])
        addTensor(lp + ".conv.pointwise_conv1.weight", dtype: "BF16", elemBytes: 2, shape: [64, 32, 1])
        addTensor(lp + ".conv.pointwise_conv1.bias", dtype: "BF16", elemBytes: 2, shape: [64])
        addTensor(lp + ".conv.depthwise_conv.weight", dtype: "BF16", elemBytes: 2, shape: [32, 1, 3])
        addTensor(lp + ".conv.depthwise_conv.bias", dtype: "BF16", elemBytes: 2, shape: [32])
        addTensor(lp + ".conv.batch_norm.weight", dtype: "F32", elemBytes: 4, shape: [32])
        addTensor(lp + ".conv.batch_norm.bias", dtype: "F32", elemBytes: 4, shape: [32])
        addTensor(lp + ".conv.batch_norm.running_mean", dtype: "F32", elemBytes: 4, shape: [32])
        addTensor(lp + ".conv.batch_norm.running_var", dtype: "F32", elemBytes: 4, shape: [32])
        addTensor(lp + ".conv.pointwise_conv2.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32, 1])
        addTensor(lp + ".conv.pointwise_conv2.bias", dtype: "BF16", elemBytes: 2, shape: [32])
        // Decoder shared weights
        addTensor("transf_decoder._decoder.embedding.token_embedding.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor("transf_decoder._decoder.encoder_bridge.weight", dtype: "BF16", elemBytes: 2, shape: [32, 32])
        addTensor("transf_decoder._decoder.final_norm.weight", dtype: "BF16", elemBytes: 2, shape: [32])

        let safetensors = try Self.makeSafetensorsBlob(header: header, payloadBytes: offset)
        try safetensors.write(to: snapshotDir.appendingPathComponent("model.safetensors"))

        try CohereConverter.convert(snapshot: snapshotDir, to: outputDir, format: .nano8) { _ in }

        #expect(CohereConverter.manifestVersion(at: outputDir) == CohereConverter.currentFormatVersion)
        let manifest = try JSONDecoder().decode(
            CoherePackedManifest.self,
            from: Data(contentsOf: outputDir.appendingPathComponent("cohere-packed.json"))
        )
        let byName = Dictionary(uniqueKeysWithValues: manifest.tensors.map { ($0.name, $0) })

        // (name, rows, cols): every Conformer block linear, stacked where the engine fuses them.
        let linears: [(String, Int, Int)] = [
            ("enc.l0.ff1.gate_up.w", 64, 32), ("enc.l0.ff1.down.w", 32, 32),
            ("enc.l0.att.qkv.w", 96, 32), ("enc.l0.att.out.w", 32, 32),
            ("enc.l0.conv.pw1.w", 64, 32), ("enc.l0.conv.pw2.w", 32, 32),
            ("enc.l0.ff2.gate_up.w", 64, 32), ("enc.l0.ff2.down.w", 32, 32),
        ]
        for (name, rows, cols) in linears {
            let wq = try #require(byName[name + ".wq"])
            let scales = try #require(byName[name + ".scales"])
            #expect(wq.dtype == "i8")
            #expect(wq.shape == [rows, cols])
            #expect(wq.length == rows * cols)
            #expect(scales.dtype == "f32")
            #expect(scales.shape == [rows])
            #expect(byName[name] == nil)
        }

        // Subsampler, norms, biases and the decoder's dense tensors stay bf16.
        for dense in ["enc.sub.conv0.w", "enc.sub.out.w", "enc.final_norm", "enc.l0.norm_ff1", "enc.l0.conv.dw.w", "dec.embed.w", "dec.bridge.w"] {
            #expect(try #require(byName[dense]).dtype == "bf16")
        }
        #expect(try #require(byName["dec.head.wq"]).dtype == "i8")
    }
}

@Suite("Cohere tokenizer encode")
struct CohereTokenizerEncodeTests {
    private static func makeEncodeFixture(
        alignmentNormalizer: Bool = false,
        byteFallback: Bool = true,
        fuseUnk: Bool = true
    ) throws -> CohereTokenizer {
        var vocab: [String: Int] = [
            "<unk>": 0,
            "<|endoftext|>": 3,
            "▁": 10,
            "a": 11,
            "b": 12,
            "c": 13,
            "h": 14,
            "i": 15,
            "1": 16,
            "2": 17,
            "3": 18,
            ".": 19,
            "é": 20,
            "e": 21,
            "▁a": 30,
            "ab": 31,
            "▁ab": 32,
            "▁hi": 33,
            "12": 34,
            "▁12": 35,
            "▁12.3": 36,
            "aa": 37,
            "▁aa": 38,
        ]
        if byteFallback {
            for byte in 0 ..< 256 {
                vocab[String(format: "<0x%02X>", byte)] = 100 + byte
            }
        }
        let merges: [[String]] = [
            ["▁", "a"],     // rank 0 -> "▁a"
            ["a", "b"],     // rank 1 -> "ab"
            ["▁a", "b"],    // rank 2 -> "▁ab"
            ["▁", "h"],     // rank 3 (only if ▁h exists; skip -> use direct pairs in vocab)
            ["h", "i"],     // rank 4
            ["a", "a"],     // rank 5 -> "aa"
            ["▁", "aa"],    // rank 6 -> "▁aa"
            ["1", "2"],     // rank 7 -> "12"
            ["▁", "12"],    // rank 8 -> "▁12"
        ]
        vocab["▁h"] = 39
        vocab["hi"] = 40
        vocab["▁hi"] = 33
        let validMerges = merges + [["▁h", "i"]]

        let normalizers: [[String: Any]]
        if alignmentNormalizer {
            normalizers = [
                ["type": "Replace", "pattern": ["Regex": "[\\s\\x{1C}-\\x{1F}]+"], "content": " "],
                ["type": "Replace", "pattern": ["Regex": "(?<=[\\p{Nd}\\p{No}])\\x{066B}(?=[\\p{Nd}\\p{No}])"], "content": "."],
                ["type": "Replace", "pattern": ["Regex": "[[\\p{C}\\p{P}\\p{S}]&&[^.]]|\\.(?![\\p{Nd}\\p{No}])|(?<![\\p{Nd}\\p{No}])\\."], "content": ""],
                ["type": "Strip", "strip_left": true, "strip_right": true],
                ["type": "Prepend", "prepend": "▁"],
                ["type": "Replace", "pattern": ["String": " "], "content": "▁"],
            ]
        } else {
            normalizers = [
                ["type": "Prepend", "prepend": "▁"],
                ["type": "Replace", "pattern": ["String": " "], "content": "▁"],
            ]
        }

        let root: [String: Any] = [
            "added_tokens": [
                ["id": 0, "content": "<unk>", "special": true, "lstrip": false, "rstrip": false, "normalized": false],
                ["id": 3, "content": "<|endoftext|>", "special": true, "lstrip": false, "rstrip": false, "normalized": false],
            ],
            "normalizer": [
                "type": "Sequence",
                "normalizers": normalizers,
            ],
            "model": [
                "type": "BPE",
                "unk_token": "<unk>",
                "byte_fallback": byteFallback,
                "fuse_unk": fuseUnk,
                "ignore_merges": false,
                "vocab": vocab,
                "merges": validMerges,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: root)
        return try CohereTokenizer(tokenizerJSON: data, processorConfigJSON: nil)
    }

    @Test func encodesEmptyAndBasicBPEMergesWithRankAndLeftmostOrder() throws {
        let tok = try Self.makeEncodeFixture()
        #expect(tok.encode(text: "").isEmpty)
        // "ab" -> "▁ab": ("▁", "a") rank 0 beats ("a", "b") rank 1, then ("▁a", "b") rank 2 -> "▁ab" (32)
        #expect(tok.encode(text: "ab") == [32])
        // "hi ab" -> "▁hi▁ab" -> ["▁hi", "▁ab"] = [33, 32]
        #expect(tok.encode(text: "hi ab") == [33, 32])
        // "aaa" -> "▁aaa": ("▁", "a") rank 0 -> ["▁a", "a", "a"], then ("a", "a") rank 5 -> ["▁a", "aa"] = [30, 37]
        #expect(tok.encode(text: "aaa") == [30, 37])
    }

    @Test func encodesByteFallbackAndFuseUnkAndSpecialTokenSplitting() throws {
        let tok = try Self.makeEncodeFixture(byteFallback: true)
        // "😀" is UTF-8 [0xF0, 0x9F, 0x98, 0x80] -> ["▁", <0xF0>, <0x9F>, <0x98>, <0x80>]
        #expect(tok.encode(text: "😀") == [10, 100 + 0xF0, 100 + 0x9F, 100 + 0x98, 100 + 0x80])

        // Added special tokens split before normalizer runs
        #expect(tok.encode(text: "<|endoftext|>hi") == [3, 33])

        // Without byte fallback, consecutive unknown scalars fuse into a single <unk>
        let noByte = try Self.makeEncodeFixture(byteFallback: false, fuseUnk: true)
        #expect(noByte.encode(text: "xyz") == [10, 0])
    }

    @Test func encodesAlignmentNormalizerStripsPunctuationAndKeepsDecimalDot() throws {
        let tok = try Self.makeEncodeFixture(alignmentNormalizer: true)
        // Pure punctuation strips to empty -> []
        #expect(tok.encode(text: "...!?,—").isEmpty)
        // Punctuation around words stripped; decimal dot between digits kept; Arabic decimal U+066B -> '.'
        #expect(tok.encode(text: "  hi,  ab! ") == [33, 32])
        #expect(tok.encode(text: "12.3.") == [35, 19, 18])
        #expect(tok.encode(text: "12\u{066B}3") == [35, 19, 18])
    }

    @Test func distinguishesCanonicalEquivalentUTF8Keys() throws {
        let tok = try Self.makeEncodeFixture(byteFallback: true)
        // Precomposed "é" (U+00E9) is in vocab (20), while decomposed "e\u{0301}" splits into "e" (21) + UTF-8 bytes of U+0301 [0xCC, 0x81]
        #expect(tok.encode(text: "é") == [10, 20])
        #expect(tok.encode(text: "e\u{0301}") == [10, 21, 100 + 0xCC, 100 + 0x81])
    }

    private static var realNanoSnapshotURL: URL {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"]
            ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appending(path: ".cache/oppi-cohere/nano-snapshot", directoryHint: .isDirectory)
    }

    @Test func syntheticPrecompiledTrieAndRealNormalizerSequence() throws {
        let fixtureDir = try #require(
            TestFixtures.bundle.resourceURL?.appending(path: "cohere-tokenizer")
        )
        let normData = try Data(contentsOf: fixtureDir.appending(path: "synthetic-normalizers.json"))
        let normRoot = try #require(
            (try JSONSerialization.jsonObject(with: normData)) as? [String: Any]
        )
        let mainNorm = try #require(normRoot["main_normalizer"] as? [String: Any])
        let alignNorm = try #require(normRoot["alignment_normalizer"] as? [String: Any])
        let alignTokConfigData = try Data(
            contentsOf: fixtureDir.appending(path: "alignment_tokenizer_config.json")
        )

        var vocab: [String: Int] = [
            "<unk>": 0,
            "▁": 10,
            "A": 11,
            "1": 12,
            "2": 13,
            "3": 14,
            ".": 15,
            "f": 16,
            "i": 17,
            "l": 18,
            "e": 19,
            "é": 20,
            "u": 21,
            "n": 22,
            "k": 23,
            "①": 24,
            "②": 25,
            "▁file": 30,
            "▁12": 31,
            "▁unk": 32,
        ]
        for byte in 0 ..< 256 {
            vocab[String(format: "<0x%02X>", byte)] = 100 + byte
        }
        let merges: [[String]] = [
            ["▁", "f"], ["▁f", "i"], ["▁fi", "l"], ["▁fil", "e"],
            ["▁", "1"], ["▁1", "2"],
            ["▁", "u"], ["▁u", "n"], ["▁un", "k"],
        ]
        vocab["▁f"] = 40
        vocab["▁fi"] = 41
        vocab["▁fil"] = 42
        vocab["▁1"] = 43
        vocab["▁u"] = 44
        vocab["▁un"] = 45

        func makeTok(normalizer: [String: Any], tokenizerConfigJSON: Data?) throws -> CohereTokenizer {
            let root: [String: Any] = [
                "added_tokens": [
                    ["id": 0, "content": "<unk>", "special": true, "lstrip": false, "rstrip": false, "normalized": false],
                ],
                "normalizer": normalizer,
                "model": [
                    "type": "BPE",
                    "unk_token": "<unk>",
                    "byte_fallback": true,
                    "fuse_unk": true,
                    "ignore_merges": false,
                    "vocab": vocab,
                    "merges": merges,
                ],
            ]
            return try CohereTokenizer(
                tokenizerJSON: JSONSerialization.data(withJSONObject: root),
                processorConfigJSON: nil,
                tokenizerConfigJSON: tokenizerConfigJSON
            )
        }

        let mainTok = try makeTok(normalizer: mainNorm, tokenizerConfigJSON: nil)
        let alignTok = try makeTok(normalizer: alignNorm, tokenizerConfigJSON: alignTokConfigData)

        // Darts Precompiled trie fast path (< 6 UTF-8 bytes): full-width, ligature, ideographic space, NFD é
        #expect(mainTok.encode(text: "Ａ") == [10, 11])
        #expect(mainTok.encode(text: "ﬁle") == [30])
        #expect(mainTok.encode(text: "e\u{0301}") == [10, 20])
        #expect(mainTok.encode(text: "Ａ\u{3000}ﬁle") == [10, 11, 30])
        #expect(mainTok.encode(text: "１２．3") == [31, 15, 14])

        // Darts Precompiled per-scalar fallback (>= 6 UTF-8 bytes grapheme: full-width A + two combining marks = 7 bytes)
        // "Ａ" maps to "A" (11); U+0301 -> [0xCC, 0x81]; U+0323 -> [0xCC, 0xA3]
        #expect(
            mainTok.encode(text: "Ａ\u{0301}\u{0323}")
                == [10, 11, 100 + 0xCC, 100 + 0x81, 100 + 0xCC, 100 + 0xA3]
        )

        // Real alignment normalizer regex sequence + Precompiled + Strip
        #expect(alignTok.encode(text: "").isEmpty)
        #expect(alignTok.encode(text: "...!?,—").isEmpty)
        #expect(alignTok.encode(text: "  \u{001C}ﬁle, １２\u{066B}3. ") == [30, 31, 15, 14])
        #expect(alignTok.encode(text: "①\u{066B}②") == [10, 24, 15, 25])

        // split_special_tokens: true skips added-token splitting on alignment tokenizer ("<unk>" -> "▁unk"),
        // whereas main tokenizer keeps added-token splitting ("<unk>" -> [0]).
        #expect(mainTok.encode(text: "<unk>") == [0])
        #expect(alignTok.encode(text: "<unk>") == [32])

        // NFKC + casefold parity (U+0130, final sigma, sharp S, ligatures, full-width, half-width Katakana)
        #expect(CohereWordTimer.foldForAlignment("\u{0130}") == "i\u{0307}")
        #expect(CohereWordTimer.foldForAlignment("ΣΟΦΟΣ") == "σοφοσ")
        #expect(CohereWordTimer.foldForAlignment("σοφός") == "σοφόσ")
        #expect(CohereWordTimer.foldForAlignment("ς") == "σ")
        #expect(CohereWordTimer.foldForAlignment("Straße") == "strasse")
        #expect(CohereWordTimer.foldForAlignment("ﬁle") == "file")
        #expect(CohereWordTimer.foldForAlignment("１２３．４") == "123.4")
        #expect(CohereWordTimer.foldForAlignment("ｶﾀｶﾅ ﾊﾟﾋﾟﾌﾟﾍﾟﾎﾟ") == "カタカナ パピプペポ")
    }

    @Test(
        "Real Nano main + alignment tokenizers match 84 HF tokenizers cases",
        .enabled(
            if: FileManager.default.fileExists(
                atPath: CohereTokenizerEncodeTests.realNanoSnapshotURL.appending(path: "tokenizer.json").path
            ),
            "Requires local Cohere Nano snapshot at ~/.cache/oppi-cohere/nano-snapshot"
        )
    )
    func realNanoTokenizersMatchHuggingFaceFixture() throws {
        struct CaseRow: Decodable {
            let text: String
            let main_ids: [Int]
            let align_ids: [Int]
            let align_folded_ids: [Int]
        }

        let fixtureDir = try #require(
            TestFixtures.bundle.resourceURL?.appending(path: "cohere-tokenizer")
        )
        let snapshotDir = Self.realNanoSnapshotURL
        let mainTok = try CohereTokenizer(directory: snapshotDir)
        let alignTok = try CohereTokenizer(
            directory: snapshotDir.appending(path: CohereWordTimer.alignmentTokenizerDirectory)
        )
        let casesData = try Data(contentsOf: fixtureDir.appending(path: "cases.json"))
        let cases = try JSONDecoder().decode([CaseRow].self, from: casesData)
        #expect(cases.count >= 50)

        for row in cases {
            #expect(
                mainTok.encode(text: row.text) == row.main_ids,
                "main tokenizer mismatch for \(String(reflecting: row.text))"
            )
            #expect(
                alignTok.encode(text: row.text) == row.align_ids,
                "alignment tokenizer mismatch for \(String(reflecting: row.text))"
            )
            let folded = CohereWordTimer.foldForAlignment(row.text)
            #expect(
                alignTok.encode(text: folded) == row.align_folded_ids,
                "alignment folded mismatch for \(String(reflecting: row.text))"
            )
        }
    }
}

@Suite("Cohere word timing & alignment")
struct CohereWordTimingTests {
    @Test func ctcForcedAlignHandlesRepeatsAndTieBreaking() {
        // Classes: 0=A, 1=B, 2=blank. Targets: [0, 0, 1] -> requires blank between the two 0s (min frames = 4).
        let hi: Float = -0.1
        let lo: Float = -5.0
        // 5 frames: A, blank, A, B, blank
        let logProbs: [Float] = [
            hi, lo, lo,
            lo, lo, hi,
            hi, lo, lo,
            lo, hi, lo,
            lo, lo, hi,
        ]
        let path = CohereCTC.forcedAlign(logProbs: logProbs, classes: 3, targets: [0, 0, 1], blank: 2)
        #expect(path == [0, 2, 0, 1, 2])
        let spans = CohereCTC.mergeTokens(path ?? [], blank: 2)
        #expect(spans == [0 ..< 1, 2 ..< 3, 3 ..< 4])

        // Too few frames (3 < 3 labels + 1 repeat) -> nil
        let tooShort = Array(logProbs.prefix(9))
        #expect(CohereCTC.forcedAlign(logProbs: tooShort, classes: 3, targets: [0, 0, 1], blank: 2) == nil)
    }

    @Test func wordBoundariesPlaceRespectsWindowMinDurationAndInfeasibility() {
        // 40 frames (0..39); two words anchored at (4, 12) and (20, 30).
        // Plant strong peaks at start=6, end=14 and start=22, end=31.
        var starts = [Double](repeating: -4.0, count: 40)
        var ends = [Double](repeating: -4.0, count: 40)
        starts[6] = -0.05
        ends[14] = -0.05
        starts[22] = -0.05
        ends[31] = -0.05

        let placed = CohereWordBoundaries.place(
            startScores: starts,
            endScores: ends,
            anchors: [(4, 12), (20, 30)],
            window: 8,
            penalty: 0.05,
            minDuration: 6
        )
        #expect(placed?.count == 2)
        #expect(placed?[0].start == 6 && placed?[0].end == 14)
        #expect(placed?[1].start == 22 && placed?[1].end == 31)

        // Infeasible: 2 words requiring minDuration=10 each in only 12 positions -> nil
        let infeasible = CohereWordBoundaries.place(
            startScores: [Double](repeating: -1.0, count: 12),
            endScores: [Double](repeating: -1.0, count: 12),
            anchors: [(0, 6), (6, 11)],
            window: 4,
            penalty: 0.05,
            minDuration: 10
        )
        #expect(infeasible == nil)
    }

    @Test func wordTimerTimingSupportsSplit2FallbackAndKeepingText() {
        // 3 encoder frames (24 mel frames), 3 words with repeated label [0], [0], [0] -> needs 3+2=5 frames -> triggers split=2 (6 frames)!
        let classes = [0, 1] // 0 = label, 1 = blank
        let logProbs: [Float] = [
            -0.2, -2.0, // frame 0 -> split frames 0, 1
            -0.2, -2.0, // frame 1 -> split frames 2, 3
            -0.2, -2.0, // frame 2 -> split frames 4, 5
        ]
        let validFrames = 24
        let boundaryScores = [Float](repeating: -0.5, count: validFrames * 2)
        let targets: CohereWordTargets = [
            ("one", [0]),
            (",", []),
            ("two", [0]),
            ("three", [0]),
            ("!", []),
        ]
        let params = CohereWordTimer.Parameters(
            subsamplingFactor: 8, windowFrames: 12, penalty: 0.05, minDurationFrames: 4, wordStartToken: "▁"
        )
        let res = CohereWordTimer.timing(
            words: targets,
            classes: classes,
            logProbs: logProbs,
            boundaryScores: boundaryScores,
            validFrames: validFrames,
            parameters: params
        )
        #expect(res.error == nil)
        #expect(res.words.count == 3)
        #expect(res.ctcWords.count == 3)
        #expect(res.words[0].start < res.words[0].end)
        #expect(res.words[0].end <= res.words[1].start)
        #expect(res.words[1].end <= res.words[2].start)

        // keepingText attaches "," onto "two" and "!" onto "three"
        let kept = CohereWordTimer.keepingText(res.words, of: targets, chunkSeconds: 0.24) { range in
            targets[range].map(\.word).joined(separator: " ")
        }
        #expect(kept.map(\.text) == ["one", ", two", "three !"])

        // When minDuration makes placement infeasible, falls back to CTC words with descriptive error.
        let strictParams = CohereWordTimer.Parameters(
            subsamplingFactor: 8, windowFrames: 12, penalty: 0.05, minDurationFrames: 15, wordStartToken: "▁"
        )
        let fallback = CohereWordTimer.timing(
            words: targets,
            classes: classes,
            logProbs: logProbs,
            boundaryScores: boundaryScores,
            validFrames: validFrames,
            parameters: strictParams
        )
        #expect(fallback.error != nil)
        #expect(fallback.words == fallback.ctcWords)

        // logSigmoid numerical stability across extreme magnitudes
        #expect(abs(CohereWordTimer.logSigmoid(0) - Float(-log(2.0))) < 1e-6)
        #expect(abs(CohereWordTimer.logSigmoid(50)) < 1e-6)
        #expect(abs(CohereWordTimer.logSigmoid(-50) - (-50)) < 1e-5)
    }

    @Test func cpuAlignmentHeadsMatchScalarReference() throws {
        // Tiny deterministic head: encHidden=4, melBins=3, hidden=2, kernel=3, subframes=2, vocab=5, 1 block dilation=2.
        let cfg = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: 5,
            wordBoundaryLayer: 0,
            hiddenSize: 2,
            kernelSize: 3,
            wordBoundaryDilations: [2]
        )
        let tsW: [Float] = (0 ..< 20).map { Float($0 - 10) * 0.1 }
        let tsB: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5]
        let encW: [Float] = [0.2, -0.1, 0.3, 0.4, -0.5, 0.2, 0.1, -0.3]
        let encB: [Float] = [0.05, -0.05]
        let sub: [Float] = [0.1, 0.2, -0.1, 0.3]
        // PyTorch [out=2, in=3, K=3]
        let melRaw: [Float] = (0 ..< 18).map { Float($0 - 8) * 0.05 }
        let melTap = CohereAlignmentHeads.transposeConv1dToTapMajor(melRaw, outChannels: 2, inChannels: 3, kernelSize: 3)
        let melB: [Float] = [0.02, -0.03]

        let normW: [Float] = [1.1, 0.9]
        let normB: [Float] = [0.01, -0.02]
        let convRaw: [Float] = (0 ..< 12).map { Float($0 - 5) * 0.08 }
        let convTap = CohereAlignmentHeads.transposeConv1dToTapMajor(convRaw, outChannels: 2, inChannels: 2, kernelSize: 3)
        let convB: [Float] = [0.04, -0.01]
        let pwW: [Float] = [0.3, -0.2, 0.1, 0.4]
        let pwB: [Float] = [-0.02, 0.03]

        let outW: [Float] = [0.5, -0.4, -0.3, 0.6]
        let outB: [Float] = [0.1, -0.1]

        let heads = try CohereAlignmentHeads(
            config: cfg,
            encoderHiddenSize: 4,
            melBins: 3,
            subframes: 2,
            timestampWeight: tsW,
            timestampBias: tsB,
            encProjWeight: encW,
            encProjBias: encB,
            subframeEmbeddings: sub,
            melProjWeight: melTap,
            melProjBias: melB,
            blocks: [
                CohereAlignmentHeads.BlockWeights(
                    normWeight: normW,
                    normBias: normB,
                    convWeight: convTap,
                    convBias: convB,
                    dilation: 2,
                    padding: 2,
                    pointwiseWeight: pwW,
                    pointwiseBias: pwB
                ),
            ],
            classifierWeight: outW,
            classifierBias: outB
        )

        let encFrames = 3
        let melFrames = 6
        let validFrames = 5
        let hidden: [Float] = (0 ..< 12).map { Float($0 - 5) * 0.25 }
        let features: [Float] = (0 ..< 18).map { Float($0 - 9) * 0.15 }

        // Verify timestamp logits against scalar dot product
        let tsGot = heads.timestampLogits(hidden, frames: encFrames)
        #expect(tsGot.count == encFrames * 5)
        for t in 0 ..< encFrames {
            for v in 0 ..< 5 {
                var acc = tsB[v]
                for c in 0 ..< 4 { acc += hidden[t * 4 + c] * tsW[v * 4 + c] }
                #expect(abs(tsGot[t * 5 + v] - acc) < 1e-5)
            }
        }

        // Verify boundary logits against scalar reference (including zero mask past validFrames)
        let bndGot = heads.boundaryLogits(hidden, encoderFrames: encFrames, features: features, melFrames: melFrames, validFrames: validFrames)
        #expect(bndGot.count == melFrames * 2)
        // Frame 5 (>= validFrames=5) must be exactly zero
        #expect(bndGot[10] == 0 && bndGot[11] == 0)

        // Independent scalar reference for boundary head
        var x = [[Float]](repeating: [Float](repeating: 0, count: 2), count: melFrames)
        for f in 0 ..< melFrames {
            let e = f / 2
            let s = f % 2
            for o in 0 ..< 2 {
                var ep = encB[o]
                for c in 0 ..< 4 { ep += hidden[e * 4 + c] * encW[o * 4 + c] }
                var mp = melB[o]
                for k in 0 ..< 3 {
                    let ti = f + k - 1
                    if ti >= 0, ti < melFrames {
                        for c in 0 ..< 3 { mp += features[ti * 3 + c] * melRaw[(o * 3 + c) * 3 + k] }
                    }
                }
                x[f][o] = ep + sub[s * 2 + o] + mp
            }
        }
        var sum: Float = 0
        for f in 0 ..< validFrames { for o in 0 ..< 2 { sum += x[f][o] } }
        let mean = sum / Float(validFrames * 2)
        var varSum: Float = 0
        for f in 0 ..< validFrames { for o in 0 ..< 2 { let d = x[f][o] - mean; varSum += d * d } }
        let invStd = 1.0 / sqrtf(varSum / Float(validFrames * 2) + 1e-5)
        var norm = [[Float]](repeating: [0, 0], count: melFrames)
        for f in 0 ..< validFrames {
            for o in 0 ..< 2 { norm[f][o] = (x[f][o] - mean) * invStd * normW[o] + normB[o] }
        }
        var cOut = [[Float]](repeating: [0, 0], count: melFrames)
        for f in 0 ..< melFrames {
            for o in 0 ..< 2 {
                var acc = convB[o]
                for k in 0 ..< 3 {
                    let ti = f + k * 2 - 2
                    if ti >= 0, ti < melFrames {
                        for c in 0 ..< 2 { acc += norm[ti][c] * convRaw[(o * 2 + c) * 3 + k] }
                    }
                }
                cOut[f][o] = acc * 0.5 * (1.0 + erff(acc / Float(2).squareRoot()))
            }
        }
        for f in 0 ..< melFrames {
            for o in 0 ..< 2 {
                var pw = pwB[o]
                for c in 0 ..< 2 { pw += cOut[f][c] * pwW[o * 2 + c] }
                x[f][o] += pw
            }
        }
        for f in 0 ..< validFrames {
            for o in 0 ..< 2 {
                var ref = outB[o]
                for c in 0 ..< 2 { ref += x[f][c] * outW[o * 2 + c] }
                #expect(abs(bndGot[f * 2 + o] - ref) < 1e-5)
            }
        }

        // Multi-block (> 32 frames) timestampLogProbs matches unblocked selectLogSoftmax(timestampLogits)
        let multiFrames = 40
        let multiHidden: [Float] = (0 ..< (multiFrames * 4)).map { Float(($0 % 17) - 8) * 0.2 }
        let classes = [0, 2, 4]
        let blocked = heads.timestampLogProbs(multiHidden, frames: multiFrames, classes: classes)
        let refLogProbs = CohereAlignmentHeads.selectLogSoftmax(
            logits: heads.timestampLogits(multiHidden, frames: multiFrames),
            frames: multiFrames,
            vocabSize: cfg.vocabSize,
            classes: classes
        )
        #expect(blocked.count == refLogProbs.count)
        for i in blocked.indices {
            #expect(abs(blocked[i] - refLogProbs[i]) < 1e-5)
        }
    }

    @Test func wordTimerRejectsAlignmentVocabLargerThanHeads() throws {
        let cfg = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: 4,
            wordBoundaryLayer: 0,
            hiddenSize: 2,
            kernelSize: 3,
            wordBoundaryDilations: [1]
        )
        let heads = try CohereAlignmentHeads(
            config: cfg,
            encoderHiddenSize: 2,
            melBins: 2,
            subframes: 2,
            timestampWeight: [Float](repeating: 0, count: 4 * 2),
            timestampBias: [Float](repeating: 0, count: 4),
            encProjWeight: [Float](repeating: 0, count: 2 * 2),
            encProjBias: [Float](repeating: 0, count: 2),
            subframeEmbeddings: [Float](repeating: 0, count: 2 * 2),
            melProjWeight: [Float](repeating: 0, count: 3 * 2 * 2),
            melProjBias: [Float](repeating: 0, count: 2),
            blocks: [],
            classifierWeight: [Float](repeating: 0, count: 2 * 2),
            classifierBias: [Float](repeating: 0, count: 2)
        )
        // Vocab has max id 5 (vocabSize = 6 > heads.config.vocabSize = 4) even though blank "▁" is at id 3.
        let tokRoot: [String: Any] = [
            "model": [
                "type": "BPE",
                "vocab": ["a": 0, "b": 1, "c": 2, "▁": 3, "d": 4, "e": 5],
                "merges": [] as [[String]],
            ],
        ]
        let tokData = try JSONSerialization.data(withJSONObject: tokRoot)
        let tok = try CohereTokenizer(tokenizerJSON: tokData, processorConfigJSON: nil)
        #expect(throws: CohereError.self) {
            _ = try CohereWordTimer(
                heads: heads,
                tokenizer: tok,
                alignmentTokenizer: tok,
                parameters: CohereWordTimer.Parameters()
            )
        }
    }
}

@Suite("Cohere mmap weight store")
struct CohereWeightStoreTests {
    @Test func planBuffersHandlesOddFileSizeNonPageOffsetsAndMultiBufferSplits() throws {
        let pageSize = 16_384
        // Odd file size: 3 full pages + 1,337 trailing bytes (not a multiple of pageSize).
        let fileSize = UInt64(3 * pageSize + 1_337)
        // Cap each buffer to 2 pages (+ an unaligned extra 500 bytes that must round down to 2 pages).
        let maxBuffer = 2 * pageSize + 500

        let tensors: [CoherePackedManifest.TensorEntry] = [
            // Starts at 0, stays in page 0.
            .init(name: "t0", dtype: "bf16", shape: [64], offset: 0, length: 128),
            // Non-page offset inside page 0.
            .init(name: "t1", dtype: "bf16", shape: [128], offset: 256, length: 256),
            // Straddles the page 0 -> page 1 boundary.
            .init(name: "t2", dtype: "f32", shape: [256], offset: UInt64(pageSize - 256), length: 1_024),
            // Starts mid-page 1 and extends into page 2: cannot fit in buffer 0 (which already starts at 0
            // and would need 3 pages > 2-page cap), so forces a second page-aligned buffer starting at page 1.
            .init(name: "t3", dtype: "u8", shape: [1, 20_000], offset: UInt64(pageSize + 1_024), length: 20_000),
            // Non-page offset inside the partial tail page (page 3), reaching exact EOF.
            .init(name: "t4", dtype: "bf16", shape: [256], offset: UInt64(3 * pageSize + 512), length: 825),
        ]

        let (mappedLength, plans) = try CohereWeightStore.planBuffers(
            tensors: tensors,
            fileSize: fileSize,
            pageSize: pageSize,
            maxBufferLength: maxBuffer
        )

        #expect(mappedLength == 4 * pageSize)
        #expect(plans.count == 3)

        // Buffer 0: pages [0, 2) holding t0, t1, t2.
        #expect(plans[0].fileStart == 0)
        #expect(plans[0].fileEnd == UInt64(2 * pageSize))
        #expect(plans[0].entries.map(\.name) == ["t0", "t1", "t2"])

        // Buffer 1: pages [1, 3) holding t3 (shares boundary page 1 with buffer 0).
        #expect(plans[1].fileStart == UInt64(pageSize))
        #expect(plans[1].fileEnd == UInt64(3 * pageSize))
        #expect(plans[1].entries.map(\.name) == ["t3"])

        // Buffer 2: pages [3, 4) holding t4 in the rounded-up tail page.
        #expect(plans[2].fileStart == UInt64(3 * pageSize))
        #expect(plans[2].fileEnd == UInt64(4 * pageSize))
        #expect(plans[2].entries.map(\.name) == ["t4"])

        // Verify page alignment of every buffer and preservation of 256-byte tensor alignment.
        for plan in plans {
            #expect(plan.fileStart % UInt64(pageSize) == 0)
            #expect(plan.fileEnd % UInt64(pageSize) == 0)
            #expect(plan.byteLength > 0)
            #expect(plan.byteLength % pageSize == 0)
            #expect(plan.byteLength <= 2 * pageSize)
            for entry in plan.entries {
                let relOffset = entry.offset - plan.fileStart
                #expect(relOffset + UInt64(entry.length) <= UInt64(plan.byteLength))
                #expect(relOffset % 256 == entry.offset % 256)
            }
        }
    }

    @Test func planBuffersRejectsOutOfBoundsAndOversizedSingleTensor() throws {
        let pageSize = 16_384
        let fileSize = UInt64(2 * pageSize + 512)

        // Past EOF.
        #expect(throws: CohereError.self) {
            _ = try CohereWeightStore.planBuffers(
                tensors: [.init(name: "bad", dtype: "u8", shape: [1024], offset: UInt64(2 * pageSize), length: 1_024)],
                fileSize: fileSize,
                pageSize: pageSize,
                maxBufferLength: 4 * pageSize
            )
        }

        // Single tensor spans 2 pages (straddling boundary) when maxBufferLength is 1 page.
        #expect(throws: CohereError.bufferAllocationFailed(2 * pageSize)) {
            _ = try CohereWeightStore.planBuffers(
                tensors: [.init(name: "wide", dtype: "u8", shape: [512], offset: UInt64(pageSize - 256), length: 512)],
                fileSize: fileSize,
                pageSize: pageSize,
                maxBufferLength: pageSize
            )
        }

        // Zero-length tensor is rejected.
        #expect(throws: CohereError.self) {
            _ = try CohereWeightStore.planBuffers(
                tensors: [.init(name: "zero", dtype: "u8", shape: [0], offset: 256, length: 0)],
                fileSize: fileSize,
                pageSize: pageSize,
                maxBufferLength: 4 * pageSize
            )
        }

        // Negative-length tensor is rejected.
        #expect(throws: CohereError.self) {
            _ = try CohereWeightStore.planBuffers(
                tensors: [.init(name: "neg", dtype: "u8", shape: [1], offset: 256, length: -1)],
                fileSize: fileSize,
                pageSize: pageSize,
                maxBufferLength: 4 * pageSize
            )
        }
    }

    @Test func weightStoreMmapsOddFileAcrossMultipleNoCopyBuffersAndKeepsMappingAlivePerBuffer() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pageSize = Int(getpagesize())
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cohere-mmap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Odd file size: 3 pages + 1,337 bytes.
        let fileLength = 3 * pageSize + 1_337
        var payload = Data(count: fileLength)
        payload.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0 ..< fileLength {
                ptr[i] = UInt8((i &* 31 &+ 17) & 0xFF)
            }
        }
        try payload.write(to: tempDir.appendingPathComponent("weights.bin"))

        let entries: [CoherePackedManifest.TensorEntry] = [
            .init(name: "a", dtype: "u8", shape: [512], offset: 256, length: 512),
            .init(name: "b", dtype: "u8", shape: [1_024], offset: UInt64(pageSize - 256), length: 1_024),
            .init(name: "c", dtype: "u8", shape: [2_048], offset: UInt64(2 * pageSize + 512), length: 2_048),
            .init(name: "d", dtype: "u8", shape: [777], offset: UInt64(3 * pageSize + 512), length: 777),
        ]
        let manifest = CoherePackedManifest(
            version: CoherePackedManifest.currentVersion,
            format: .nano8,
            totalWeightBytes: UInt64(fileLength),
            tensors: entries,
            timingTensors: nil
        )

        // Force > 1 buffer with a 2-page maxBufferLength cap.
        let retainedTailSlice: CohereBufferSlice
        do {
            let store = try CohereWeightStore(
                directory: tempDir,
                manifest: manifest,
                device: device,
                maxBufferLength: 2 * pageSize
            )
            #expect(store.buffers.count == 2)
            #expect(store.residentBytes == 4 * pageSize)

            for buffer in store.buffers {
                #expect(buffer.length % pageSize == 0)
                #expect(buffer.length <= 2 * pageSize)
                #expect(buffer.storageMode == .shared)
            }

            for entry in entries {
                let slice = try store.slice(entry.name)
                #expect(slice.length == entry.length)
                #expect(slice.shape == entry.shape)
                #expect(slice.offset % 256 == Int(entry.offset % 256))
                let actual = Data(
                    bytes: slice.buffer.contents().advanced(by: slice.offset),
                    count: slice.length
                )
                let expected = payload.subdata(in: Int(entry.offset) ..< Int(entry.offset) + entry.length)
                #expect(actual == expected)
            }

            retainedTailSlice = try store.slice("d")
        }

        // After `store` is deallocated, `retainedTailSlice.buffer` must keep the underlying mmap valid.
        let entryD = try #require(entries.last)
        let afterRelease = Data(
            bytes: retainedTailSlice.buffer.contents().advanced(by: retainedTailSlice.offset),
            count: retainedTailSlice.length
        )
        let expectedD = payload.subdata(in: Int(entryD.offset) ..< Int(entryD.offset) + entryD.length)
        #expect(afterRelease == expectedD)
    }
}
