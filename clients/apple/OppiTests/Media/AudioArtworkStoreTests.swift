import Foundation
import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Audio artwork store")
struct AudioArtworkStoreTests {
    /// A source whose media-info route (and so its artwork route) is unique to the test.
    private func source() -> AuthenticatedMediaSource {
        let id = UUID().uuidString
        return AuthenticatedMediaSource(
            url: URL(string: "https://server.example.com/files/current?path=\(id).mp3")!,
            authorizationHeaderValue: "Bearer test",
            tlsCertFingerprint: nil,
            contentTypeHint: "audio/mpeg",
            sourceFileExtension: "mp3",
            mediaInfoURL: URL(string: "https://server.example.com/files/current/media-info?path=\(id).mp3")!
        )
    }

    private func request(_ source: AuthenticatedMediaSource, embeds: Bool) -> AudioArtworkRequest {
        let info = MediaInfo(
            durationSeconds: 4,
            format: nil,
            tags: MediaInfo.Tags(title: "Harbor Lights", artist: "Mara Ellison", album: nil),
            artwork: embeds ? MediaInfo.Artwork(mimeType: "image/png") : nil
        )
        return AudioArtworkRequest(
            label: AudioTrackLabel(fileName: "harbor.mp3", info: info),
            info: info,
            source: source
        )
    }

    /// A solid orange PNG: its dominant colour is unmistakable.
    private func coverPNG() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).pngData { context in
            UIColor(red: 1, green: 0.5, blue: 0, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
    }

    @Test func servesTheEmbeddedCoverAndRevalidatesItsVersion() async throws {
        let source = source()
        let artworkURL = try #require(source.artworkURL)
        #expect(artworkURL.path == "/files/current/media-artwork")
        let version = FileVersion(location: artworkURL.absoluteString, etag: "\"v1\"")
        let png = coverPNG()
        let held = LockedBox<[FileVersion?]>([])
        let store = AudioArtworkStore { _, holding in
            held.mutate { $0.append(holding) }
            return holding == version ? .notModified(version) : .modified(png, version: version)
        }
        let request = request(source, embeds: true)
        // Before the first fetch there is nothing to show at once: the placeholder stays.
        #expect(store.immediateArtwork(for: request) == nil)

        let first = await store.artwork(for: request)
        #expect(first.origin == .embedded)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        first.tint.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        #expect(red > 0.9 && green > 0.4 && green < 0.6 && blue < 0.1)
        #expect(store.immediateArtwork(for: request)?.image === first.image)

        let second = await store.artwork(for: request)
        #expect(second.image === first.image)
        #expect(held.value == [nil, version], "the second ask holds the first version and gets 304")
    }

    @Test func drawsACoverWhenTheFileHasNoneOrItsCoverIsUnusable() async {
        let missing = AudioArtworkStore { _, _ in throw FileDownloadError.rejected(status: 404, message: nil) }
        #expect(await missing.artwork(for: request(source(), embeds: true)).origin == .generated)

        let corrupt = AudioArtworkStore { _, _ in .modified(Data("not an image".utf8), version: nil) }
        #expect(await corrupt.artwork(for: request(source(), embeds: true)).origin == .generated)

        let untouched = AudioArtworkStore { _, _ in
            Issue.record("a file without a cover must not be asked for one")
            throw URLError(.badURL)
        }
        let drawn = request(source(), embeds: false)
        #expect(untouched.immediateArtwork(for: drawn)?.origin == .generated)
        #expect(await untouched.artwork(for: drawn).origin == .generated)
    }

    @Test func theDrawnCoverIsTheSameForTheSameTrack() {
        let store = AudioArtworkStore { _, _ in throw URLError(.badURL) }
        let one = store.generatedArtwork(for: AudioCoverDesign(title: "Episode 12", artist: nil))
        let again = store.generatedArtwork(for: AudioCoverDesign(title: "Episode 12", artist: nil))
        #expect(one.image === again.image)
    }
}

/// A value the store's `@Sendable` loader can append to.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
