// Cohere Transcribe 2 — on-device Metal 4 batch engine actor.
//
// Public entry point for Oppi's on-device Cohere dictation: loads a packed
// directory produced by `CohereConverter`, prebuilds every Metal 4 pipeline
// from `Cohere.metallib`, and runs batch transcription on 16 kHz mono Float32 PCM.

import Dispatch
import Foundation
import Metal

public actor CohereEngine {
    private struct LoadedComponents: @unchecked Sendable {
        let config: CohereConfig
        let tokenizer: CohereTokenizer
        let weightStore: CohereWeightStore
        let commandQueue: MTLCommandQueue
        let encoderRunner: CohereEncoderRunner
        let decoderRunner: CohereDecoderRunner
    }

    /// Dedicated serial queue so synchronous GPU waits never occupy Swift's cooperative thread pool.
    private let executorQueue: DispatchSerialQueue

    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    public var residentBytes: Int {
        weightStore.residentBytes + encoderRunner.residentScratchBytes + decoderRunner.residentScratchBytes
    }
    private let config: CohereConfig
    private let tokenizer: CohereTokenizer
    private let frontEnd = CohereAudioFrontEnd()
    private let weightStore: CohereWeightStore
    private let commandQueue: MTLCommandQueue
    private let encoderRunner: CohereEncoderRunner
    private let decoderRunner: CohereDecoderRunner

    /// Last transcription's per-stage timing breakdown (for dev benchmarking).
    public private(set) var lastTimings = CohereStageTimings()

    /// Loads a packed model directory produced by `CohereConverter` and prebuilds
    /// every Metal 4 compute pipeline from `Cohere.metallib`.
    public init(modelDirectory: URL) async throws {
        try await self.init(modelDirectory: modelDirectory, metallibURL: nil)
    }

    internal init(modelDirectory: URL, metallibURL: URL?) async throws {
        let queue = DispatchSerialQueue(label: "dev.chenda.Oppi.cohere-engine", qos: .userInitiated)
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
    }

    private static func loadComponents(modelDirectory: URL, metallibURL: URL?) throws -> LoadedComponents {
        guard CohereDeviceSupport.current().metal4 else {
            throw CohereError.metal4Unsupported
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw CohereError.metalDeviceUnavailable
        }
        guard let queue = device.makeCommandQueue() else {
            throw CohereError.metalCommandFailed("failed to create MTLCommandQueue")
        }

        let resolvedMetallibURL = try metallibURL ?? Self.locateMetallib()
        let library = try device.makeLibrary(URL: resolvedMetallibURL)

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
        let decoder = try CohereDecoderRunner(config: config.decoder, store: store, device: device, library: library)

        return LoadedComponents(
            config: config,
            tokenizer: tokenizer,
            weightStore: store,
            commandQueue: queue,
            encoderRunner: encoder,
            decoderRunner: decoder
        )
    }

    /// Transcribe 16 kHz mono Float32 samples.
    /// - Parameters:
    ///   - samples: 16 kHz mono Float32 PCM samples.
    ///   - language: One of `ar de el en es fr it ja ko nl pl pt vi zh`, or `nil` (auto).
    ///   - mode: `"clean"` or `"verbatim"` prompt slot.
    public func transcribe(samples: [Float], language: String?, mode: String) async throws -> String {
        try Task.checkCancellation()
        let totalStart = CFAbsoluteTimeGetCurrent()
        let normalizedLang = try tokenizer.normalizedLanguage(language)
        let prompt = try tokenizer.promptTokenIDs(language: normalizedLang, mode: mode)

        guard samples.count >= CohereAudioFrontEnd.hopLength else {
            lastTimings = CohereStageTimings(totalSeconds: CFAbsoluteTimeGetCurrent() - totalStart)
            return ""
        }

        let ranges = CohereAudioFrontEnd.chunkRanges(samples)
        var texts: [String] = []
        texts.reserveCapacity(ranges.count)

        var frontEndSec = 0.0
        var encoderSec = 0.0
        var crossKVSec = 0.0
        var decoderSec = 0.0
        var totalTokens = 0

        for range in ranges {
            try Task.checkCancellation()
            try autoreleasepool {
                let chunk = Array(samples[range])
                let feStart = CFAbsoluteTimeGetCurrent()
                let (features, _, validFrames) = frontEnd.features(chunk)
                frontEndSec += CFAbsoluteTimeGetCurrent() - feStart
                guard validFrames > 0 else { return }

                let encoded = try encoderRunner.encodeAndBuildCrossKV(
                    features: features,
                    validFrames: validFrames,
                    commandQueue: commandQueue
                )
                encoderSec += encoded.encoderSeconds
                crossKVSec += encoded.crossKVSeconds

                guard encoded.encodedFrames > 0 else { return }

                try Task.checkCancellation()
                let decoded = try decoderRunner.decode(
                    prompt: prompt,
                    crossKeys: encoded.keys,
                    crossValues: encoded.values,
                    encodedFrames: encoded.encodedFrames,
                    commandQueue: commandQueue
                )
                decoderSec += decoded.decoderSeconds
                totalTokens += decoded.tokens.count

                let text = tokenizer.decode(tokens: decoded.tokens, skipSpecialTokens: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                texts.append(text)
            }
        }

        let totalSec = CFAbsoluteTimeGetCurrent() - totalStart
        lastTimings = CohereStageTimings(
            frontEndSeconds: frontEndSec,
            encoderSeconds: encoderSec,
            crossKVSeconds: crossKVSec,
            decoderSeconds: decoderSec,
            totalSeconds: totalSec,
            generatedTokens: totalTokens,
            chunks: ranges.count
        )

        return CohereTokenizer.joinChunks(texts, language: normalizedLang)
    }

    // MARK: - Metallib discovery

    internal static func locateMetallib(in bundle: Bundle = .main) throws -> URL {
        if let url = bundle.url(forResource: "Cohere", withExtension: "metallib") {
            return url
        }
        throw CohereError.metalLibraryNotFound
    }
}
