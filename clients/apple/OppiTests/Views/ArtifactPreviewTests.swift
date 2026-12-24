import Foundation
import Testing
import UIKit

@testable import Oppi

/// What a preview reads and says. The files are the test's own; clips are read by the app's player
/// code, which its own tests cover.
@Suite("Artifact previews")
@MainActor
struct ArtifactPreviewTests {
    /// A place with one file, that counts how often its bytes were sent.
    private final class Place {
        var result: Result<Data, any Error>
        var version = "1"
        private(set) var sent = 0
        private(set) var asked = 0

        init(_ result: Result<Data, any Error>) { self.result = result }

        func loader(_ origin: String = UUID().uuidString) -> ArtifactLoader {
            ArtifactLoader(origin: origin, read: { [self] _, held in
                asked += 1
                let data = try result.get()
                let now = FileVersion(location: "https://pi.test/leaf.png", etag: version)
                if held == now { return .notModified(now) }
                sent += 1
                return .modified(data, version: now)
            }, media: { _ in throw URLError(.unsupportedURL) })
        }
    }

    private static func png(_ side: CGFloat, _ color: UIColor = .green) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private static func file(_ kind: ArtifactFile.Kind = .picture, size: Int = 1_000) -> ArtifactFile {
        ArtifactFile(kind: kind, name: "leaf.png", size: size, path: "icons/leaf.png")
    }

    @Test("A picture is made as small as it is drawn, and sent again only when it changed")
    func smallAndKept() async throws {
        let place = Place(.success(Self.png(400)))
        let loader = place.loader()
        let first = try #require(try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60))
        #expect(first.image.size.width * first.image.scale == 60)

        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        #expect((place.asked, place.sent) == (2, 1))

        place.version = "2"
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        #expect(place.sent == 2)
    }

    @Test("Two places never share a picture of the same path")
    func placesStayApart() async throws {
        let one = Place(.success(Self.png(80))).loader(), other = Place(.success(Self.png(80))).loader()
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: one, pixels: 60)
        #expect(ArtifactPreviews.last(Self.file(), from: one, pixels: 60) != nil)
        #expect(ArtifactPreviews.last(Self.file(), from: other, pixels: 60) == nil)
    }

    @Test("A refused read says why, and the old picture goes", arguments: [
        (409, ArtifactPreviews.Trouble.changed), (404, .gone), (413, .tooLarge), (500, .failed),
    ])
    func refused(status: Int, trouble: ArtifactPreviews.Trouble) async throws {
        let place = Place(.success(Self.png(80)))
        let loader = place.loader()
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        place.result = .failure(APIError.server(status: status, message: "no"))
        await #expect(throws: trouble) { try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60) }
        #expect(ArtifactPreviews.last(Self.file(), from: loader, pixels: 60) == nil)
    }

    @Test("A picture too large for a preview, or a file without one, is never read")
    func unread() async throws {
        let place = Place(.success(Self.png(80)))
        await #expect(throws: ArtifactPreviews.Trouble.tooLarge) {
            try await ArtifactPreviews.preview(of: Self.file(size: ArtifactPreviews.largestPicture + 1), from: place.loader(), pixels: 60)
        }
        #expect(try await ArtifactPreviews.preview(of: Self.file(.document), from: place.loader(), pixels: 60) == nil)
        #expect(place.asked == 0)
    }

    @Test("A failed picture is read again when its owner asks, a changed one isn't")
    func retry() async {
        let place = Place(.failure(APIError.server(status: 500, message: "no")))
        let view = ArtifactPreviewView()
        var troubles: [ArtifactPreviews.Trouble?] = []
        view.onTrouble = { troubles.append($0) }
        let look = ArtifactPreviewView.Look(backing: .gray, text: .black, sign: .blue, font: .systemFont(ofSize: 12))
        view.apply(Self.file(), side: 40, from: place.loader(), look: look)
        #expect(await waitForMainActorCondition { view.trouble == .failed })

        place.result = .failure(APIError.server(status: 409, message: "no"))
        view.retry()
        #expect(await waitForMainActorCondition { view.trouble == .changed })

        place.result = .success(Self.png(80))
        view.retry()
        #expect(place.asked == 2)
        #expect(troubles.last == .changed)
    }
}
