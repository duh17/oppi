import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The chat Files panel: Back and Forward sit trailing in the bar and
/// retrace the folder trail.
@Suite("Chat file panel folder Back and Forward", .serialized)
@MainActor
struct ChatFilePanelFolderNavigationTests {
    @Test(.timeLimit(.minutes(1)))
    func backAndForwardRetraceTheFolderTrailUntilANewFolderOpens() async throws {
        let listings = ListingCounter()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path(percentEncoded: false),
                  path.hasPrefix("/workspaces/ws-1/contents/") else { return nil }
            let answer = try Self.listing(for: request)
            listings.record(folder: String(path.dropFirst("/workspaces/ws-1/contents/".count)))
            return answer
        })
        defer { routes.end() }

        let api = makeTestURLProtocolClient(host: "folders.test", scheme: "http")
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let inputs = ChatFilePanelInputs(
            sessionId: "session-1",
            workspaceId: "ws-1",
            serverId: "server-1",
            worktreeId: nil,
            reviewCommentSelectionScope: nil,
            connection: connection,
            fileIndexStore: FileIndexStore(),
            navigation: SceneNavigation()
        )
        let panel = ChatFilePanelViewController(
            root: makeTestAppRoot(),
            inputs: { inputs },
            onClose: {}
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UINavigationController(rootViewController: panel)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        // Close alone leads; Back, Forward, then View Options trail; Back and
        // Forward are off at the root.
        _ = await waitForMainActorCondition(timeout: .seconds(2)) {
            window.layoutIfNeeded()
            return panel.navigationItem.rightBarButtonItems != nil
        }
        #expect(panel.navigationItem.leftBarButtonItems?.map(\.accessibilityIdentifier) == ["fileBrowser.close"])
        #expect(panel.navigationItem.rightBarButtonItems?.map(\.accessibilityIdentifier)
            == ["fileBrowser.viewOptions", Self.forwardID, Self.backID])
        #expect(try enabled(in: panel) == [false, false])

        try await openFolder("src", after: listings, answersFolder: "", count: 1, in: panel)
        try await openFolder("lib", after: listings, answersFolder: "src/", count: 1, in: panel)
        #expect(try enabled(in: panel) == [true, false])

        // Back climbs one folder at a time; Forward comes back down the same trail.
        try await tap(Self.backID, in: panel, expecting: "src")
        try await tap(Self.backID, in: panel, expecting: "Files")
        #expect(try enabled(in: panel) == [false, true])
        try await tap(Self.forwardID, in: panel, expecting: "src")
        try await tap(Self.forwardID, in: panel, expecting: "lib")
        #expect(try enabled(in: panel) == [true, false])

        // A folder off the trail starts a new one: nothing ahead of it.
        try await tap(Self.backID, in: panel, expecting: "src")
        let rootLoadsBeforeReturn = listings.count(for: "")
        try await tap(Self.backID, in: panel, expecting: "Files")
        try await openFolder("docs", after: listings, answersFolder: "", count: rootLoadsBeforeReturn + 1, in: panel)
        #expect(try enabled(in: panel) == [true, false])
    }

    /// In a chat's tab the panel has one row, the path, and its history is behind the chat's Back.
    @Test(.timeLimit(.minutes(1)))
    func inAChatsTabTheRowShowsThePathAndBackWalksTheHistory() async throws {
        let listings = ListingCounter()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path(percentEncoded: false),
                  path.hasPrefix("/workspaces/ws-1/contents/") else { return nil }
            let answer = try Self.listing(for: request)
            listings.record(folder: String(path.dropFirst("/workspaces/ws-1/contents/".count)))
            return answer
        })
        defer { routes.end() }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "folders-tab.test", scheme: "http"))
        let inputs = ChatFilePanelInputs(
            sessionId: "session-1", workspaceId: "ws-1", serverId: "server-1", worktreeId: nil,
            reviewCommentSelectionScope: nil, connection: connection,
            fileIndexStore: FileIndexStore(), navigation: SceneNavigation()
        )
        let panel = ChatFilePanelViewController(root: makeTestAppRoot(), inputs: { inputs }, onClose: {})
        let tab = RouterNavigationController(rootViewController: panel)
        tab.isChatTab = true
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = tab
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        func goBack() throws {
            guard case .place(let action)? = tab.page.step else { return try #require(Bool(false), "nothing to go back to") }
            action.performWithSender(nil, target: nil)
        }

        try await openFolder("src", after: listings, answersFolder: "", count: 1, in: panel)
        try await openFolder("lib", after: listings, answersFolder: "src/", count: 1, in: panel)
        let row = try #require(panel.pathRow)
        #expect(tab.isNavigationBarHidden && panel.navigationItem.searchController == nil)
        #expect(tab.page.deeperName == "lib")
        #expect(tab.page.stepLabel == "Back to src")
        #expect(tab.page.rows.isEmpty, "no way ahead yet, and View Options is in the row")

        row.onOpen(0)
        try await waitForTitle("Files", in: panel)
        #expect(tab.page.stepLabel == "Back to lib", "the tap on the path was made in lib")
        try goBack()
        try await waitForTitle("lib", in: panel)
        #expect(tab.page.rows.count == 1, "Forward waits in the page's rows")
        try goBack()
        try await waitForTitle("src", in: panel)
        try goBack()
        try await waitForTitle("Files", in: panel)
        #expect(tab.page.step == nil, "the first place: Back closes the tab")

        row.beginSearch()
        #expect(row.isSearching)
        #expect(tab.page.stepLabel == "End Search")
        guard case .rowSearch(let searching)? = tab.page.step else { return try #require(Bool(false), "Back ends the search") }
        searching.endRowSearch()
        #expect(!row.isSearching)
    }

    private static let backID = "fileBrowser.inlineBack"
    private static let forwardID = "fileBrowser.inlineForward"

    /// The bar's item with `id`, read fresh each time.
    private func barItem(_ id: String, in panel: UIViewController) throws -> UIBarButtonItem {
        try #require(panel.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == id })
    }

    /// Whether Back, then Forward, is enabled.
    private func enabled(in panel: UIViewController) throws -> [Bool] {
        [try barItem(Self.backID, in: panel).isEnabled, try barItem(Self.forwardID, in: panel).isEnabled]
    }

    private func tap(_ id: String, in panel: UIViewController, expecting title: String) async throws {
        let item = try barItem(id, in: panel)
        try #require(item.isEnabled)
        try #require(item.primaryAction).performWithSender(nil, target: nil)
        try await waitForTitle(title, in: panel)
    }

    /// Selects the folder row named `name` once its listing has been answered
    /// and shown. Waiting for the handler's answer first keeps URLSession's
    /// off-main-actor queue delay from spending the UI condition's turn budget.
    private func openFolder(
        _ name: String,
        after listings: ListingCounter,
        answersFolder folder: String,
        count expectedCount: Int,
        in panel: UIViewController
    ) async throws {
        while listings.count(for: folder) < expectedCount {
            panel.view.layoutIfNeeded()
            await Task.yield()
            try await Task.sleep(for: .milliseconds(20))
        }
        var indexPath: IndexPath?
        var list: UICollectionView?
        _ = await waitForMainActorCondition(timeout: .seconds(2)) {
            panel.view.layoutIfNeeded()
            list = Self.browserList(in: panel.view)
            indexPath = list.flatMap { Self.indexPath(ofRowNamed: name, in: $0) }
            return indexPath != nil
        }
        let found = try #require(indexPath, "Folder row \(name) never showed")
        let collectionView = try #require(list)
        collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: found)
        try await waitForTitle(name, in: panel)
    }

    private func waitForTitle(_ title: String, in panel: UIViewController) async throws {
        let shown = await waitForMainActorCondition(timeout: .seconds(2)) {
            panel.view.layoutIfNeeded()
            return panel.navigationItem.title == title
        }
        try #require(shown, "Expected title \(title), saw \(panel.navigationItem.title ?? "nil")")
    }

    private static func browserList(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.delegate is FileBrowserViewController { return list }
        for subview in view.subviews {
            if let list = browserList(in: subview) { return list }
        }
        return nil
    }

    private static func indexPath(ofRowNamed name: String, in list: UICollectionView) -> IndexPath? {
        for section in 0..<list.numberOfSections {
            for item in 0..<list.numberOfItems(inSection: section) {
                let indexPath = IndexPath(item: item, section: section)
                let cell = list.cellForItem(at: indexPath) as? UICollectionViewListCell
                if (cell?.contentConfiguration as? UIListContentConfiguration)?.text == name {
                    return indexPath
                }
            }
        }
        return nil
    }

    /// Root holds `src/` and `docs/`; `src/` holds `lib/`; deeper folders are
    /// empty. Runs on URLSession's loading thread, off the main actor.
    nonisolated private static func listing(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let prefix = "/workspaces/ws-1/contents/"
        let path = url.path(percentEncoded: false)
        let folder = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : ""
        let children: [String] = switch folder {
        case "": ["src", "docs"]
        case "src/": ["lib"]
        default: []
        }
        let entries = children.map {
            #"{"name":"\#($0)","type":"directory","size":0,"modifiedAt":0,"path":"\#(folder)\#($0)/"}"#
        }
        let body = #"{"path":"\#(folder)","entries":[\#(entries.joined(separator: ","))],"truncated":false}"#
        return try mockJSONResponse(json: body, for: request)
    }
}

/// Counts folder listings answered by `TestURLProtocol` off the main actor.
private final class ListingCounter: Sendable {
    private let counts = OSAllocatedUnfairLock(uncheckedState: [String: Int]())

    func record(folder: String) {
        counts.withLockUnchecked { $0[folder, default: 0] += 1 }
    }

    func count(for folder: String) -> Int {
        counts.withLockUnchecked { $0[folder, default: 0] }
    }
}
