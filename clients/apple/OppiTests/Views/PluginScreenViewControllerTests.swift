import Foundation
import Testing
import UIKit
@testable import Oppi

/// The generic plugin page drawn from `protocol/screens.json`'s real pages, in a window: each
/// row kind as the kit's own control under its scoped identifier, one accessibility element per
/// row, rows reused across updates, and a form's draft that no update disturbs.
@MainActor
@Suite("Plugin screen page")
struct PluginScreenViewControllerTests {
    private static let entry = "test.entry"

    private struct Fixture: Decodable {
        let pages: [String: JSONValue]
        /// A newer server's page: row kinds this app does not know, each with its text floor.
        let newer: JSONValue
    }

    private static func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
    }

    private static func page(_ name: String) throws -> JSONValue {
        try #require(try fixture().pages[name])
    }

    /// The page's update footnote: its section in the list, and its shown cells.
    private func updateNotes(in screen: PluginScreenViewController) -> (sections: Int, items: Int, cells: [UICollectionViewListCell]) {
        let snapshot = screen.dataSource?.snapshot()
        let sections = snapshot?.sectionIdentifiers.filter { $0 == "\u{1}update" } ?? []
        let items = sections.map { snapshot?.numberOfItems(inSection: $0) ?? 0 }.reduce(0, +)
        return (sections.count, items, views(UICollectionViewListCell.self, "screen.\(Self.entry).list.update", in: screen))
    }

    private func show(page: String) throws -> (PluginScreenViewController, UIWindow) {
        let screen = PluginScreenViewController(entry: Self.entry, page: page, title: "", root: makeTestAppRoot())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return (screen, window)
    }

    private func draw(_ screen: PluginScreenViewController, _ message: PluginScreenServerMessage) async {
        screen.receive(message)
        await settle(screen)
    }

    /// Runs the page's passes and lays the window out until the list shows rows.
    private func settle(_ screen: PluginScreenViewController) async {
        let shown = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.setNeedsUpdateProperties()
            screen.updatePropertiesIfNeeded()
            screen.view.window?.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return !screen.collectionView.visibleCells.isEmpty
        }
        let cells = screen.collectionView.visibleCells
        let ids = cells.map { cell in
            ([cell] + Self.descendants(of: cell)).compactMap(\.accessibilityIdentifier).joined(separator: "|")
        }
        #expect(shown, """
            no rows: frame \(screen.collectionView.frame), window \(screen.view.window != nil), \
            items \(screen.dataSource?.snapshot().numberOfItems ?? -1), cells \(cells.count), ids \(ids)
            """)
    }

    private func id(_ page: String, _ section: String, _ row: String) -> String {
        "screen.\(Self.entry).\(page).\(section).\(row)"
    }

    /// The views a shown row carries `identifier` on; a removed row's pooled cell does not count.
    private func views<T: UIView>(_ type: T.Type, _ identifier: String, in screen: PluginScreenViewController) -> [T] {
        screen.collectionView.visibleCells.flatMap { cell in
            ([cell] + Self.descendants(of: cell)).compactMap { $0 as? T }.filter { $0.accessibilityIdentifier == identifier }
        }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test("each row kind is the kit's control under its scoped identifier, one element per row")
    func rowKindsDrawAsTheirControls() async throws {
        let (screen, window) = try show(page: "server/remote")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.page("http")))
        let page = "server/remote"
        #expect(screen.title == "remote")

        // value: the cell is the element and says label and value.
        let status = try #require(views(UICollectionViewListCell.self, id(page, "info", "status"), in: screen).first)
        #expect(status.isAccessibilityElement)
        #expect(status.accessibilityLabel == "Status")
        #expect(status.accessibilityValue == "Needs sign-in")
        // text: one element with its words.
        let url = try #require(views(UICollectionViewListCell.self, id(page, "info", "url"), in: screen).first)
        #expect(url.isAccessibilityElement && url.accessibilityLabel == "https://example.test/mcp")
        // toggle: the switch carries the identifier, label and value.
        let enabled = try #require(views(UISwitch.self, id(page, "config", "enabled"), in: screen).first)
        #expect(enabled.isOn && enabled.accessibilityLabel == "Enabled")
        // choice with four options: a menu row, one button.
        #expect(views(UIButton.self, id(page, "config", "exposure"), in: screen).count == 1)
        // button: the row's one element is its button.
        let signIn = try #require(views(UIButton.self, id(page, "oauth", "login"), in: screen).first)
        #expect(signIn.accessibilityLabel == "Sign In")
        let cell = try #require(screen.collectionView.visibleCells.first { Self.descendants(of: $0).contains(signIn) })
        #expect(cell.accessibilityElements?.count == 1 && cell.isAccessibilityElement == false)
    }

    @Test("a page's note is its first row, a secondary caption above the first section")
    func pageNoteLeadsThePage() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        let value = try Self.page("pageNote")
        let page = try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(value))
        await draw(screen, .value(watch: "w", value: value))

        let note = try #require(page.note)
        let cell = try #require(
            views(UICollectionViewListCell.self, "screen.\(Self.entry).list.note", in: screen).first,
            "the page drew no note"
        )
        #expect(cell.isAccessibilityElement && cell.accessibilityLabel == note)
        let label = try #require(Self.descendants(of: cell).compactMap { $0 as? UILabel }.first)
        #expect(label.text == note && label.numberOfLines == 0)
        #expect(label.font.pointSize == UIFont.preferredFont(forTextStyle: .footnote).pointSize)
        #expect(label.textColor == ThemeRuntimeState.currentPalette().ui.comment)

        // It is the list's first row, and the first section's header follows it on screen.
        let snapshot = try #require(screen.dataSource?.snapshot())
        #expect(snapshot.sectionIdentifiers.first == PluginScreenViewController.noteSection)
        let section = try #require(snapshot.sectionIdentifiers.firstIndex(of: "first"))
        screen.collectionView.layoutIfNeeded()
        let header = try #require(screen.collectionView.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)
        ))
        let noteFrame = cell.convert(cell.bounds, to: screen.collectionView)
        let headerFrame = header.convert(header.bounds, to: screen.collectionView)
        #expect(noteFrame.maxY <= headerFrame.minY + 0.5, "the note is not above the first section: \(noteFrame), \(headerFrame)")
        // Just under the bar, as a document's section is, not a card's gap above it.
        let list = screen.collectionView
        let top = noteFrame.minY - list.contentOffset.y - list.adjustedContentInset.top
        #expect(
            top >= 0 && top <= 8,
            "the note starts \(top)pt under the bar: frame \(noteFrame.minY), offset \(list.contentOffset.y), inset \(list.adjustedContentInset.top)"
        )
    }

    @Test("a page's note holds a holding surface's controls on a line above the caption")
    func pageNoteHoldsTheHostsControls() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        let open = UIButton(type: .system)
        open.accessibilityIdentifier = "drawer.open"
        screen.topTrailingControls = open
        await draw(screen, .value(watch: "w", value: try Self.page("pageNote")))

        let snapshot = try #require(screen.dataSource?.snapshot())
        let noteSection = try #require(snapshot.sectionIdentifiers.firstIndex(of: PluginScreenViewController.noteSection))
        screen.collectionView.layoutIfNeeded()
        let header = try #require(screen.collectionView.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: noteSection)
        ), "the note's section has no header line for the controls")
        #expect(open.isDescendant(of: header), "the controls did not stay on the note's line")
        let note = try #require(views(UICollectionViewListCell.self, "screen.\(Self.entry).list.note", in: screen).first)
        #expect(header.frame.maxY <= note.frame.minY + 0.5, "the controls' line is not above the caption")
    }

    @Test("a page without a note draws no caption")
    func pageWithoutNoteDrawsNoCaption() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.page("runningWork")))
        #expect(views(UICollectionViewListCell.self, "screen.\(Self.entry).list.note", in: screen).isEmpty)
        #expect(screen.dataSource?.snapshot().sectionIdentifiers.first != PluginScreenViewController.noteSection)
    }

    @Test("an item row opens its page from the row's own item, and says its subtitle and status")
    func itemRowsAreButtons() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.page("list")))
        let echo = try #require(views(UIButton.self, id("list", "servers", "server.echo"), in: screen).first)
        #expect(echo.accessibilityLabel == "echo")
        #expect(echo.accessibilityValue == "stdio · 1 tools · Code Mode, Connected")
        #expect(screen.navigationItem.rightBarButtonItems?.first?.accessibilityIdentifier == "screen.\(Self.entry).list.bar.add")
    }

    @Test("an update reuses each row: one switch per toggle cell, showing the page's new value")
    func updatesReuseRows() async throws {
        let (screen, window) = try show(page: "server/remote")
        defer { hideTestWindow(window) }
        let http = try Self.page("http")
        await draw(screen, .value(watch: "w", value: http))
        let before = try #require(views(UISwitch.self, id("server/remote", "config", "enabled"), in: screen).first)
        // The server turns Enabled off: one op on the toggle's value.
        await draw(screen, .ops(watch: "w", ops: [.set([.key("sections"), .index(1), .key("rows"), .index(0), .key("value")], .bool(false))]))
        let after = views(UISwitch.self, id("server/remote", "config", "enabled"), in: screen)
        #expect(after.count == 1)
        #expect(after.first === before)
        #expect(after.first?.isOn == false)
    }

    @Test("a form keeps the person's typing through updates, and its draft picks the sections it shows")
    func formDraftSurvivesUpdates() async throws {
        let (screen, window) = try show(page: "add")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.page("add")))
        #expect(screen.navigationItem.rightBarButtonItems?.first?.title == "Add")
        let name = try #require(views(UITextField.self, id("add", "configuration", "name"), in: screen).first)
        name.becomeFirstResponder()
        name.text = "docs"
        name.sendActions(for: .editingChanged)

        // The server changes the page while the person types: the field is the same one, still
        // focused, with what they typed.
        await draw(screen, .ops(watch: "w", ops: [.set([.key("sections"), .index(0), .key("header")], .string("Server"))]))
        let after = try #require(views(UITextField.self, id("add", "configuration", "name"), in: screen).first)
        #expect(after === name)
        #expect(after.isFirstResponder)
        #expect(after.text == "docs")

        // HTTP shows its fields; choosing stdio swaps them for the command's.
        #expect(!views(UITextField.self, id("add", "http", "url"), in: screen).isEmpty)
        let transport = try #require(views(UISegmentedControl.self, id("add", "configuration", "transport"), in: screen).first)
        transport.selectedSegmentIndex = 1
        transport.sendActions(for: .valueChanged)
        await settle(screen)
        #expect(views(UITextField.self, id("add", "http", "url"), in: screen).isEmpty)
        #expect(!views(UITextField.self, id("add", "stdio", "command"), in: screen).isEmpty)
        #expect(views(UITextField.self, id("add", "configuration", "name"), in: screen).first?.text == "docs")
        window.endEditing(true)
    }

    @Test("a multiline field's row grows with the text typed into it")
    func multilineFieldGrows() async throws {
        let (screen, window) = try show(page: "note")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: .object([
            "title": .string("Note"),
            "submit": .object(["title": .string("Save"), "action": .string("save")]),
            "sections": .array([.object(["id": .string("main"), "rows": .array([.object([
                "kind": .string("field"), "id": .string("note"), "input": .string("multiline"), "label": .string("Note"),
            ])])])]),
        ])))
        let editor = try #require(views(UITextView.self, id("note", "main", "note"), in: screen).first)
        let cell = try #require(screen.collectionView.visibleCells.first { editor.isDescendant(of: $0) })
        let before = cell.bounds.height
        // Typed: the text view tells its row, as UIKit does for each keystroke.
        editor.text = String(repeating: "a line of words long enough to wrap ", count: 6)
        editor.delegate?.textViewDidChange?(editor)
        let grew = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.collectionView.layoutIfNeeded()
            return cell.bounds.height > before + 20
        }
        #expect(grew, "the row stayed \(cell.bounds.height) pt from \(before) pt")
    }

    @Test("a row kind this app does not know, without a fallback, says to update the app, and the page says it once")
    func unknownKindAsksForAnUpdate() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        let page: JSONValue = .object([
            "title": .string("Things"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([
                    .object(["kind": .string("chart"), "id": .string("c")]),
                    .object(["kind": .string("text"), "id": .string("t"), "text": .string("Known"), "fallback": .string("Known")]),
                ]),
            ])]),
        ])
        await draw(screen, .value(watch: "w", value: page))
        let row = try #require(views(UICollectionViewListCell.self, id("list", "main", "c"), in: screen).first)
        #expect(row.accessibilityLabel == "Update Oppi to see this row.")
        let notes = updateNotes(in: screen)
        #expect(notes.sections == 1 && notes.items == 1)
        #expect(notes.cells.map(\.accessibilityLabel) == ["Update Oppi for the full page."])

        // A page of known kinds only has no footnote.
        await draw(screen, .value(watch: "w", value: try Self.page("list")))
        #expect(updateNotes(in: screen).sections == 0)
    }

    @Test("a newer server's rows draw their fallback as inert text, and the page asks for an update once")
    func unknownKindsDrawTheirFallback() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.fixture().newer))

        // Each unknown kind is its text floor, one read-only element; its action cannot be sent.
        let gauge = try #require(views(UICollectionViewListCell.self, id("list", "progress", "cpu"), in: screen).first)
        #expect(gauge.isAccessibilityElement && gauge.accessibilityLabel == "CPU: 42%")
        let labels = Self.descendants(of: gauge).compactMap { $0 as? UILabel }.map(\.text)
        let controls = Self.descendants(of: gauge).compactMap { $0 as? UIControl }
        #expect(labels == ["CPU: 42%"])
        #expect(controls.isEmpty)
        let path = try #require(screen.collectionView.indexPath(for: gauge))
        #expect(screen.collectionView(screen.collectionView, shouldSelectItemAt: path) == false)
        let timeline = try #require(views(UICollectionViewListCell.self, id("list", "steps", "steps"), in: screen).first)
        #expect(timeline.accessibilityLabel == "Build: done · Test: running · Deploy: waiting")
        // A known row draws as itself, not as its fallback.
        let started = try #require(views(UICollectionViewListCell.self, id("list", "progress", "started"), in: screen).first)
        #expect(started.accessibilityLabel == "Started 2 minutes ago")
        // So does an item with a field this app does not know, without it.
        let nightly = try #require(views(UIButton.self, id("list", "progress", "nightly"), in: screen).first)
        #expect(nightly.accessibilityLabel == "Nightly build")
        // An item whose button came in a shape this app cannot read is its text, with no button.
        let deploy = try #require(views(UICollectionViewListCell.self, id("list", "progress", "deploy"), in: screen).first)
        #expect(deploy.isAccessibilityElement && deploy.accessibilityLabel == "Deploy · Paused")
        #expect(Self.descendants(of: deploy).compactMap { $0 as? UIControl }.isEmpty)

        // Two unknown rows in two sections: one footnote, after the page's own sections.
        let notes = updateNotes(in: screen)
        #expect(notes.sections == 1 && notes.items == 1)
        #expect(notes.cells.map(\.accessibilityLabel) == ["Update Oppi for the full page."])
        #expect(screen.dataSource?.snapshot().sectionIdentifiers.last == "\u{1}update")
    }

    @Test("a known kind missing a field it needs draws its fallback, and the page asks for an update")
    func knownKindWithoutItsFieldsDrawsItsFallback() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        let page: JSONValue = .object([
            "title": .string("Things"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object([
                    "kind": .string("toggle"), "id": .string("auto"), "label": .string("Auto"),
                    "value": .string("sometimes"), "action": .string("auto"), "fallback": .string("Auto: sometimes"),
                ])]),
            ])]),
        ])
        await draw(screen, .value(watch: "w", value: page))
        let row = try #require(views(UICollectionViewListCell.self, id("list", "main", "auto"), in: screen).first)
        #expect(row.accessibilityLabel == "Auto: sometimes")
        #expect(views(UISwitch.self, id("list", "main", "auto"), in: screen).isEmpty)
        #expect(updateNotes(in: screen).items == 1)
    }

    @Test("a searchable page filters its items on the device and drops the sections left empty")
    func searchFiltersItems() async throws {
        let (screen, window) = try show(page: "list")
        defer { hideTestWindow(window) }
        await draw(screen, .value(watch: "w", value: try Self.page("skills")))
        let search = try #require(ScreenSearchController.search(on: screen))
        let type = { (text: String) in
            search.searchBar.text = text
            search.searchResultsUpdater?.updateSearchResults(for: search)
        }
        // The page's own rows, not the page's state row (no server in this test).
        let items = {
            guard let snapshot = screen.dataSource?.snapshot() else { return -1 }
            return snapshot.sectionIdentifiers.filter { !$0.hasPrefix("\u{1}") }.map(snapshot.numberOfItems(inSection:)).reduce(0, +)
        }
        #expect(items() == 3)

        // Matches by subtitle (the package) as well as title; the other groups go.
        type("acme")
        await settle(screen)
        #expect(items() == 1)
        #expect(screen.dataSource?.snapshot().sectionIdentifiers.contains("disabled") == true)

        type("no such skill")
        await settle(screen)
        #expect(items() == 0)
        #expect(screen.dataSource?.snapshot().sectionIdentifiers.contains("\u{1}noResults") == true)

        // A new value keeps the query.
        await draw(screen, .value(watch: "w", value: try Self.page("skills")))
        #expect(screen.dataSource?.snapshot().sectionIdentifiers.contains("\u{1}noResults") == true)
        type("")
        await settle(screen)
        #expect(items() == 3)
    }

    @Test("a page its own action closed stays closed once: a later `ended` leaves its sheet and the page under it")
    func aPopThenGoneClosesThePageOnce() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let root = makeTestAppRoot()
        let below = PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root)
        let sheet = UINavigationController(rootViewController: below)
        presenter.present(sheet, animated: false)
        let page = PluginScreenViewController(entry: Self.entry, page: "server/echo", title: "", root: root)
        sheet.pushViewController(page, animated: false)
        #expect(sheet.viewControllers == [below, page])

        // Its save answers `pop`, and an older server then ends its watch `gone` too.
        page.apply(.init(ok: true, nav: PluginScreenNav(kind: "pop")), section: nil)
        page.receive(.ended(watch: "w", reason: "gone"))

        #expect(await waitForMainActorCondition { sheet.viewControllers == [below] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            presenter.presentedViewController === sheet && sheet.viewControllers == [below]
        }, "the second close took the sheet or the page under it")
    }

    @Test("a page opened for another server watches that server and names it, not the window's")
    func pinnedPageFollowsItsServer() async throws {
        let root = try await makeTestTwoServerRoot(firstId: "sha256:window-screens", otherId: "sha256:pinned-screens")
        let window = try #require(root.coordinator.connection(for: "sha256:window-screens"))
        let pinned = try #require(root.coordinator.connection(for: "sha256:pinned-screens"))
        #expect(root.windowServerId == "sha256:window-screens")
        let screen = PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root, connection: pinned)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIWindow(windowScene: scene)
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.rootViewController = UINavigationController(rootViewController: screen)
        host.makeKeyAndVisible()
        defer { hideTestWindow(host) }

        // The watch goes to the pinned server's stream; the window's server is never asked.
        #expect(await waitForMainActorCondition { PluginScreenStream.existing(for: pinned) != nil })
        #expect(PluginScreenStream.existing(for: window) == nil)

        // A section that names the host names the pinned server.
        await draw(screen, .value(watch: "w", value: try Self.page("dictionary")))
        var header: String?
        #expect(await waitForMainActorCondition {
            screen.collectionView.layoutIfNeeded()
            header = (screen.collectionView.supplementaryView(
                forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0)
            ) as? UICollectionViewListCell).flatMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text }
            return header != nil
        })
        #expect(header == "All Workspaces \u{00B7} Other")
    }

    @Test("a page's audio card plays through the connection's one player, as a chat's card does")
    func pageAudioCardSharesTheConnectionsPlayer() async throws {
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:page-audio", apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: "sha256:page-audio"))
        let screen = PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        defer {
            connection.audioPlayer._setPlaybackStateForTesting(playing: nil, loading: nil)
            hideTestWindow(window)
        }
        let page: JSONValue = .object([
            "title": .string("Radio"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object([
                    "kind": .string("markdown"),
                    "id": .string("doc"),
                    "markdown": .string("![Jazz](datasource:radio/now.audio)\n"),
                ])]),
            ])]),
        ])
        await draw(screen, .value(watch: "w", value: page))
        let found = { () -> (NativeAudioTrackCardView, UIButton)? in
            let all = screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }
            guard let card = all.compactMap({ $0 as? NativeAudioTrackCardView }).first,
                  let play = Self.descendants(of: card).compactMap({ $0 as? UIButton })
                      .first(where: { $0.accessibilityIdentifier?.hasSuffix(".audio.play") == true }) else { return nil }
            return (card, play)
        }
        #expect(await waitForMainActorCondition { screen.collectionView.layoutIfNeeded(); return found() != nil })
        let (card, play) = try #require(found())
        let itemID = try #require(card.playbackItemID)
        #expect(play.accessibilityLabel == "Play audio")

        // The track plays from anywhere (a reply, the pill): the page's card is that same item.
        connection.audioPlayer._setPlaybackStateForTesting(playing: itemID, loading: nil)
        #expect(await waitForMainActorCondition {
            card.setNeedsUpdateProperties()
            card.updatePropertiesIfNeeded()
            return play.accessibilityLabel == "Pause audio"
        })
    }

    @Test("a page still loading past its deadline offers Retry instead of an endless spinner", .timeLimit(.minutes(1)))
    func stalledPageOffersRetry() async throws {
        // A paired server whose screens stream never answers: the page only ever loads.
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:stalled-screens", apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let screen = PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root)
        screen.loadingDeadline = .milliseconds(200)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        // The state row draws under the page's state id; it is a button (Retry) only while it
        // offers one, and a recycled cell may keep a hidden one.
        let state = "screen.\(Self.entry).list.state"
        let retry = { () -> UIButton? in
            screen.updatePropertiesIfNeeded()
            screen.view.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return Self.descendants(of: screen.view)
                .compactMap { $0 as? UIButton }
                .first { button in
                    guard button.accessibilityIdentifier == state, button.window != nil,
                          button.accessibilityTraits.contains(.button) else { return false }
                    var view: UIView? = button
                    while let current = view {
                        if current.isHidden { return false }
                        view = current.superview
                    }
                    return true
                }
        }
        #expect(retry() == nil, "loading, before its deadline")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { retry() != nil }, "stalled: the failure with Retry")

        // Retry loads again, and stalls again on a server that still does not answer. A longer
        // deadline this time, so the loading state shows long enough to be seen.
        screen.loadingDeadline = .seconds(1)
        try #require(retry()).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { retry() == nil })
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { retry() != nil })

        // The page's value arrives: its rows replace the failure, and no deadline brings it back.
        screen.receive(.value(watch: "w", value: try Self.page("list")))
        await settle(screen)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { retry() == nil })
    }
}
