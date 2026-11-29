import Foundation
import Testing
@testable import Oppi

@MainActor
@Suite("Audio waveform store")
struct AudioWaveformStoreTests {
    private func source() -> AuthenticatedMediaSource {
        AuthenticatedMediaSource(
            url: URL(string: "https://server.example.com/files/current?path=\(UUID().uuidString).mp3")!,
            authorizationHeaderValue: "Bearer test",
            tlsCertFingerprint: nil,
            contentTypeHint: "audio/mpeg",
            sourceFileExtension: "mp3"
        )
    }

    /// A store over a file of `bytes` whose version is `etag`; it counts the decodes.
    private func store(
        bytes: LockedValue<Int64>,
        etag: LockedValue<String>,
        decodes: LockedValue<Int>
    ) -> AudioWaveformStore {
        AudioWaveformStore(
            analyze: { _, _ in
                decodes.mutate { $0 += 1 }
                return [0.5, 1]
            },
            readHead: { source in
                RemoteFileHead(
                    byteCount: bytes.value,
                    modifiedAt: nil,
                    version: FileVersion(location: source.url.absoluteString, etag: etag.value)
                )
            }
        )
    }

    @Test func aFileOverTheEagerLimitIsDecodedOnlyOncePlayed() async {
        let source = source()
        let decodes = LockedValue(0)
        let store = store(bytes: LockedValue(12 * 1024 * 1024), etag: LockedValue("\"v1\""), decodes: decodes)

        #expect(await store.levels(for: source, upTo: AudioWaveformStore.eagerBytes) == nil)
        #expect(decodes.value == 0, "showing a card must not download a file over the eager limit")

        #expect(await store.levels(for: source, upTo: AudioWaveformStore.maximumBytes) == [0.5, 1])
        #expect(decodes.value == 1)
    }

    @Test func aFileOverTheMaximumKeepsThePlainLine() async {
        let decodes = LockedValue(0)
        let store = store(
            bytes: LockedValue(AudioWaveformStore.maximumBytes + 1),
            etag: LockedValue("\"v1\""),
            decodes: decodes
        )
        #expect(await store.levels(for: source(), upTo: .max) == nil)
        #expect(decodes.value == 0)
    }

    @Test func levelsAreDecodedOncePerFileVersion() async {
        let source = source()
        let etag = LockedValue("\"v1\"")
        let decodes = LockedValue(0)
        let store = store(bytes: LockedValue(1024), etag: etag, decodes: decodes)

        _ = await store.levels(for: source, upTo: AudioWaveformStore.eagerBytes)
        _ = await store.levels(for: source, upTo: AudioWaveformStore.eagerBytes)
        #expect(decodes.value == 1, "an unchanged file reuses its levels")
        #expect(store.cachedLevels(for: source) == [0.5, 1])

        etag.mutate { $0 = "\"v2\"" }
        _ = await store.levels(for: source, upTo: AudioWaveformStore.eagerBytes)
        #expect(decodes.value == 2, "a rewritten file is decoded again")
    }
}

/// A value the store's `@Sendable` closures read and change.
private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
