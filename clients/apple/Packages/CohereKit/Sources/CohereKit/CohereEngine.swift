// Cohere Transcribe 2 — on-device Metal 4 batch engine actor.
//
// The batch path is Yuwp's `CohereTranscriber.transcribe`: audio over 35 s split at
// quiet points (`CohereAudioFrontEnd.chunkRanges`), each chunk encoded and decoded
// greedily, and the chunks' text joined as its `join` does (here
// `CohereTokenizer.joinChunks`).
//
// Public entry point for Oppi's on-device Cohere dictation: loads a packed
// directory produced by `CohereConverter`, prebuilds every Metal 4 pipeline
// from `Cohere.metallib`, and runs batch transcription on 16 kHz mono Float32 PCM.

import Dispatch
import Foundation
import Metal
import OSLog

private let cohereEngineLogger = Logger(subsystem: "dev.chenda.CohereKit", category: "CohereEngine")

@available(iOS 26, macOS 26, *)
public actor CohereEngine: CohereLiveEngine {
    private struct LoadedComponents: @unchecked Sendable {
        let config: CohereConfig
        let tokenizer: CohereTokenizer
        let weightStore: CohereWeightStore
        let commandQueue: MTLCommandQueue
        let encoderRunner: CohereEncoderRunner
        let decoderRunner: CohereDecoderRunner
        let wordTimer: CohereWordTimer?
    }

    /// Dedicated serial queue so synchronous GPU waits never occupy Swift's cooperative thread pool.
    private let executorQueue: DispatchSerialQueue

    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    nonisolated public var liveExecutorQueue: DispatchSerialQueue? {
        executorQueue
    }

    nonisolated public var liveWordTimer: (any CohereLiveWordTiming)? {
        wordTimer
    }

    public var residentBytes: Int {
        weightStore.residentBytes
            + encoderRunner.residentScratchBytes
            + decoderRunner.residentScratchBytes
            + (wordTimer?.residentBytes ?? 0)
    }

    /// Word timer backed by the checkpoint's GPU alignment heads and alignment tokenizer,
    /// or `nil` if the converted directory does not ship timing head weights / alignment tokenizer.
    nonisolated public let wordTimer: CohereWordTimer?

    private let config: CohereConfig
    private let tokenizer: CohereTokenizer
    private let frontEnd = CohereAudioFrontEnd()
    private let weightStore: CohereWeightStore
    private let commandQueue: MTLCommandQueue
    private let encoderRunner: CohereEncoderRunner
    private let decoderRunner: CohereDecoderRunner

    /// Last transcription's per-stage timing breakdown (for dev benchmarking).
    public private(set) var lastTimings = CohereStageTimings()
    /// Last transcription's greedy token ids, one array per 35 s chunk (for dev parity checks).
    public private(set) var lastTokenIDs: [[Int]] = []
    /// Argmax masks built so far, one per set of suppressed scripts.
    private var suppressionMasks: [CohereSuppressedScripts: MTLBuffer] = [:]

    /// Loads a packed model directory produced by `CohereConverter` and prebuilds
    /// every Metal 4 compute pipeline from the metallib at `metallibURL`.
    public init(modelDirectory: URL, metallibURL: URL) async throws {
        let queue = DispatchSerialQueue(label: "dev.chenda.CohereKit.cohere-engine", qos: .userInitiated)
        let loaded: LoadedComponents = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try Self.loadComponents(
                        modelDirectory: modelDirectory,
                        metallibURL: metallibURL
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        self.executorQueue = queue
        self.config = loaded.config
        self.tokenizer = loaded.tokenizer
        self.weightStore = loaded.weightStore
        self.commandQueue = loaded.commandQueue
        self.encoderRunner = loaded.encoderRunner
        self.decoderRunner = loaded.decoderRunner
        self.wordTimer = loaded.wordTimer
    }

    private static func loadComponents(modelDirectory: URL, metallibURL: URL) throws -> LoadedComponents {
        guard CohereDeviceSupport.current().metal4 else {
            throw CohereError.metal4Unsupported
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw CohereError.metalDeviceUnavailable
        }
        guard let queue = device.makeCommandQueue() else {
            throw CohereError.metalCommandFailed("failed to create MTLCommandQueue")
        }

        let library = try device.makeLibrary(URL: metallibURL)

        let config = try CohereConfig.load(from: modelDirectory)
        let tokenizer = try CohereTokenizer(directory: modelDirectory)
        try tokenizer.validate(against: config)

        let manifestURL = modelDirectory.appendingPathComponent("cohere-packed.json")
        guard let manifestData = FileManager.default.contents(atPath: manifestURL.path) else {
            throw CohereError.missingFile(manifestURL.path)
        }
        let manifest: CoherePackedManifest
        do {
            manifest = try JSONDecoder().decode(CoherePackedManifest.self, from: manifestData)
        } catch {
            throw CohereError.invalidManifest(error.localizedDescription)
        }
        guard manifest.version == CoherePackedManifest.currentVersion else {
            throw CohereError.invalidManifest("unsupported manifest version \(manifest.version)")
        }

        let store = try CohereWeightStore(directory: modelDirectory, manifest: manifest, device: device)
        let encoder = try CohereEncoderRunner(config: config, store: store, device: device, library: library)
        let decoder = try CohereDecoderRunner(
            config: config.decoder,
            maxPromptTokens: try tokenizer.promptTokenIDs(language: nil, mode: "").count,
            store: store,
            device: device,
            library: library
        )

        let timer: CohereWordTimer?
        let alignTokURL = modelDirectory
            .appendingPathComponent(CohereWordTimer.alignmentTokenizerDirectory)
            .appendingPathComponent("tokenizer.json")
        if config.alignmentHead != nil,
           let timingTensors = manifest.timingTensors,
           !timingTensors.isEmpty,
           FileManager.default.fileExists(atPath: alignTokURL.path) {
            do {
                timer = try CohereWordTimer(
                    directory: modelDirectory,
                    config: config,
                    tokenizer: tokenizer,
                    device: device,
                    library: library,
                    commandQueue: queue
                )
            } catch {
                cohereEngineLogger.error("Failed to load Cohere word timer; continuing without word timing: \(error.localizedDescription, privacy: .public)")
                timer = nil
            }
        } else {
            timer = nil
        }

        return LoadedComponents(
            config: config,
            tokenizer: tokenizer,
            weightStore: store,
            commandQueue: queue,
            encoderRunner: encoder,
            decoderRunner: decoder,
            wordTimer: timer
        )
    }

    /// Transcribe 16 kHz mono Float32 samples.
    /// - Parameters:
    ///   - samples: 16 kHz mono Float32 PCM samples.
    ///   - language: One of `ar de el en es fr it ja ko nl pl pt vi zh`, or `nil` (auto).
    ///   - mode: `"clean"` or `"verbatim"` prompt slot.
    ///   - suppressing: Scripts the decode may not write.
    public func transcribe(
        samples: [Float],
        language: String?,
        mode: String,
        suppressing: CohereSuppressedScripts
    ) async throws -> String {
        try transcription(samples: samples, language: language, mode: mode, scoring: false, suppressing: suppressing).text
    }

    /// `transcribe`, plus how confident the model was: the mean log-probability of the
    /// tokens it chose, the end-of-text token included (`CohereScoredTranscript`).
    public func transcribeScored(samples: [Float], language: String?, mode: String) async throws -> CohereScoredTranscript {
        let result = try transcription(samples: samples, language: language, mode: mode, scoring: true, suppressing: [])
        let score = result.logProbs.isEmpty
            ? -Double.infinity
            : result.logProbs.reduce(0) { $0 + Double($1) } / Double(result.logProbs.count)
        return CohereScoredTranscript(text: result.text, meanLogProb: score)
    }

    private func transcription(
        samples: [Float],
        language: String?,
        mode: String,
        scoring: Bool,
        suppressing: CohereSuppressedScripts
    ) throws -> (text: String, logProbs: [Float]) {
        try Task.checkCancellation()
        let totalStart = CFAbsoluteTimeGetCurrent()
        let normalizedLang = try tokenizer.normalizedLanguage(language)
        _ = try tokenizer.promptTokenIDs(language: normalizedLang, mode: mode)

        guard samples.count >= CohereAudioFrontEnd.hopLength else {
            lastTimings = CohereStageTimings(totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart)
            lastTokenIDs = []
            return ("", [])
        }

        let ranges = CohereAudioFrontEnd.chunkRanges(samples)
        var texts: [String] = []
        texts.reserveCapacity(ranges.count)
        var chunkTokens: [[Int]] = []
        chunkTokens.reserveCapacity(ranges.count)
        var logProbs: [Float] = []

        var frontEndSec = 0.0
        var encoderSec = 0.0
        var crossKVSec = 0.0
        var decoderSec = 0.0
        var totalTokens = 0

        for range in ranges {
            try Task.checkCancellation()
            let chunk = Array(samples[range])
            let decoded = try decodeChunk(
                samples: chunk,
                language: normalizedLang,
                mode: mode,
                maxNewTokens: nil,
                stopOnRepetition: true,
                captureActivations: false,
                scoring: scoring,
                suppressing: suppressing
            )
            logProbs += decoded.tokenLogProbs
            frontEndSec += decoded.timings.frontEndSeconds
            encoderSec += decoded.timings.encoderSeconds
            crossKVSec += decoded.timings.crossKVSeconds
            decoderSec += decoded.timings.decoderSeconds
            totalTokens += decoded.tokens.count
            chunkTokens.append(decoded.tokens)
            if !decoded.text.isEmpty {
                texts.append(decoded.text)
            }
        }

        let totalSec = CFAbsoluteTimeGetCurrent() - totalStart
        lastTokenIDs = chunkTokens
        lastTimings = CohereStageTimings(
            frontEndSeconds: frontEndSec,
            encoderSeconds: encoderSec,
            crossKVSeconds: crossKVSec,
            decoderSeconds: decoderSec,
            totalSeconds: totalSec,
            generatedTokens: totalTokens,
            chunks: ranges.count
        )

        return (CohereTokenizer.joinChunks(texts, language: normalizedLang), logProbs)
    }

    /// Runs a single bounded-window encode + greedy decode pass for live dictation,
    /// without per-token scores. Convenience for `decodeWindow(..., scoring: false)`.
    public func decodeWindow(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int? = nil,
        stopOnRepetition: Bool = true,
        captureActivations: Bool = false
    ) async throws -> CohereWindowResult {
        try await decodeWindow(
            samples: samples,
            language: language,
            mode: mode,
            maxNewTokens: maxNewTokens,
            stopOnRepetition: stopOnRepetition,
            captureActivations: captureActivations,
            scoring: false,
            suppressing: []
        )
    }

    /// Runs a single bounded-window encode + greedy decode pass for live dictation.
    ///
    /// - Parameters:
    ///   - samples: 16 kHz mono Float32 PCM samples for one window (at most 35 s; live windows are ≤ 2 s).
    ///   - language: One of `ar de el en es fr it ja ko nl pl pt vi zh` (or BCP-47 variant), or `nil` (auto).
    ///   - mode: `"clean"` or `"verbatim"` prompt slot.
    ///   - maxNewTokens: Upper bound on generated tokens per window.
    ///   - stopOnRepetition: Stop early on repetition loops (`CohereDecoderRunner.isRepeating`).
    ///   - captureActivations: When `true` and `config.alignmentHead != nil`, reads back encoder
    ///     blocks `word_timestamp_layer` and `word_boundary_layer` as fp32 alongside the log-mel features.
    ///   - scoring: When `true`, also returns each chosen token's log-probability in the result's
    ///     `tokenLogProbs`. Off by default: the per-token score costs extra GPU work.
    ///   - suppressing: Scripts the decode may not write.
    public func decodeWindow(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int?,
        stopOnRepetition: Bool,
        captureActivations: Bool,
        scoring: Bool,
        suppressing: CohereSuppressedScripts
    ) async throws -> CohereWindowResult {
        try decodeChunk(
            samples: samples,
            language: language,
            mode: mode,
            maxNewTokens: maxNewTokens,
            stopOnRepetition: stopOnRepetition,
            captureActivations: captureActivations,
            scoring: scoring,
            suppressing: suppressing
        )
    }

    /// The argmax mask for `scripts`, built from the vocabulary on first use; nil when
    /// nothing is suppressed.
    private func suppressionMask(_ scripts: CohereSuppressedScripts) throws -> MTLBuffer? {
        guard !scripts.isEmpty else { return nil }
        if let mask = suppressionMasks[scripts] { return mask }
        let ids = (0 ..< tokenizer.vocabSize).filter { id in
            !tokenizer.isSpecialToken(id) && tokenizer.token(for: id).map(scripts.suppresses) == true
        }
        let mask = try decoderRunner.suppressionMask(ids)
        suppressionMasks[scripts] = mask
        return mask
    }

    private func decodeChunk(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int?,
        stopOnRepetition: Bool,
        captureActivations: Bool,
        scoring: Bool,
        suppressing: CohereSuppressedScripts
    ) throws -> CohereWindowResult {
        try Task.checkCancellation()
        let totalStart = CFAbsoluteTimeGetCurrent()
        let normalizedLang = try tokenizer.normalizedLanguage(language)
        let prompt = try tokenizer.promptTokenIDs(language: normalizedLang, mode: mode)

        guard samples.count >= CohereAudioFrontEnd.hopLength else {
            let timings = CohereStageTimings(totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart)
            return CohereWindowResult(text: "", tokens: [], activations: nil, timings: timings)
        }
        let suppressed = try suppressionMask(suppressing)

        return try autoreleasepool {
            let feStart = CFAbsoluteTimeGetCurrent()
            let (features, _, validFrames) = frontEnd.features(samples)
            let frontEndSec = CFAbsoluteTimeGetCurrent() - feStart
            guard validFrames > 0 else {
                let timings = CohereStageTimings(
                    frontEndSeconds: frontEndSec,
                    totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart
                )
                return CohereWindowResult(text: "", tokens: [], activations: nil, timings: timings)
            }

            let encoded = try encoderRunner.encodeAndBuildCrossKV(
                features: features,
                validFrames: validFrames,
                commandQueue: commandQueue,
                captureTiming: captureActivations
            )
            guard encoded.encodedFrames > 0 else {
                let timings = CohereStageTimings(
                    frontEndSeconds: frontEndSec,
                    encoderSeconds: encoded.encoderSeconds,
                    crossKVSeconds: encoded.crossKVSeconds,
                    totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart
                )
                return CohereWindowResult(text: "", tokens: [], activations: nil, timings: timings)
            }

            try Task.checkCancellation()
            let decoded = try decoderRunner.decode(
                prompt: prompt,
                crossKeys: encoded.keys,
                crossValues: encoded.values,
                encodedFrames: encoded.encodedFrames,
                commandQueue: commandQueue,
                maxNewTokens: maxNewTokens,
                stopOnRepetition: stopOnRepetition,
                scoring: scoring,
                suppressed: suppressed
            )

            let text = tokenizer.decode(tokens: decoded.tokens, skipSpecialTokens: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let timings = CohereStageTimings(
                frontEndSeconds: frontEndSec,
                encoderSeconds: encoded.encoderSeconds,
                crossKVSeconds: encoded.crossKVSeconds,
                decoderSeconds: decoded.decoderSeconds,
                totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart,
                generatedTokens: decoded.tokens.count,
                chunks: 1
            )
            return CohereWindowResult(
                text: text,
                tokens: decoded.tokens,
                activations: encoded.timingActivations,
                timings: timings,
                tokenLogProbs: decoded.logProbs
            )
        }
    }

    /// Creates a `CohereLiveSession` serialized directly on this engine's dedicated executor,
    /// timing its commits with the model's word timer.
    nonisolated public func makeLiveSession(
        config: CohereLiveConfig = CohereLiveConfig(),
        language: String?,
        mode: String = "clean"
    ) -> CohereLiveSession {
        CohereLiveSession(
            engine: self,
            config: config,
            language: language,
            mode: mode,
            wordTimer: wordTimer
        )
    }
}
