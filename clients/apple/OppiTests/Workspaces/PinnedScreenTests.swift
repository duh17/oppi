import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Pinned in the real workspace shell (the iPad mini's split layout and the iPhone's drawer): the
/// sidebar's Pinned row, which opens the view its server lists for the Pinned place, and the
/// session rows' Pin and Unpin and the session lists' Pinned section, over a server that keeps pins.
@Suite("Pinned screen", .serialized)
@MainActor
struct PinnedScreenTests {
    private nonisolated static func place(_ id: String, _ path: String, _ kind: String, _ status: String, label: String? = nil) -> String {
        let label = label.map { #","label":"\#($0)""# } ?? ""
        let target = kind == "directory"
            ? #"{"kind":"files","origin":"host","path":"\#(path)"}"#
            : #"{"kind":"file","origin":"host","path":"\#(path)","line":null}"#
        return route(id, target, status, extra: label)
    }

    private nonisolated static func session(_ id: String, _ sessionId: String, _ status: String) -> String {
        route(id, #"{"kind":"session","id":"\#(sessionId)"}"#, status)
    }

    private nonisolated static func route(_ id: String, _ target: String, _ status: String, extra: String = "") -> String {
        #"{"id":"\#(id)","target":\#(target),"createdAt":1,"status":"\#(status)"\#(extra)}"#
    }

    /// Saved in a mixed order.
    private nonisolated static let pins: String = {
        let pins = [
            place("pin_Notebook0001", "~/notebook", "directory", "ok"),
            session("pin_Release00002", "sess-release", "ok"),
            place("pin_Book00000003", "~/Books/The Left Hand of Darkness.epub", "file", "ok"),
            place("pin_OldPlan00004", "~/Desktop/old-plan", "directory", "missing"),
            session("pin_OldChat00005", "sess-deleted", "missing"),
            session("pin_Review000006", "sess-review", "ok"),
        ]
        return #"{"revision":12,"pins":[\#(pins.joined(separator: ","))]}"#
    }()

    /// The view a server lists as the screen of the Pinned place.
    private static let pinnedView = PluginScreenSidebarEntry(
        id: "acme.pinned", title: "Pinned", icon: "pin", order: 0, scopes: ["server"], at: "place", place: "pinned"
    )

    /// The shell over a server whose pins answer `pins`; everything else is a 404.
    /// `requests` records every pins write as `METHOD body`. `places` is what the server lists
    /// in `/server/info` `places`.
    private static func makeShell(
        size: CGSize,
        regular: Bool,
        places: [PluginScreenSidebarEntry] = [Self.pinnedView],
        pins: String = Self.pins,
        requests: OSAllocatedUnfairLock<[String]> = OSAllocatedUnfairLock(initialState: [])
    ) async throws -> ShellWindow {
        let scope = TestURLProtocol.routeScope { request in
            try Self.answer(request, pins: pins, requests: requests)
        }
        let client = makeTestURLProtocolClient()
        let serverId = "sha256:pinned-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting(pins: true, pluginPlaces: places)
        connection.sessionStore.upsert(makeTestSession(id: "sess-release", name: "Write the release notes", status: .busy))
        connection.sessionStore.upsert(makeTestSession(id: "sess-review", name: "Review the pins change", status: .ready))
        await connection.pins.refresh(api: client)
        return try ShellWindow(root: root, serverId: serverId, scope: scope, size: size, regular: regular)
    }

    /// The server's side: `/pins` answers the list (a POST adds the added
    /// pin's id); everything else is a 404. Runs off the main actor.
    private nonisolated static func answer(
        _ request: URLRequest,
        pins: String,
        requests: OSAllocatedUnfairLock<[String]>
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path == "/pins", request.httpMethod != "GET" {
            let body = String(decoding: Self.body(request), as: UTF8.self)
            requests.withLock { $0.append("\(request.httpMethod ?? "") \(body)") }
        }
        var body: String? = url.path == "/pins" ? pins : nil
        if request.httpMethod == "POST" {
            body = body?.replacingOccurrences(of: #"{"revision""#, with: #"{"pinId":"pin_Release00002","revision""#)
        }
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        return (Data((body ?? #"{"error":"Not found"}"#).utf8), response)
    }

    private nonisolated static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    // MARK: The sidebar's Pinned row

    /// Pinned follows All Sessions at the top of the sidebar's places and opens, in the detail
    /// column, the view the server lists for the Pinned place; the sidebar lists no pins of its own.
    @Test func theSidebarsPinnedRowOpensTheServersPinnedView() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true)
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.pinned.open", in: sidebar) != nil })
        let order = shell.elementOrder(in: sidebar)
        #expect(Array(order.prefix(2)) == ["workspace.allSessions.open", "workspace.pinned.open"], "All Sessions, then Pinned: \(order)")
        #expect(!order.contains { $0.contains(".pin.") }, "the sidebar lists no pins: \(order)")

        try #require(shell.element("workspace.pinned.open", in: sidebar)).sendActions(for: .touchUpInside)
        #expect(await shell.settles { shell.pinnedView?.entry == "acme.pinned" }, "the server's Pinned view shows")
        #expect(shell.pinnedView?.scope == "server" && shell.pinnedView?.page == "list")
        #expect(shell.root.navigation.workspaceStackRouteElements == [.utility(.pinned)])
        _ = await shell.scope.settle()
    }

    /// A server that lists no view for the Pinned place has no Pinned row, and a link to Pinned
    /// says what is missing instead of drawing a screen of its own.
    @Test func aServerWithoutAPinnedViewShowsNoPinnedRow() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true, places: [])
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.agents.open", in: sidebar) != nil })
        #expect(shell.element("workspace.pinned.open", in: sidebar) == nil)

        shell.root.navigation.open(.place(.utility(.pinned)))
        #expect(await shell.settles {
            shell.pinnedRoute?.children.first?.contentUnavailableConfiguration is UIContentUnavailableConfiguration
        })
        #expect(shell.pinnedView == nil)
        _ = await shell.scope.settle()
    }

    /// When the server refuses this device's pairing, Pinned shows the unpaired
    /// state with the two actions, not a page that keeps loading.
    @Test func aRefusedPairingShowsTheUnpairedStateOnPinned() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 1133, height: 744), regular: true)
        defer { shell.end() }
        let sidebar = try #require(shell.sidebar)
        #expect(await shell.settles { shell.element("workspace.pinned.open", in: sidebar) != nil })
        try #require(shell.element("workspace.pinned.open", in: sidebar)).sendActions(for: .touchUpInside)
        #expect(await shell.settles { shell.pinnedView?.entry == "acme.pinned" })

        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.setDevicePairingForTesting(.rejected)

        #expect(await shell.settles {
            shell.pinnedView?.contentUnavailableConfiguration is UIContentUnavailableConfiguration
        }, "the refused pairing takes the page instead of a loading row")
        let configuration = try #require(
            shell.pinnedView?.contentUnavailableConfiguration as? UIContentUnavailableConfiguration
        )
        #expect(configuration.text == "Not Paired with Ready")
        #expect(configuration.secondaryText?.hasSuffix("again with a new code from Ready, or switch to another server.") == true)
        #expect(configuration.button.title == "Pair Again")
        _ = await shell.scope.settle()
    }

    // MARK: Pin and Unpin on session rows

    /// A session row's menu and swipe say Pin for a session not pinned, and
    /// Pin saves that one session; a pinned one says Unpin, which removes it.
    @Test func aSessionRowPinsAndUnpinsItsSession() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, requests: requests)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let view = shell.controller.view!
        let actions = SessionListRowActions(
            open: { _ in }, toggleThread: { _ in }, toggleStoppedMembers: { _ in },
            stop: { _ in }, resume: { _ in }, delete: { _ in nil }, lockTarget: { _ in nil },
            pin: { PinMenu.sessionRowToggle($0, connection: connection, view: view) }
        )
        let palette = ThemeID.dark.palette

        let other = makeTestSession(id: "sess-other", name: "Not pinned", status: .ready)
        let menu = SessionListRowMenus.menu(for: other, actions: actions, in: view)
        let pin = try #require(Self.actions(in: menu).first { $0.accessibilityIdentifier == "session.pin.sess-other" })
        #expect(pin.title == "Pin")
        let swipe = SessionListRowMenus.trailingSwipe(for: other, actions: actions, palette: palette)
        #expect(swipe.actions.map(\.title) == ["Stop", "Pin"], "Stop stays the full swipe")
        pin.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { !$0.isEmpty } })
        let post = try #require(requests.withLock { $0.first })
        #expect(post.hasPrefix("POST "))
        let body = try JSONSerialization.jsonObject(with: Data(post.dropFirst(5).utf8)) as? NSDictionary
        #expect(body == ["target": ["kind": "session", "id": "sess-other"]] as NSDictionary)

        let pinned = try #require(connection.sessionStore.session(id: "sess-release"))
        let unpin = try #require(Self.actions(in: SessionListRowMenus.menu(for: pinned, actions: actions, in: view))
            .first { $0.accessibilityIdentifier == "session.unpin.sess-release" })
        #expect(unpin.title == "Unpin")
        unpin.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.count == 2 } })
        let put = try #require(requests.withLock { $0.last })
        #expect(put.hasPrefix("PUT "))
        #expect(!put.contains("pin_Release00002") && put.contains("pin_Review000006"), "only that session's pin goes: \(put)")
        _ = await shell.scope.settle()
    }

    /// The chat's … menu names the session: Pin Session, or Unpin Session once pinned.
    @Test func theChatMenuSaysPinSessionOrUnpinSession() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let api = try #require(connection.apiClient)
        let view = shell.controller.view!
        let titles = (pin: "Pin Session", unpin: "Unpin Session")
        let pinned = PinMenu.toggle(
            route: .session("sess-release"), titles: titles, identifiers: ("chat.toolbar.menu.pin", "chat.toolbar.menu.unpin"),
            pins: connection.pins, api: api, view: view
        )
        #expect((pinned.title, pinned.identifier) == ("Unpin Session", "chat.toolbar.menu.unpin"))
        let other = PinMenu.toggle(
            route: .session("sess-other"), titles: titles, identifiers: ("chat.toolbar.menu.pin", "chat.toolbar.menu.unpin"),
            pins: connection.pins, api: api, view: view
        )
        #expect((other.title, other.identifier) == ("Pin Session", "chat.toolbar.menu.pin"))
        _ = await shell.scope.settle()
    }

    // MARK: Pinned in the session lists

    /// All Sessions lists its pinned sessions first, one line each in pin order, and lists them
    /// nowhere else; a deleted session's pin lists nowhere.
    @Test func allSessionsListsItsPinnedSessionsFirstAndOnce() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-other", name: "Not pinned", status: .busy))
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-release", "sess-review", "sess-other"]
        }, "Pinned leads, in pin order, and lists its sessions nowhere else")
        let inbox = try #require(list)

        let rows = shell.sessionRows(of: inbox)
        try #require(rows.count == 3)
        #expect(rows.map(\.layout) == [.pinned, .pinned, .full], "One line each in Pinned")
        #expect(rows[1].section == rows[0].section && rows[2].section > rows[0].section, "Pinned is a section of its own")
        let header = try #require(inbox.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: rows[0].section)
        ))
        #expect(shell.descendants(of: header).contains { ($0 as? UILabel)?.text == "Pinned" })
        _ = await shell.scope.settle()
    }

    /// A pinned lead lists one line over its thread strip, closed: its crew is listed nowhere,
    /// Working included, until the strip opens it under the lead, in Pinned.
    @Test func aPinnedLeadsCrewWaitsInItsClosedStrip() async throws {
        let pins = #"{"revision":2,"pins":[\#(Self.session("pin_Lead00000001", "sess-lead", "ok"))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-lead", name: "Build 60 lead", status: .busy))
        for id in ["sess-worker", "sess-reviewer"] {
            var member = makeTestSession(id: id, name: id, status: .busy)
            member.parentSessionId = "sess-lead"
            connection.sessionStore.upsert(member)
        }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            guard let rows = list.map({ shell.sessionRows(of: $0) }) else { return false }
            return rows.first?.id == "sess-lead" && rows.first?.layout == .pinned
                && Set(rows.map(\.id)) == ["sess-lead", "sess-review", "sess-release"]
        }, "Pinned lists the lead alone, and its crew is listed nowhere")
        let inbox = try #require(list)
        let strip = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "thread.nav.sess-lead" })
        #expect(strip.accessibilityValue == "Collapsed")

        strip.sendActions(for: .touchUpInside)
        #expect(await shell.settles {
            let rows = shell.sessionRows(of: inbox)
            return rows.count == 5 && rows[0].id == "sess-lead"
                && Set(rows[1...2].map(\.id)) == ["sess-worker", "sess-reviewer"]
                && rows[1...2].allSatisfy { $0.section == rows[0].section }
        }, "open, the strip lists the crew under the lead, in Pinned: \(shell.sessionRows(of: inbox))")
        _ = await shell.scope.settle()
    }

    /// Pins that name no session the list can show (a file, a deleted session) leave it without
    /// a Pinned section: no empty header, no Edit, every session in its usual section.
    @Test func pinsThatNameNoListedSessionLeaveNoPinnedSection() async throws {
        let entries = [Self.place("pin_Book00000003", "~/Books/report.pdf", "file", "ok"),
                       Self.session("pin_OldChat00005", "sess-deleted", "missing")]
        let pins = #"{"revision":4,"pins":[\#(entries.joined(separator: ","))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        #expect(connection.pins.pins.count == 2, "the list has pins to consider")
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id).sorted() } == ["sess-release", "sess-review"]
        })
        let inbox = try #require(list)

        #expect(shell.sessionRows(of: inbox).map(\.layout) == [.full, .full], "no row is a pinned one")
        let views = shell.descendants(of: inbox)
        #expect(!views.contains { ($0 as? UILabel)?.text == "Pinned" }, "no Pinned header")
        #expect(!views.contains { $0.accessibilityIdentifier == "workspace.sessionList.pinned.edit" }, "no Edit")
        _ = await shell.scope.settle()
    }

    /// Pinned's Edit moves a pinned session's row, and Done saves the order: All Sessions' pins
    /// swap the places they held, and every other pin keeps its own.
    @Test func pinnedEditMovesASessionAndDoneSavesTheOrder() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false, requests: requests)
        defer { shell.end() }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-release", "sess-review"]
        })
        let inbox = try #require(list)
        let edit = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "workspace.sessionList.pinned.edit" })
        #expect(edit.configuration?.title == "Edit")

        edit.sendActions(for: .primaryActionTriggered)
        #expect(await shell.settles { inbox.isEditing && edit.configuration?.title == "Done" })
        // Read now: a notice above Pinned (the failed refresh's cached-data warning) can come in meanwhile.
        let pinned = try #require(shell.sessionRows(of: inbox).first?.section)
        let first = try #require(inbox.layoutAttributesForItem(at: IndexPath(item: 0, section: pinned)))
        // The second pin dragged above the first, as its reorder control moves it.
        #expect(inbox.beginInteractiveMovementForItem(at: IndexPath(item: 1, section: pinned)))
        inbox.updateInteractiveMovementTargetPosition(CGPoint(x: first.frame.midX, y: first.frame.minY + 2))
        inbox.endInteractiveMovement()
        #expect(await shell.settles { shell.sessionRows(of: inbox).map(\.id) == ["sess-review", "sess-release"] },
                "both pins stay in Pinned, in the new order: \(shell.sessionRows(of: inbox))")
        #expect(requests.withLock { !$0.contains { $0.hasPrefix("PUT ") } }, "nothing is saved before Done")
        edit.sendActions(for: .primaryActionTriggered)
        #expect(await shell.settles { !inbox.isEditing })

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { requests.withLock { $0.contains { $0.hasPrefix("PUT ") } } })
        let put = try #require(requests.withLock { $0.first { $0.hasPrefix("PUT ") } })
        let order = ["pin_Notebook0001", "pin_Review000006", "pin_Book00000003", "pin_OldPlan00004", "pin_OldChat00005", "pin_Release00002"]
        let places = order.compactMap { put.range(of: $0)?.lowerBound }
        #expect(places.count == order.count && places == places.sorted(), "Review takes Release's place: \(put)")
        _ = await shell.scope.settle()
    }

    /// Past six pins, Pinned lists the first five and folds the rest behind "N More"; a
    /// folded pin's session stays in its usual section until the fold opens.
    @Test func pastSixPinsTheRestFoldBehindMore() async throws {
        let ids = (1...7).map { "sess-\($0)" }
        let entries = ids.enumerated().map { Self.session("pin_Fold\($0.offset)", $0.element, "ok") }
        let pins = #"{"revision":3,"pins":[\#(entries.joined(separator: ","))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        for id in ids {
            connection.sessionStore.upsert(makeTestSession(id: id, name: "Session \(id)", status: .busy))
        }
        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            return list.map { shell.sessionRows(of: $0).filter { $0.layout == .pinned }.map(\.id) } == Array(ids.prefix(5))
        }, "the first five pins")
        let inbox = try #require(list)
        let folded = shell.sessionRows(of: inbox).filter { ["sess-6", "sess-7"].contains($0.id) }
        #expect(folded.map(\.layout) == [.full, .full], "a folded pin's session keeps its usual row: \(folded)")

        let more = try #require(shell.descendants(of: inbox).compactMap { $0 as? SessionListFoldControl }
            .first { $0.accessibilityIdentifier == "workspace.sessionList.pinned.more" })
        #expect(more.accessibilityLabel == "2 More" && more.accessibilityValue == "Collapsed")
        #expect(more.accessibilityActivate())
        #expect(await shell.settles {
            shell.sessionRows(of: inbox).filter { $0.layout == .pinned }.map(\.id) == ids
        }, "open, the fold lists every pin in Pinned: \(shell.sessionRows(of: inbox))")
        #expect(shell.sessionRows(of: inbox).filter { ids.contains($0.id) }.count == ids.count, "and each once")
        _ = await shell.scope.settle()
    }

    /// A workspace's list leads with its own pinned sessions, in any worktree; a pin of a
    /// session elsewhere stays out of it.
    @Test func aWorkspaceListLeadsWithOnlyItsOwnPinnedSessions() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let workspace = makeTestWorkspace(id: "ws-oppi", name: "oppi")
        connection.workspaceStore.upsert(workspace, serverId: shell.serverId)
        var review = makeTestSession(id: "sess-review", workspaceId: "ws-oppi", name: "Review the pins change", status: .ready)
        review.worktreeId = "wt_feature-aQRrdvpH"
        connection.sessionStore.upsert(review)
        connection.sessionStore.upsert(makeTestSession(id: "sess-local", workspaceId: "ws-oppi", name: "Not pinned", status: .busy))
        shell.root.navigation.open(.place(.sessions(WorkspaceNavTarget(serverId: shell.serverId, workspace: workspace))))

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: WorkspaceDetailViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-review", "sess-local"]
        }, "Only this workspace's pin, from another worktree, then its own sessions; Release runs elsewhere")
        let rows = shell.sessionRows(of: try #require(list))
        #expect(rows.map(\.layout) == [.pinned, .full])
        _ = await shell.scope.settle()
    }

    /// A pinned worker lists at its own pin, always: its pinned lead's open thread does not
    /// list it again as a child row, and the lead's strip still counts the crew.
    @Test func aPinnedWorkerListsOnceBesideItsPinnedLead() async throws {
        let pins = #"{"revision":2,"pins":[\#(Self.session("pin_Lead00000001", "sess-lead", "ok")),\#(Self.session("pin_Worker00002", "sess-worker", "ok"))]}"#
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 1_400), regular: false, pins: pins)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        connection.sessionStore.upsert(makeTestSession(id: "sess-lead", name: "Build 60 lead", status: .busy))
        var worker = makeTestSession(id: "sess-worker", name: "Worker", status: .busy)
        worker.parentSessionId = "sess-lead"
        connection.sessionStore.upsert(worker)

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: SessionInboxViewController.self)
            guard let rows = list.map({ shell.sessionRows(of: $0) }) else { return false }
            return Set(rows.map(\.id)) == ["sess-lead", "sess-worker", "sess-review", "sess-release"]
                && rows.count == 4
                && rows.filter { $0.id == "sess-worker" }.map(\.layout) == [.pinned]
        }, "The worker lists at its own pin: \(list.map { shell.sessionRows(of: $0) } ?? [])")
        let inbox = try #require(list)

        // Opening the lead's thread adds no second row for the worker.
        let strip = try #require(shell.descendants(of: inbox).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "thread.nav.sess-lead" })
        strip.sendActions(for: .touchUpInside)
        #expect(await shell.settles {
            let rows = shell.sessionRows(of: inbox)
            return rows.count == 4
                && rows.filter { $0.id == "sess-worker" }.map(\.layout) == [.pinned]
                && rows.filter { $0.id == "sess-lead" }.count == 1
        }, "one row each, opened: \(shell.sessionRows(of: inbox))")
        _ = await shell.scope.settle()
    }

    /// A workspace whose only session is pinned in another worktree lists Pinned, and no empty
    /// state under it: a pinned row is a row, so the list is not empty.
    @Test func aWorkspaceWhoseOnlySessionIsPinnedShowsNoEmptyState() async throws {
        let shell = try await Self.makeShell(size: CGSize(width: 402, height: 874), regular: false)
        defer { shell.end() }
        let connection = try #require(shell.root.coordinator.connection(for: shell.serverId))
        let workspace = makeTestWorkspace(id: "ws-oppi", name: "oppi")
        connection.workspaceStore.upsert(workspace, serverId: shell.serverId)
        var review = makeTestSession(id: "sess-review", workspaceId: "ws-oppi", name: "Review the pins change", status: .ready)
        review.worktreeId = "wt_feature-aQRrdvpH"
        connection.sessionStore.upsert(review)
        shell.root.navigation.open(.place(.sessions(WorkspaceNavTarget(serverId: shell.serverId, workspace: workspace))))

        var list: UICollectionView?
        #expect(await shell.settles {
            list = shell.sessionList(of: WorkspaceDetailViewController.self)
            return list.map { shell.sessionRows(of: $0).map(\.id) } == ["sess-review"]
        }, "The workspace's other-worktree pin lists in Pinned")
        let open = try #require(list)
        #expect(open.numberOfSections == 1, "Pinned is the list's only section, with no empty state under it")
        _ = await shell.scope.settle()
    }

    private static func actions(in menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let menu = element as? UIMenu { return actions(in: menu) }
            return []
        }
    }
}

/// The real workspace shell in a window of its own: the split layout at a
/// regular width, the drawer at a compact one.
@MainActor
private struct ShellWindow {
    let root: AppRootEnvironment
    let serverId: String
    let scope: TestURLProtocol.RouteScope
    let window: UIWindow
    let controller: WorkspaceShellController

    init(root: AppRootEnvironment, serverId: String, scope: TestURLProtocol.RouteScope, size: CGSize, regular: Bool) throws {
        self.root = root
        self.serverId = serverId
        self.scope = scope
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = regular ? .regular : .compact
        window.traitOverrides.verticalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        // New Panes settings of the test's own: the simulator's saved sides never reach it.
        root.navigation.panes.preferences = UserDefaults(suiteName: "PinnedScreenTests-\(UUID().uuidString)") ?? .standard
        root.navigation.window = window
        root.opener.launchDidFinish()
        controller = WorkspaceShellController(root: root)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
    }

    /// The shell's sidebar: the split's primary column, or the drawer's.
    var sidebar: WorkspaceSidebarViewController? {
        Self.first(WorkspaceSidebarViewController.self, in: controller)
    }

    /// The Pinned place's route, and the server view it shows.
    var pinnedRoute: AppPlaceRouteViewController? {
        Self.first(AppPlaceRouteViewController.self, in: controller)
    }

    var pinnedView: PluginScreenViewController? {
        pinnedRoute.flatMap { Self.first(PluginScreenViewController.self, in: $0) }
    }

    /// The session list of the first `Screen` in the shell (All Sessions, a workspace's list),
    /// brought up to date.
    func sessionList<Screen: UIViewController>(of type: Screen.Type) -> UICollectionView? {
        guard let screen = Self.first(type, in: controller) else { return nil }
        screen.updatePropertiesIfNeeded()
        screen.view.layoutIfNeeded()
        return descendants(of: screen.view).compactMap { $0 as? UICollectionView }
            .first { $0.accessibilityIdentifier == "workspace.sessionList" }
    }

    /// The list's session rows on screen, top to bottom: each row's section, session, and layout.
    /// Other rows (a prompt, the cached-data warning) are left out.
    func sessionRows(of list: UICollectionView) -> [(section: Int, id: String, layout: SessionRowView.Layout)] {
        list.layoutIfNeeded()
        return (0..<list.numberOfSections).flatMap { section in
            (0..<list.numberOfItems(inSection: section)).compactMap { item in
                ((list.cellForItem(at: IndexPath(item: item, section: section)) as? UICollectionViewListCell)?
                    .contentConfiguration as? SessionListEntryConfiguration)
                    .map { (section, $0.row.entry.session.id, $0.row.layout) }
            }
        }
    }

    /// The sidebar row button with `identifier`, on screen.
    func element(_ identifier: String, in sidebar: WorkspaceSidebarViewController) -> SidebarRowElement? {
        sidebarCells(sidebar).map(\.element).first { $0.accessibilityIdentifier == identifier && !$0.isHidden }
    }

    /// Sidebar row identifiers from top to bottom.
    func elementOrder(in sidebar: WorkspaceSidebarViewController) -> [String] {
        sidebarCells(sidebar).sorted { $0.frame.minY < $1.frame.minY }.compactMap {
            $0.element.isHidden ? $0.accessibilityIdentifier : $0.element.accessibilityIdentifier
        }
    }

    private func sidebarCells(_ sidebar: WorkspaceSidebarViewController) -> [SidebarListCell] {
        guard let list = descendants(of: sidebar.view).compactMap({ $0 as? UICollectionView })
            .first(where: { $0.accessibilityIdentifier == "workspace.sidebar.scroll" }) else { return [] }
        return list.visibleCells.compactMap { $0 as? SidebarListCell }.filter { !$0.isHidden }
    }

    /// Lays the window out until `condition` holds.
    func settles(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) {
            controller.updatePropertiesIfNeeded()
            sidebar?.loadViewIfNeeded()
            sidebar?.updatePropertiesIfNeeded()
            pinnedRoute?.children.first?.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            sidebar?.view.layoutIfNeeded()
            return condition()
        }
    }

    func end() {
        hideTestWindow(window)
        window.rootViewController = nil
        scope.end()
    }

    func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    private static func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
        (controller as? T) ?? (controller.presentedViewController.flatMap { first(type, in: $0) })
            ?? controller.children.lazy.compactMap { first(type, in: $0) }.first
    }
}
