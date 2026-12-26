import Foundation
import Testing
@testable import Oppi

/// `protocol/screens.json`: the plugin screen vocabulary and `WS /screens/stream`, from the
/// server's real MCP pages. Server `screens-fixtures.test.ts` holds the committed bytes to
/// `server/src/shared/types/screens.ts`; this side decodes every page and frame from the same bytes,
/// applies one watch's frames in order, and encodes what the app sends.
@Suite("Plugin screen protocol contract")
struct PluginScreenProtocolTests {
    private struct Fixture: Decodable {
        let serverInfo: JSONValue
        let pages: [String: JSONValue]
        let newer: JSONValue
        let client: [JSONValue]
        let server: [JSONValue]
    }

    private static func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private static func info(_ serverInfo: JSONValue) throws -> ServerInfo {
        guard case .object(var fields) = serverInfo else { throw CocoaError(.coderReadCorrupt) }
        // The rest of a real `/server/info`, which the fixture leaves out.
        let base: [String: JSONValue] = [
            "name": .string("host"), "version": .string("1.0.0"), "uptime": .number(1), "os": .string("darwin"),
            "arch": .string("arm64"), "hostname": .string("host"), "nodeVersion": .string("v24"),
            "piVersion": .string("1"), "configVersion": .number(2), "identity": .null,
            "stats": .object([
                "workspaceCount": .number(0), "activeSessionCount": .number(0), "totalSessionCount": .number(0),
                "skillCount": .number(0), "modelCount": .number(0),
            ]),
        ]
        fields.merge(base) { current, _ in current }
        return try decode(ServerInfo.self, .object(fields))
    }

    @Test func serverInfoListsTheEntriesThisAppDraws() throws {
        let info = try Self.info(try Self.fixture().serverInfo)
        #expect(info.capabilities?.screens?.v == PluginScreens.version)
        let entries = try #require(info.appCapabilities?.pluginSidebar)
        #expect(entries.map(\.id) == info.sidebar?.map(\.id))
        // Each says where it is listed; none of them in the server menu, which an older app
        // would show in its sidebar.
        #expect(Set(entries.map(\.placement)) == ["sidebar", "settings"])
        // The server menu's views come apart, and sit between the native items.
        let menu = try #require(info.appCapabilities?.pluginServerMenu)
        #expect(!menu.isEmpty && menu.allSatisfy { $0.placement == "serverMenu" })
        #expect(HostSwitcherDestination.menuItems(serverMenu: menu) == [.modelProviders] + menu.map(HostSwitcherDestination.view) + [.serverSettings])
        // Chat views come apart too; only the one that opts in offers Pin from its drawer.
        let chat = try #require(info.appCapabilities?.pluginChat)
        #expect(chat.map(\.pinnable) == [true, nil])
        // An entry with a workspace scope names its switch, which Workspace Settings finds it by.
        let workspace = try #require(entries.first { $0.scopes.contains("workspace") })
        #expect(workspace.feature.flatMap(ServerFeature.init(rawValue:)) != nil)
        // An entry listed in Settings says so, and names the App Settings page that lists it too.
        #expect(entries.contains { $0.settings?.topic == "voice" })
        // The switches ride along: every feature on in the fixture.
        let capabilities = try #require(info.appCapabilities)
        #expect(ServerFeature.allCases.allSatisfy { info.features?[$0.rawValue] == true })
        #expect(ServerFeature.allCases.allSatisfy(capabilities.offers))

        // Another vocabulary hides them all.
        guard case .object(var fields) = try Self.fixture().serverInfo else { return }
        fields["capabilities"] = .object(["screens": .object(["v": .number(Double(PluginScreens.version + 1))])])
        let newer = try Self.info(.object(fields))
        #expect(newer.sidebar?.isEmpty == false)
        #expect(newer.appCapabilities?.pluginSidebar == nil)
        // ...and the server menu's, whose menu keeps the app's own items alone.
        #expect(newer.appCapabilities?.pluginServerMenu == nil)
        #expect(HostSwitcherDestination.menuItems(serverMenu: newer.appCapabilities?.pluginServerMenu) == [
            .modelProviders, .serverSettings,
        ])
    }

    @Test func aServerFromBeforePlacementsReadsAsToday() throws {
        // A released server: no `at` on its entries and no `serverMenu`.
        guard case .object(var fields) = try Self.fixture().serverInfo,
              case .array(let sidebar) = fields["sidebar"] else { throw CocoaError(.coderReadCorrupt) }
        fields["serverMenu"] = nil
        fields["sidebar"] = .array(sidebar.map { entry in
            guard case .object(var entry) = entry else { return entry }
            entry["at"] = nil
            return .object(entry)
        })
        let older = try Self.info(.object(fields))
        let entries = try #require(older.appCapabilities?.pluginSidebar)
        #expect(entries.allSatisfy { $0.at == nil })
        // An entry with `settings` is a Settings entry, any other a sidebar one, as before `at`.
        #expect(entries.map(\.placement) == entries.map { $0.settings == nil ? "sidebar" : "settings" })
        #expect(older.appCapabilities?.pluginServerMenu == nil)
        #expect(HostSwitcherDestination.menuItems(serverMenu: older.appCapabilities?.pluginServerMenu) == [
            .modelProviders, .serverSettings,
        ])
    }

    @Test func everyPageDecodesWithEveryRowKind() throws {
        let pages = try Self.fixture().pages.mapValues { try Self.decode(PluginScreenPage.self, $0) }
        let kinds = Set(pages.values.flatMap { $0.sections.flatMap { $0.rows.map(\.kind) } })
        #expect(kinds == PluginScreens.rowKinds)
        #expect(pages.values.allSatisfy { $0.sections.allSatisfy { $0.rows.allSatisfy(\.drawsAsItself) } })
        // A document read from a host folder, which says when its files changed.
        let markdown = try #require(pages["markdown"]?.sections.flatMap(\.rows).first { $0.kind == "markdown" })
        #expect(markdown.markdown?.contains("```vega-lite") == true)
        #expect(markdown.folder?.hasPrefix("/") == true)
        #expect(markdown.rev?.isEmpty == false)
        #expect(markdown.loadsLiveData == nil)
        // A live document of the server's own: controls in its front matter, a chart over a
        // source, and its sources read as the page opens.
        let live = try #require(pages["liveDocument"]?.sections.flatMap(\.rows).first { $0.kind == "markdown" })
        #expect(live.loadsLiveData == true)
        #expect(LiveDocumentFrontMatter(live.markdown ?? "")?.controls.map(\.name) == ["range"])
        #expect(LiveDocumentSourcePath.written(inSpec: live.markdown ?? "") == ["datasource:sample/series.csv"])
        let add = try #require(pages["add"])
        #expect(add.submit?.action == "add")
        #expect(add.submit?.requires?.isEmpty == false)
        #expect(add.sections.compactMap(\.when).map(\.is).contains("stdio"))
        // A choice's options carry what each one means, for the footer.
        let choices = add.sections.flatMap(\.rows).filter { $0.kind == "choice" }
        #expect(choices.contains { $0.options?.allSatisfy { $0.footer?.isEmpty == false } == true })
        #expect(pages["loading"]?.state?.kind == "loading")
        #expect(pages["failed"]?.state?.kind == "failed")
        let toggle = try #require(pages["http"]?.sections.flatMap(\.rows).first { $0.kind == "toggle" })
        #expect(toggle.boolValue == true)
        // A searchable list whose items lead with a symbol, and file rows that open host files.
        #expect(pages.values.contains { $0.search?.prompt.isEmpty == false })
        let items = pages.values.flatMap { $0.sections.flatMap(\.rows) }.filter { $0.kind == "item" }
        #expect(items.contains { $0.symbol != nil })
        #expect(items.contains { $0.file?.hasPrefix("/") == true })
    }

    @Test func theCardsPageDecodesItsFields() throws {
        let page = try Self.decode(PluginScreenPage.self, try #require(try Self.fixture().pages["cards"]))
        #expect(page.noteCount == 3 && page.sections.map(\.card) == [true, true, true])
        let failed = try #require(page.sections.first?.head)
        #expect(failed.state == "failed" && failed.at != nil && failed.detailRows.count == 2)
        #expect(failed.from == .init(title: "Schedules", symbol: "calendar.badge.clock", place: "Website", placeIcon: .symbol("globe")))
        #expect(failed.itemActions?.map(\.meaning) == ["careful"] && failed.itemActions?.map(\.undo) == [true])
        let again = try #require(page.sections.first?.rows.first { $0.id == "links.again" })
        #expect(again.meaning == "main" && again.symbol == "arrow.clockwise" && again.undo == true)
        let files = try #require(page.sections.last?.head?.artifacts)
        #expect(files.map(\.session) == ["8a7f2c31", nil] && files.map(\.kind) == ["picture", nil])

        let question = try Self.decode(PluginScreenPage.self, try #require(try Self.fixture().pages["cardQuestion"]))
        #expect(question.foot == ["decline"] && question.submit?.symbol == "arrow.up" && question.submit?.requiresAny == ["pick", "remark", "beds.picks"])
        let several = try #require(question.sections.flatMap(\.rows).first { $0.several == true })
        #expect(several.drawsAsItself && several.pickedValues == ["beds.leeks"] && several.stringValue == nil)
        let pick = try #require(question.sections.flatMap(\.rows).first { $0.kind == "choice" })
        #expect(pick.open == true && pick.options?.map(\.recommended) == [nil, true, nil])
        #expect(pick.options?.last?.file?.file == "icons/house.png")
    }

    @Test func aNewerShapeOfWhatOnlyAdornsLeavesTheRow() throws {
        let row = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("item"), "id": .string("a"), "title": .string("A"),
            "from": .object(["title": .string("B"), "placeIcon": .object(["kind": .string("hologram")])]), "state": .number(1),
        ]))
        #expect(row.drawsAsItself && row.state == nil && row.from == .init(title: "B"))
        // An answer that could be taken back is never sent at once instead.
        let button = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("button"), "id": .string("a"), "title": .string("A"), "action": .string("a"), "undo": .string("5s"),
        ]))
        #expect(!button.drawsAsItself)
    }

    @Test func theRunningWorkPageDecodesEveryNewField() throws {
        let page = try Self.decode(PluginScreenPage.self, try #require(try Self.fixture().pages["runningWork"]))
        let summary = try #require(page.summary)
        #expect(summary.title == "2 jobs running" && summary.status?.text == "Running")
        #expect(summary.since == 1_764_316_800_000 && summary.progress == 0.42)
        let test = try #require(page.sections.first?.rows.first)
        #expect(test.since == 1_764_316_800_000 && test.progress == 0.42)
        // Stop, as the view's action lends it: its values stay on the server.
        let stop = try #require(test.itemAction)
        #expect(stop.id == "stop" && stop.title == "Stop" && stop.role == "destructive")
        #expect(stop.confirm?.title == "Stop npm test?" && stop.confirm?.button == "Stop")
        #expect(test.action == nil)
        // Its swipe offers the same Stop, with its symbol; the finished job's swipe removes it.
        #expect(test.itemActions == [stop] && stop.symbol == "stop")
        // A chosen icon leads a row beside its symbol, which an app without icons draws.
        let dev = try #require(page.sections.first?.rows.first { $0.id == "job.dev" })
        #expect(dev.icon == .emoji("🦊") && dev.symbol == "globe" && dev.drawsAsItself)
        #expect(test.icon == nil)
        // The output tail, behind the disclosure.
        let tail = try #require(test.detailRows.first)
        #expect(tail.kind == "text" && tail.mono == true && tail.drawsAsItself)
        let finished = try #require(page.sections.first { $0.id == "finished" })
        #expect(finished.collapsed == true)
        #expect(finished.rows.first?.link?.hasPrefix("oppi://file?") == true)
        let remove = try #require(finished.rows.first?.itemActions?.first)
        #expect(remove.id == "remove" && remove.symbol == "trash" && remove.role == "destructive" && remove.confirm == nil)
        #expect(finished.rows.first?.drawsAsItself == true)
        let output = try #require(page.sections.first { $0.id == "output" })
        #expect(output.layout == .tiles)
        #expect(output.rows.map(\.id) == ["coverage", "log", "sim"])
        #expect(output.rows.allSatisfy { $0.kind == "item" && $0.link?.hasPrefix("oppi://") == true && $0.drawsAsItself })
    }

    @Test func theCountsPageDecodesCountsAndTallies() throws {
        let page = try Self.decode(PluginScreenPage.self, try #require(try Self.fixture().pages["counts"]))
        let summary = try #require(page.summary)
        #expect(summary.title == "Subagents" && summary.symbol == "person.2")
        #expect(summary.tallies == [
            PluginScreenTally(title: "Needs you", value: 1, tone: "warning"),
            PluginScreenTally(title: "Working", value: 2, tone: "accent"),
            PluginScreenTally(title: "Done", value: 281, tone: "secondary"),
        ])

        let row = try #require(page.sections.first?.rows.first)
        #expect(row.kind == "counts" && row.id == "states" && row.drawsAsItself)
        #expect(row.closed == ["migration-plan", "sync-engine"])
        #expect(row.fallback == "1 needs you, 2 working, 281 done")
        let counts = try #require(row.counts)
        #expect(counts.map(\.id) == ["needs", "working", "failed", "done"])
        #expect(counts.map(\.value) == [1, 2, 0, 281])
        #expect(counts[0].rows?.map(\.id) == ["migration-plan"])
        #expect(counts[0].rows?.first?.subtitle == "Drop the old cache table now, or keep it for one more release?")
        #expect(counts[1].push == "working" && counts[1].rows?.first?.since == 1_766_394_000_000)
        #expect(counts[2].value == 0 && counts[2].rows == nil && counts[2].push == "failed")
        #expect(counts[3].rows == nil && counts[3].push == "done")
        #expect(row.countRows.map(\.id) == ["migration-plan", "sync-engine"])

        // Chat index items carry `tallies`, and chat entries carry `inLists`.
        let indexItem = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("item"), "id": .string("oppi.subagents"), "title": .string("Subagents"),
            "tallies": .array([.object(["title": .string("Working"), "value": .number(2), "tone": .string("accent")])]),
        ]))
        #expect(indexItem.drawsAsItself)
        #expect(indexItem.tallies == [PluginScreenTally(title: "Working", value: 2, tone: "accent")])

        let entry = try Self.decode(PluginScreenSidebarEntry.self, .object([
            "id": .string("oppi.subagents"), "title": .string("Subagents"), "icon": .string("person.2"),
            "order": .number(0), "scopes": .array([.string("session")]), "at": .string("chat"), "inLists": .bool(true),
        ]))
        #expect(entry.inLists == true)

        // Empty counts or malformed closed/tallies fail closed to fallback.
        let empty = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("counts"), "id": .string("c"), "counts": .array([]), "fallback": .string("None"),
        ]))
        #expect(!empty.drawsAsItself && empty.fallback == "None")
        let badClosed = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("counts"), "id": .string("c"),
            "counts": .array([.object(["id": .string("a"), "title": .string("A"), "value": .number(1)])]),
            "closed": .string("a"), "fallback": .string("1 a"),
        ]))
        #expect(!badClosed.drawsAsItself && badClosed.unreadable == ["closed"])
        let badTallies = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("item"), "id": .string("a"), "title": .string("Subagents"),
            "tallies": .string("2 working"), "fallback": .string("Subagents"),
        ]))
        #expect(!badTallies.drawsAsItself && badTallies.unreadable == ["tallies"])
    }

    @Test func aPagesNoteDecodesOrReadsAsAbsent() throws {
        let pages = try Self.fixture().pages
        let with = try Self.decode(PluginScreenPage.self, try #require(pages["pageNote"]))
        #expect(with.note?.hasPrefix("This test-only note") == true)
        // A page that wrote none, as an older server sends: no caption.
        let without = try Self.decode(PluginScreenPage.self, try #require(pages["runningWork"]))
        #expect(without.note == nil)
        // A shape this app cannot read reads as absent, never fails the page.
        let unreadable = try Self.decode(PluginScreenPage.self, .object([
            "title": .string("Note"), "note": .number(1), "sections": .array([]),
        ]))
        #expect(unreadable.note == nil)
    }

    @Test func theGroupsPagesDecodeTheirCollections() throws {
        let pages = try Self.fixture().pages
        let all = try Self.decode(PluginScreenPage.self, try #require(pages["groups"]))
        // A switcher of pages, this one's option selected; Edit with its action.
        let switcher = try #require(all.switcher)
        #expect(switcher.selected == "all")
        #expect(switcher.options.map(\.page) == ["list", "segment/s-work", "segment/s-reading"])
        #expect(all.edit?.action == "reorder")
        // Sections of tiles and of rows, each that Edit moves, one folded by the server.
        #expect(all.sections.map(\.layout) == [.tiles, .tiles, .rows, .tiles])
        #expect(all.sections.allSatisfy { $0.reorderable == true })
        #expect(all.sections.first { $0.id == "g-code" }?.collapsed == true)
        // The ungrouped section has no heading, so no menu.
        #expect(all.sections.first?.header == nil && all.sections.first?.menu == nil)
        // A header menu: a page it presents, a submenu with one entry checked per values, and a
        // run set apart, with the action's title and role lent by the server.
        let docs = try #require(all.sections.first { $0.id == "g-docs" })
        let menu = try #require(docs.menu)
        #expect(menu.first == .page(title: "Rename…", symbol: nil, push: nil, present: "rename/g-docs"))
        guard case .group("Layout", _, false, let layouts) = menu[1] else { throw CocoaError(.coderReadCorrupt) }
        let layoutChoices = layouts.compactMap { entry -> (String, [PluginScreenValue], Bool)? in
            if case let .action(action, values, checked) = entry { return (action.title, values, checked) }
            return nil
        }
        #expect(layoutChoices.map(\.0) == ["Tiles", "Rows"])
        #expect(layoutChoices.map(\.2) == [true, false])
        #expect(layoutChoices.map(\.1) == [
            [PluginScreenValue(field: "layout", value: .string("tiles"))],
            [PluginScreenValue(field: "layout", value: .string("rows"))],
        ])
        guard case .group(nil, _, true, let run) = menu[2] else { throw CocoaError(.coderReadCorrupt) }
        let delete = PluginScreenMenuEntry.actions(in: run).last
        #expect(delete?.id == "deleteGroup" && delete?.title == "Delete Group" && delete?.role == "destructive")
        #expect(delete?.confirm?.button == "Delete Group")
        // An item's menu moves it to each group, its own checked; its swipe still removes it.
        let swift = try #require(all.sections.flatMap(\.rows).first { $0.id == "p-swift" })
        #expect(swift.drawsAsItself && swift.itemActions?.map(\.id) == ["remove"])
        let moves = PluginScreenMenuEntry.actions(in: swift.menu ?? []).filter { $0.id == "move" }
        #expect(moves.map(\.title) == ["Docs", "Reading", "Code", "No Group"])
        guard case .group("Move to", _, false, let targets)? = swift.menu?.first,
              case let .action(_, values, checked) = targets[1] else { throw CocoaError(.coderReadCorrupt) }
        #expect(values == [PluginScreenValue(field: "group", value: .string("g-reading"))] && checked)

        // In a chat, the Work segment: the chat's own session first, as a tile.
        let work = try Self.decode(PluginScreenPage.self, try #require(pages["groupsWork"]))
        #expect(work.switcher?.selected == "s-work")
        #expect(work.sections.map(\.id) == ["this-chat", "g-docs", "g-code"])
        #expect(work.sections.first?.rows.first?.link?.hasPrefix("oppi://session/") == true)
        #expect(work.sections.first?.reorderable == nil)
        // Rename… presents a form.
        let rename = try Self.decode(PluginScreenPage.self, try #require(pages["groupsRename"]))
        #expect(rename.submit?.action == "rename" && rename.switcher == nil)
    }

    @Test func aMenuEntryThisAppCannotReadIsLeftOutAndTheRowStillDraws() throws {
        let row = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("item"), "id": .string("a"), "title": .string("Place"),
            "menu": .array([
                .object(["id": .string("remove"), "title": .string("Remove"), "confirm": .string("Sure?")]),
                .object(["kind": .string("slider"), "title": .string("Size")]),
                .object(["id": .string("open"), "title": .string("Open")]),
            ]),
        ]))
        #expect(row.drawsAsItself)
        // A confirmation in a shape this app cannot read: the entry is left out, never sent bare.
        #expect(PluginScreenMenuEntry.actions(in: row.menu ?? []).map(\.id) == ["open"])
    }

    @Test func aSectionsAndAPagesNewFieldsInAShapeThisAppCannotReadReadAsAbsent() throws {
        let page = try Self.decode(PluginScreenPage.self, .object([
            "title": .string("Groups"),
            "switcher": .string("all"),
            "edit": .bool(true),
            "sections": .array([.object([
                "id": .string("a"), "rows": .array([]), "layout": .string("carousel"), "reorderable": .string("yes"),
            ])]),
        ]))
        #expect(page.switcher == nil && page.edit == nil)
        #expect(page.sections.first?.layout == nil && page.sections.first?.reorderable == nil)
    }

    @Test func aNewerServersKindsDecodeWithTheirFallback() throws {
        let page = try Self.decode(PluginScreenPage.self, try Self.fixture().newer)
        let rows = page.sections.flatMap(\.rows)
        let unknown = rows.filter { !$0.drawsAsItself }
        #expect(unknown.map(\.kind) == ["gauge", "item", "timeline"])
        #expect(unknown.map(\.fallback) == ["CPU: 42%", "Deploy · Paused", "Build: done · Test: running · Deploy: waiting"])
        // An unknown kind reads nothing past its fallback: neither its action nor its string
        // `status`, which would not decode as this app's status.
        #expect(unknown.map(\.action) == [nil, nil, nil])
        #expect(unknown.map(\.status) == [nil, nil, nil])
        // A known kind with a field this app does not know draws as itself, without it.
        let nightly = try #require(rows.first { $0.id == "nightly" })
        #expect(nightly.drawsAsItself && nightly.title == "Nightly build")
        // One whose button comes in a shape this app cannot read stands in as its text, so the
        // button is never lost unseen.
        let deploy = try #require(rows.first { $0.id == "deploy" })
        #expect(deploy.unreadable == ["action"] && deploy.itemAction == nil)
        // The author's own fallback on a row this app draws.
        #expect(rows.first { $0.id == "started" }?.fallback == "Started at 09:41")
        #expect(page.fallback == nil)
    }

    @Test func anItemsIconThisAppCannotReadLeavesItsSymbol() throws {
        let item = { (icon: JSONValue) in
            try Self.decode(PluginScreenRow.self, .object([
                "kind": .string("item"), "id": .string("a"), "title": .string("Scout"),
                "symbol": .string("person"), "icon": icon,
            ]))
        }
        // A newer kind of icon, a malformed one, and `default`: the row draws its symbol, as itself.
        for icon: JSONValue in [
            .object(["kind": .string("hologram"), "id": .string("x")]),
            .string("🦊"),
            .object(["kind": .string("default")]),
        ] {
            let row = try item(icon)
            #expect(row.icon == nil && row.symbol == "person" && row.drawsAsItself && row.unreadable.isEmpty)
        }
        #expect(try item(.object(["kind": .string("symbol"), "name": .string("hammer")])).icon == .symbol("hammer"))
    }

    @Test func aKnownKindMissingAFieldItNeedsStandsInAsItsFallback() throws {
        let row = try Self.decode(PluginScreenRow.self, .object([
            "kind": .string("choice"), "id": .string("c"), "label": .string("Speed"), "value": .string("a"),
            "options": .array([.string("a"), .string("b")]), "fallback": .string("Speed: a"),
        ]))
        #expect(row.options == nil)
        #expect(row.label == "Speed")
        #expect(!row.drawsAsItself)
        #expect(row.fallback == "Speed: a")
    }

    @Test(arguments: [
        // A field the kind reads, in a shape this app cannot read: the row is its fallback.
        ("button", "confirm", JSONValue.string("Sure?"), false),
        ("button", "disabled", .string("yes"), false),
        ("toggle", "action", .object(["id": .string("auto")]), false),
        ("item", "since", .string("a minute ago"), false),
        ("item", "detail", .object([:]), false),
        // A field another kind reads, or a cleared one, changes nothing.
        ("button", "options", .string("x"), true),
        ("button", "confirm", .null, true),
    ])
    func aKnownKindFailsClosedOnAFieldItCannotRead(kind: String, field: String, value: JSONValue, draws: Bool) throws {
        var fields: [String: JSONValue] = [
            "kind": .string(kind), "id": .string("r"), "title": .string("Go"), "label": .string("Auto"),
            "value": .bool(true), "action": .string("go"), "fallback": .string("Go (later)"),
        ]
        if kind == "item" { fields["action"] = nil }
        fields[field] = value
        let row = try Self.decode(PluginScreenRow.self, .object(fields))
        #expect(row.drawsAsItself == draws)
        #expect(row.fallback == "Go (later)")
    }

    @Test func oneWatchsFramesRebuildItsPages() throws {
        let fixture = try Self.fixture()
        let messages = try fixture.server.map { try Self.decode(PluginScreenServerMessage.self, $0) }
        var replica = PluginScreenReplica()
        var shown: [PluginScreenPage] = []
        for message in messages {
            if let page = try replica.apply(message) { shown.append(page) }
        }
        let expected = try ["loading", "list", "listDuringSignIn"].map {
            try Self.decode(PluginScreenPage.self, try #require(fixture.pages[$0]))
        }
        #expect(shown == expected)

        var results: [String: PluginScreenNav?] = [:]
        var ended: [String: String] = [:]
        var refused: [String] = []
        var asked: [String: AISharingRequired] = [:]
        for message in messages {
            switch message {
            case let .result(call, _, _, nav, sharingRequired):
                results[call] = nav
                asked[call] = sharingRequired
            case let .ended(watch, reason): ended[watch] = reason
            case let .failed(_, text): refused.append(text)
            default: break
            }
        }
        #expect(results["c3"] == PluginScreenNav(kind: "pop"))
        #expect(results["c4"] == PluginScreenNav(kind: "present", page: "signin"))
        #expect(ended == ["w2": "gone", "w3": "off", "w4": "unsupported"])
        #expect(refused.count == 1)
        #expect(asked == ["c8": AISharingRequired(
            provider: "lab", feature: nil, target: nil, host: "b.example.com", destination: .init(kind: "cloud", name: "Lab")
        )])
    }

    @Test func whatTheAppSendsMatchesTheServersFrames() throws {
        let sharing = AISharing(providers: [.init(id: "lab", hosts: ["a.example.com"])], dictation: nil, liveVoice: nil)
        let sent: [PluginScreenClientMessage] = [
            .watch(watch: "w1", entry: "oppi.mcp", scope: "server", page: "list"),
            .act(watch: "w2", call: "c1", action: "enabled", row: "enabled", values: [
                PluginScreenValue(field: "enabled", value: .bool(false)),
            ], sharing: sharing),
            .act(watch: "w3", call: "c2", action: "add", row: nil, values: [
                PluginScreenValue(field: "name", value: .string("docs")),
                PluginScreenValue(field: "transport", value: .string("http")),
                PluginScreenValue(field: "url", value: .string("https://example.test/mcp")),
            ], sharing: sharing),
            // An item's Stop: its row and action, no values; the server reads them from its page.
            .act(watch: "w4", call: "c3", action: "stop", row: "job.test", values: nil, sharing: sharing),
            // A menu entry: its row or section, and the values that choose it; Edit's order.
            .act(watch: "w6", call: "c5", action: "move", row: "p-swift", values: [
                PluginScreenValue(field: "group", value: .string("g-docs")),
            ], sharing: sharing),
            .act(watch: "w6", call: "c6", action: "layout", row: nil, section: "g-reading", values: [
                PluginScreenValue(field: "layout", value: .string("tiles")),
            ], sharing: sharing),
            .act(watch: "w6", call: "c7", action: "reorder", row: nil, values: nil, order: [
                PluginScreenOrder(section: "g-docs", items: ["p-collection", "p-hig"]),
                PluginScreenOrder(section: "g-reading", items: ["p-oppi"]),
            ], sharing: sharing),
            .act(watch: "w7", call: "c8", action: "submit", row: nil, values: [
                PluginScreenValue(field: "answer", value: .string("The left bed")),
            ], sharing: sharing),
            .unwatch(watch: "w1"),
            .watch(watch: "w7", entry: "oppi.usage", scope: "server", page: "list", draws: PluginScreens.draws),
        ]
        let encoded = try sent.map { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) }
        #expect(encoded == (try Self.fixture().client))
    }
}
