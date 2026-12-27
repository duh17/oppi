import Testing
import UIKit
@testable import Oppi

/// A commit file page that cannot show a diff: its placeholder fills the page
/// under the file header and sits centred there, not in a strip at the bottom.
@MainActor
struct ReviewFilePagePlaceholderLayoutTests {
    @Test func diffUnavailableFillsThePageUnderTheHeader() async throws {
        // No API client: the page answers "Diff Unavailable".
        let detail = CommitFileDiffViewController(
            configuration: .init(
                workspaceId: "w1",
                sha: "abc1234",
                file: GitCommitFileInfo(path: "data/events.jsonl", status: "A", addedLines: nil, removedLines: nil)
            ),
            connection: ServerConnection()
        )
        let host = RouterNavigationController(rootViewController: detail)
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = makeTestWindow(frame: host.view.frame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let shown = await waitForMainActorCondition {
            host.view.layoutIfNeeded()
            return placeholder(in: detail.view) != nil
        }
        #expect(shown)
        let unavailable = try #require(placeholder(in: detail.view))
        let header = try #require(descendants(of: detail.view).first { $0 is ReviewFileSummaryBarView })
        let headerFrame = header.convert(header.bounds, to: detail.view)
        let placeholderFrame = unavailable.convert(unavailable.bounds, to: detail.view)
        let safe = detail.view.safeAreaLayoutGuide.layoutFrame

        // The header keeps its own height; the placeholder takes the rest.
        #expect(headerFrame.height < 100, "header \(headerFrame)")
        #expect(placeholderFrame.maxY == safe.maxY, "placeholder \(placeholderFrame), safe \(safe)")
        #expect(placeholderFrame.minY - headerFrame.maxY < 2, "header \(headerFrame), placeholder \(placeholderFrame)")
    }

    private func placeholder(in view: UIView) -> UIContentUnavailableView? {
        descendants(of: view).lazy.compactMap { $0 as? UIContentUnavailableView }.first {
            ($0.configuration as? UIContentUnavailableConfiguration)?.text == "Diff Unavailable"
        }
    }

    private func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }
}
