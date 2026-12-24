import DictationCore
import DictationRemote
import Foundation

/// A live session that sends keywords, and starts again without them when the server refuses the
/// session: some servers know no keywords, and a take must not end for that. On a slow link the
/// refusal comes after sound went out, so that sound is kept until the server first says something.
actor KeywordFallbackTransport: DictationTransport {
    nonisolated let updates: AsyncStream<DictationEvent>
    nonisolated private let updatesContinuation: AsyncStream<DictationEvent>.Continuation
    nonisolated private let withKeywords: any DictationTransport
    nonisolated private let plain: any DictationTransport
    private let onRefused: @Sendable () async -> Void

    private var asked: (vocabulary: [String], language: String?) = ([], nil)
    /// Sound sent since the start; nil once the server took the session or can no longer refuse it.
    private var unheard: [Data]? = []
    private var unheardBytes = 0
    /// The start without keywords, with the sound so far; set once and kept.
    private var switching: Task<DictationEngineInfo?, any Error>?
    private var forwarding: Task<Void, Never>?

    /// 20 s of 16 kHz PCM16: the kit gives a first session up after 10 s.
    private static let maxUnheardBytes = 640_000

    /// `onRefused` runs once `plain` started where `withKeywords` was refused.
    init(
        withKeywords: any DictationTransport, plain: any DictationTransport,
        onRefused: @escaping @Sendable () async -> Void
    ) {
        (updates, updatesContinuation) = AsyncStream.makeStream(of: DictationEvent.self)
        self.withKeywords = withKeywords
        self.plain = plain
        self.onRefused = onRefused
    }

    /// A refusal that can be about the keywords. A message that names a model reads as a missing
    /// one, also when it says that the model takes no keywords.
    static func mayRefuseKeywords(_ error: any Error) -> Bool {
        switch error {
        case TranscriptionServerError.refused, TranscriptionServerError.modelNeeded: true
        default: false
        }
    }

    func start(vocabulary: [String], language: String?) async throws -> DictationEngineInfo? {
        asked = (vocabulary, language)
        let info: DictationEngineInfo?
        do {
            info = try await withKeywords.start(vocabulary: vocabulary, language: language)
        } catch where canSwitch(error) {
            // Refused again, it was not about the keywords, and that is the reason to tell.
            info = try await switchToPlain()
        }
        forwarding = Task { await forward() }
        return info
    }

    func sendAudio(_ pcm16: Data) async throws {
        if unheard != nil {
            unheard?.append(pcm16)
            unheardBytes += pcm16.count
            // The switch sends what it finds here, in order.
            if switching != nil { return }
            if unheardBytes > Self.maxUnheardBytes { unheard = nil }
        }
        do {
            try await (switching == nil ? withKeywords : plain).sendAudio(pcm16)
        } catch where canSwitch(error) {
            // The refusal is on `updates` too, where the switch starts.
        }
    }

    func stop() async throws -> DictationTransportFinal {
        let final: DictationTransportFinal
        if let switching {
            _ = try await switching.value
            final = try await plain.stop()
        } else {
            do {
                final = try await withKeywords.stop()
            } catch where canSwitch(error) || switching != nil {
                _ = try await switchToPlain()
                final = try await plain.stop()
            }
        }
        // What the session said last is on `updates` before the final text.
        await forwarding?.value
        return final
    }

    nonisolated func cancel() {
        updatesContinuation.finish()
        withKeywords.cancel()
        plain.cancel()
    }

    private func canSwitch(_ error: any Error) -> Bool {
        unheard != nil && Self.mayRefuseKeywords(error)
    }

    private func switchToPlain() async throws -> DictationEngineInfo? {
        if let switching { return try await switching.value }
        let task = Task { try await startPlain() }
        switching = task
        return try await task.value
    }

    private func startPlain() async throws -> DictationEngineInfo? {
        let info = try await plain.start(vocabulary: asked.vocabulary, language: asked.language)
        while let next = unheard?.first {
            unheard?.removeFirst()
            try await plain.sendAudio(next)
        }
        unheard = nil
        await onRefused()
        return info
    }

    /// The engine reads `updates` before `start`, so the stream is this one's own.
    private func forward() async {
        for await event in withKeywords.updates {
            if case .engineLost(let error) = event, canSwitch(error) {
                do {
                    _ = try await switchToPlain()
                } catch {
                    updatesContinuation.yield(.engineLost(error))
                }
                break
            }
            unheard = nil
            updatesContinuation.yield(event)
        }
        if switching != nil {
            for await event in plain.updates { updatesContinuation.yield(event) }
        }
        updatesContinuation.finish()
    }
}
