import Foundation
import Testing
import UIKit
@testable import Oppi

/// The standard file-cache regression: a cache keyed on `FileVersion` shows
/// what it holds, asks the server again holding that version, keeps its copy
/// on a `304`, and shows the new bytes once the file changed. Each test reads
/// through `TestServedFile`, which answers like the server's current-file read.
@Suite("File-version caches")
@MainActor
struct FileVersionCacheTests {
    /// A picture whose width over height names which version of the file it is.
    private func png(width: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: 20)
        return try #require(UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.pngData())
    }

    /// The aspect ratio the view shows, rounded, or nil while nothing is drawn.
    private func shownRatio(_ view: NativeMarkdownImageView) -> Int? {
        guard let size = timelineAllImageViews(in: view).compactMap(\.image).first?.size, size.height > 0 else {
            return nil
        }
        return Int((size.width / size.height).rounded())
    }

    private func workspaceImageURL(_ workspaceID: String) throws -> URL {
        try #require(WorkspaceFileURL.make(
            baseURL: URL(string: "https://oppi.example")!,
            workspaceID: workspaceID,
            filePath: "images/chart-\(UUID().uuidString).png"
        ))
    }

    private func makeView() -> NativeMarkdownImageView {
        let view = NativeMarkdownImageView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        view.layoutIfNeeded()
        return view
    }

    @Test func aMarkdownPictureShowsItsEditedBytesWhenShownAgainAndKeepsItsCopyOn304() async throws {
        let file = TestServedFile(try png(width: 40))
        let url = try workspaceImageURL("workspace-\(UUID().uuidString)")
        let fetch: MarkdownResourceAccess.FetchWorkspaceFile = { _, path, held in try file.read(at: path, holding: held) }

        let first = makeView()
        first.apply(url: url, alt: "Chart", fetchWorkspaceFile: fetch, fetchSessionFile: nil)
        #expect(await waitForTimelineCondition(timeoutMs: 5_000) { @MainActor in shownRatio(first) == 2 })
        #expect(file.bodyReads == 1)

        // Opened again, unchanged: drawn from the cache at once, then a 304.
        let again = makeView()
        again.apply(url: url, alt: "Chart", fetchWorkspaceFile: fetch, fetchSessionFile: nil)
        #expect(shownRatio(again) == 2, "the cached copy shows without waiting")
        #expect(await waitForTimelineCondition(timeoutMs: 5_000) { file.notModifiedReads == 1 })
        #expect(file.bodyReads == 1, "nothing read again")

        // Edited on the server: the next view shows the new picture.
        file.data = try png(width: 60)
        let edited = makeView()
        edited.apply(url: url, alt: "Chart", fetchWorkspaceFile: fetch, fetchSessionFile: nil)
        #expect(await waitForTimelineCondition(timeoutMs: 5_000) { @MainActor in shownRatio(edited) == 3 })
        #expect(file.bodyReads == 2)
    }

    @Test func aRunwayPreparedPictureIsRevalidatedWhenShown() async throws {
        let workspaceID = "workspace-a"
        let file = TestServedFile(try png(width: 40))
        let url = try workspaceImageURL(workspaceID)
        let loaders = ChatTimelinePreparationRunway.ImageLoaders(
            fetchWorkspaceFile: { _, path, held in try file.read(at: path, holding: held) }
        )
        let scope = ChatTimelinePreparationRunway.Scope(
            sessionID: "session-a", serverID: "server-a", workspaceID: workspaceID, worktreeID: nil
        )
        let target = ChatTimelinePreparationRunway.ImageTarget(pointWidth: 320, displayScale: 3, screenHeight: 844)
        let broker = TimelineImagePreparationBroker()
        let itemID = "assistant-\(UUID().uuidString)"
        #expect(broker.request(
            url: url, scope: scope, itemID: itemID, target: target, loaders: loaders,
            demand: .prefetch(itemID: itemID), onReady: {}, serverBaseURL: URL(string: "https://oppi.example")
        ) == .inFlight)
        #expect(await waitForTimelineCondition(timeoutMs: 5_000) { @MainActor in
            broker.preparedImage(url: url, scope: scope, target: target) != nil
        })

        // The file changes after the runway prepared it; the row then shows.
        file.data = try png(width: 60)
        let context = TimelineImagePreparationContext(
            broker: broker, scope: scope, itemID: itemID, target: target, loaders: loaders,
            serverBaseURL: URL(string: "https://oppi.example"), resourcePressure: .nominal,
            onReady: {}, onCancelled: {}
        )
        let view = makeView()
        func applyRow() {
            view.apply(
                url: url,
                alt: "Chart",
                fetchWorkspaceFile: loaders.fetchWorkspaceFile,
                fetchSessionFile: nil,
                preparationContext: context
            )
        }
        applyRow()
        #expect(shownRatio(view) == 2, "the prepared copy shows first")
        #expect(await waitForTimelineCondition(timeoutMs: 5_000) { @MainActor in shownRatio(view) == 3 })
        #expect(file.bodyReads == 2)
        #expect(
            broker.preparedImage(url: url, scope: scope, target: target)?.version == FileVersionIndex.shared.version(for: url.absoluteString),
            "the runway holds the new version"
        )

        // The row is configured again (a reconfigure, a scroll back): the new
        // picture shows at once, with no placeholder and no second download.
        applyRow()
        #expect(view.debugHasRasterPreviewForTesting && shownRatio(view) == 3, "no loading placeholder")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(file.bodyReads == 2)
        #expect(view.debugHasRasterPreviewForTesting && shownRatio(view) == 3)
    }
}
