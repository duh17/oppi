import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Per-row `oppi.chat` tallies in session lists and plugin session rows: watches only while on
/// screen for servers with an `inLists` chat view, releases on scroll-away, starts no watch on an
/// ordinary server, renders tallies on the metrics line, and keeps counts visible on locked chats.
@MainActor
@Suite("Session list tallies", .serialized)
struct SessionListTalliesTests {
    private static func makeConnection(
        serverId: String,
        chatEntries: [PluginScreenSidebarEntry]
    ) throws -> (ServerConnection, PluginScreenStream, ScriptedScreenSocketFactory) {
        let connection = ServerConnection()
        connection.setPreviewServerId(serverId)
        connection.setSplitStreamCapabilitiesForTesting(pluginChat: chatEntries)
        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                PluginScreenStream.Endpoint(
                    url: url, token: { "tok" }, renewer: nil,
                    tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct
                )
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        return (connection, stream, factory)
    }

    private static func entry(_ id: String, inLists: Bool? = nil) -> PluginScreenSidebarEntry {
        PluginScreenSidebarEntry(
            id: id, title: id, icon: "person.2", order: 0, scopes: ["session"],
            at: "chat", opens: "drawer", size: "regular", inLists: inLists
        )
    }

    private static func makeSession(id: String, name: String) -> Session {
        let now = Date()
        return Session(
            id: id, workspaceId: "ws-1", name: name, status: .busy,
            createdAt: now, lastActivity: now, messageCount: 3,
            tokens: .init(input: 100, output: 50), cost: 0.12
        )
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test func ordinaryServerWithoutInListsStartsNoWatch() async throws {
        let (connection, stream, factory) = try Self.makeConnection(
            serverId: "sha256:ordinary-\(UUID().uuidString)",
            chatEntries: [Self.entry("board", inLists: nil)]
        )
        _ = stream
        let watcher = SessionListTalliesWatcher()
        let cell = UICollectionViewCell()
        watcher.willDisplay(cell: cell, sessionId: "s-1", connection: connection)

        #expect(watcher.watches.isEmpty)
        #expect(watcher.tallies(for: "s-1", connection: connection).isEmpty)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) {
            factory.sockets.isEmpty
        })
        watcher.didEndDisplaying(cell: cell)
    }

    @Test(.timeLimit(.minutes(1)))
    func serverWithInListsWatchesOnlyVisibleRowsAndUnwatchesOnScrollAway() async throws {
        let (connection, stream, factory) = try Self.makeConnection(
            serverId: "sha256:inlists-\(UUID().uuidString)",
            chatEntries: [
                Self.entry("crew", inLists: true),
                Self.entry("notes", inLists: nil),
            ]
        )
        _ = stream
        let watcher = SessionListTalliesWatcher()
        let cell1 = UICollectionViewCell()
        let cell2 = UICollectionViewCell()

        watcher.willDisplay(cell: cell1, sessionId: "s-1", connection: connection)
        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition {
            socket.sent.contains { $0.contains(#""entry":"oppi.chat""#) && $0.contains(#""scope":"session:s-1""#) }
        })
        // Extract watch id and deliver an oppi.chat page with tallies from both an `inLists` view and a non-`inLists` view.
        let watchFrame = try #require(socket.sent.first.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        })
        #expect(watchFrame["entry"] as? String == ChatViews.indexEntry)
        #expect(watchFrame["scope"] as? String == "session:s-1")
        #expect(watchFrame["page"] as? String == ChatViews.indexPage)
        let watchId = try #require(watchFrame["watch"] as? String)

        let payload = """
        {"type":"value","watch":"\(watchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[
          {"kind":"item","id":"crew","title":"Crew","link":"oppi://panel?session=s-1&id=crew","tallies":[
            {"title":"Needs you","value":1,"tone":"warning"},
            {"title":"Working","value":2,"tone":"accent"},
            {"title":"Failed","value":0,"tone":"danger"}
          ]},
          {"kind":"item","id":"notes","title":"Notes","link":"oppi://panel?session=s-1&id=notes","tallies":[
            {"title":"Notes","value":5,"tone":"secondary"}
          ]}
        ]}]}}
        """
        socket.yield(payload)
        #expect(await waitForMainActorCondition {
            watcher.tallies(for: "s-1", connection: connection).map(\.title) == ["Needs you", "Working"]
        })
        #expect(watcher.tallies(for: "s-1", connection: connection).map(\.value) == [1, 2])
        // A row not on screen has no watch.
        #expect(watcher.tallies(for: "s-2", connection: connection).isEmpty)

        // Second row scrolls on screen -> watched; first row scrolls away -> unwatched.
        watcher.willDisplay(cell: cell2, sessionId: "s-2", connection: connection)
        #expect(await waitForMainActorCondition {
            socket.sent.contains { $0.contains(#""scope":"session:s-2""#) }
        })
        watcher.didEndDisplaying(cell: cell1)
        #expect(await waitForMainActorCondition {
            socket.sent.contains { $0.contains(#""type":"unwatch""#) && $0.contains(#""watch":"\#(watchId)""#) }
        })
        // Last known tallies stay cached in memory while the screen lives, and clear on stopAll().
        #expect(watcher.tallies(for: "s-1", connection: connection).map(\.value) == [1, 2])
        watcher.stopAll()
        #expect(watcher.tallies(for: "s-1", connection: connection).isEmpty)
    }

    @Test func sessionRowViewDrawsNonZeroTalliesOnMetricsLineAndKeepsThemWhenLocked() throws {
        let session = Self.makeSession(id: "s-row-1", name: "Release")
        let presentation = SessionRowPresentationBuilder.make(
            session: session,
            pendingAskCount: 0,
            pendingAsk: nil,
            workspaceContext: "Shop",
            seenAt: nil,
            searchSnippet: nil,
            catalogModels: []
        )
        let tallies = [
            PluginScreenTally(title: "Needs you", value: 1, tone: "warning"),
            PluginScreenTally(title: "Working", value: 3, tone: "accent"),
            PluginScreenTally(title: "Failed", value: 0, tone: "danger"),
        ]

        // Unlocked row shows tallies on the metrics line, omitting zero.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 120)
        let rowView = SessionRowView(combinesAccessibility: true, layout: .full)
        rowView.frame = window.bounds
        window.addSubview(rowView)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        rowView.apply(
            SessionRowView.Content(presentation: presentation, tallies: tallies),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        window.layoutIfNeeded()
        let tallyLabel = try #require(
            Self.descendants(of: rowView).compactMap { $0 as? UILabel }.first {
                $0.accessibilityIdentifier == "session.tallies.s-row-1"
            }
        )
        #expect(!tallyLabel.isHidden)
        #expect(tallyLabel.attributedText?.string == "1 Needs you \u{00B7} 3 Working")
        #expect(rowView.accessibilityLabel?.contains("1 Needs you, 3 Working") == true)

        // Locked row hides cost/details but keeps counts visible.
        rowView.apply(
            SessionRowView.Content(presentation: presentation, lockBadge: .locked, hidesDetails: true, tallies: tallies),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        #expect(!tallyLabel.isHidden)
        #expect(tallyLabel.attributedText?.string == "1 Needs you \u{00B7} 3 Working")

        // Empty tallies hides the label cleanly (ordinary server look).
        rowView.apply(
            SessionRowView.Content(presentation: presentation, tallies: []),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        #expect(tallyLabel.isHidden)
    }

    @Test func pluginScreenSessionRowDrawsTalliesAndRedactsReasonWhenLocked() throws {
        let row = try JSONDecoder().decode(PluginScreenRow.self, from: JSONEncoder().encode(JSONValue.object([
            "kind": .string("session"),
            "id": .string("s-plug-1"),
            "title": .string("Deploy"),
            "at": .number(1_766_394_000_000),
            "mark": .string("failed"),
            "reason": .string("Secret failure detail"),
        ])))
        let tallies = [
            PluginScreenTally(title: "Needs you", value: 1, tone: "warning"),
            PluginScreenTally(title: "Failed", value: 0, tone: "danger"),
            PluginScreenTally(title: "Done", value: 4, tone: "secondary"),
        ]
        let unlocked = PluginScreenStyle.session(
            row, lock: .none, tallies: tallies, large: false, palette: ThemeID.dark.palette
        )
        let unlockedLabels = Self.descendants(of: unlocked).compactMap { $0 as? UILabel }
        #expect(unlockedLabels.contains { $0.text == "Secret failure detail" })
        let tallyLabel = try #require(unlockedLabels.first { $0.accessibilityIdentifier == "session.tallies.s-plug-1" })
        #expect(tallyLabel.attributedText?.string == "1 Needs you \u{00B7} 4 Done")

        let locked = PluginScreenStyle.session(
            row, lock: .locked, tallies: tallies, large: false, palette: ThemeID.dark.palette
        )
        let lockedLabels = Self.descendants(of: locked).compactMap { $0 as? UILabel }
        #expect(!lockedLabels.contains { $0.text == "Secret failure detail" })
        #expect(lockedLabels.contains { $0.attributedText?.string == "1 Needs you \u{00B7} 4 Done" })
    }

    @Test(.timeLimit(.minutes(1)))
    func mountedPluginScreenSessionRowStartsAndStopsTallyWatch() async throws {
        let serverId = "sha256:plugin-mounted-\(UUID().uuidString)"
        let (connection, stream, factory) = try Self.makeConnection(
            serverId: serverId,
            chatEntries: [Self.entry("crew", inLists: true)]
        )
        _ = stream
        let root = makeTestAppRoot()
        let screen = PluginScreenViewController(
            entry: "oppi.place.page",
            scope: "server",
            page: "place-1",
            title: "Shop",
            root: root,
            connection: connection,
            given: try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(JSONValue.object([
                "title": .string("Shop"),
                "sections": .array([.object([
                    "id": .string("sessions"),
                    "rows": .array([.object([
                        "kind": .string("session"),
                        "id": .string("s-mounted-1"),
                        "title": .string("Mounted Session"),
                        "at": .number(1_766_394_000_000),
                    ])]),
                ])]),
            ])))
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        defer {
            screen.sessionTallies.stopAll()
            hideTestWindow(window)
        }

        window.layoutIfNeeded()
        screen.updatePropertiesIfNeeded()
        screen.collectionView.layoutIfNeeded()

        // UIKit must invoke the @objc delegate hook on the mounted PluginScreenViewController.
        let started = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.collectionView.layoutIfNeeded()
            return factory.sockets.first?.sent.contains {
                $0.contains(#""entry":"oppi.chat""#) && $0.contains(#""scope":"session:s-mounted-1""#)
            } == true
        }
        #expect(started, "mounted PluginScreenViewController never started a tally watch for its visible session row")

        let socket = try #require(factory.sockets.first)
        let watchFrame = try #require(socket.sent.first.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        })
        let watchId = try #require(watchFrame["watch"] as? String)
        socket.yield("""
        {"type":"value","watch":"\(watchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[
          {"kind":"item","id":"crew","title":"Crew","link":"oppi://panel?session=s-mounted-1&id=crew","tallies":[
            {"title":"Needs you","value":1,"tone":"warning"}
          ]}
        ]}]}}
        """)

        let rendered = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.updatePropertiesIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return screen.collectionView.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { $0 as? UILabel }
                .contains { $0.accessibilityIdentifier == "session.tallies.s-mounted-1" && $0.attributedText?.string == "1 Needs you" }
        }
        #expect(rendered, "mounted PluginScreenViewController did not render received tallies")

        // Removing the row triggers didEndDisplaying and unwatches.
        screen.show(try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(JSONValue.object([
            "title": .string("Shop"),
            "sections": .array([]),
        ]))))
        let unwatched = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.updatePropertiesIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return socket.sent.contains { $0.contains(#""type":"unwatch""#) && $0.contains(#""watch":"\#(watchId)""#) }
        }
        #expect(unwatched, "mounted PluginScreenViewController did not unwatch when session row left screen")
    }

    @Test(.timeLimit(.minutes(1)))
    func coldLaunchVisibleRowsStartTallyWatchesWhenCapabilitiesArrive() async throws {
        let serverId = "sha256:cold-launch-\(UUID().uuidString)"
        let server = try #require(PairedServer(from: ServerCredentials(
            host: "cold-launch.invalid",
            port: 7749,
            token: "sk_test",
            name: "Cold",
            serverFingerprint: serverId
        )))
        let root = makeTestAppRoot()
        root.coordinator.serverStore.replaceServersForPreview([server])
        #expect(root.navigation.chooseServer(server.id, coordinator: root.coordinator))
        let connection = try #require(root.coordinator.connection(for: server.id))
        // Mirror cold launch: stores know activeServerId before currentServerId commits on installRoute.
        connection.workspaceStore.switchServer(to: serverId)
        connection.sessionStore.switchServer(to: serverId)
        #expect(connection.currentServerId == nil)
        #expect(connection.workspaceStore.activeServerId == serverId)

        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                PluginScreenStream.Endpoint(
                    url: url, token: { "tok" }, renewer: nil,
                    tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct
                )
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)

        var session = Self.makeSession(id: "s-cold-1", name: "Cold Session")
        session.engine = .durable
        connection.sessionStore.upsert(session)

        // Mount real All Sessions while currentServerId == nil and capabilities == nil.
        let inbox = SessionInboxViewController(root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: inbox)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let rowVisible = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            inbox.updatePropertiesIfNeeded()
            return Self.descendants(of: inbox.view)
                .compactMap { $0 as? UILabel }
                .contains { $0.text == "Cold Session" }
        }
        #expect(rowVisible, "cached session did not appear in All Sessions")

        // Now route installs and /server/info arrives with inLists: true, without scrolling the list.
        connection.setPreviewServerId(serverId)
        connection.setSplitStreamCapabilitiesForTesting(pluginChat: [Self.entry("crew", inLists: true)])
        inbox.setNeedsUpdateProperties()
        inbox.updatePropertiesIfNeeded()

        let watched = await waitForMainActorCondition(timeout: .seconds(2)) {
            inbox.updatePropertiesIfNeeded()
            return factory.sockets.first?.sent.contains {
                $0.contains(#""entry":"oppi.chat""#) && $0.contains(#""scope":"session:s-cold-1""#)
            } == true
        }
        #expect(watched, "initially visible row dropped its tally watch during cold launch before currentServerId committed")
    }

    @Test(.timeLimit(.minutes(1)))
    func fastScrollStartsNoWatchPingsAreRateLimitedAndCachedTalliesSurviveScrollAway() async throws {
        let serverId = "sha256:perf-f4-\(UUID().uuidString)"
        let (connection, stream, factory) = try Self.makeConnection(
            serverId: serverId,
            chatEntries: [Self.entry("crew", inLists: true)]
        )
        _ = stream
        let watcher = SessionListTalliesWatcher()
        defer { watcher.stopAll() }

        // 1. Open the socket with one staying row first so subsequent scroll/ping tests hit an open socket.
        var stayedCells: [UICollectionViewCell] = []
        let firstCell = UICollectionViewCell()
        stayedCells.append(firstCell)
        watcher.willDisplay(cell: firstCell, sessionId: "s-stay-0", connection: connection)
        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            socket.sent.contains { $0.contains(#""scope":"session:s-stay-0""#) }
        })

        // 2. A row that scrolls past quickly on an open socket starts no watch at all.
        let fleetingCell = UICollectionViewCell()
        watcher.willDisplay(cell: fleetingCell, sessionId: "s-fleeting", connection: connection)
        watcher.didEndDisplaying(cell: fleetingCell)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            !socket.sent.contains { $0.contains(#""scope":"session:s-fleeting""#) }
        }, "a row that scrolled past immediately still started a tally watch")

        // 3. Starting many watches on an open socket rate-limits watch_ping instead of flooding pings.
        for index in 1..<10 {
            let cell = UICollectionViewCell()
            stayedCells.append(cell)
            watcher.willDisplay(cell: cell, sessionId: "s-stay-\(index)", connection: connection)
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            socket.sent.filter { $0.contains(#""type":"watch""#) }.count == 10
        })
        #expect(socket.pingCount <= 2, "10 watches on an open socket flooded \(socket.pingCount) watch_ping frames")

        // 4. Cached tallies stay in memory when a row scrolls away, and changing one session's tallies
        //    does not invalidate an observer of unrelated rows.
        let watchFrame = try #require(socket.sent.first { $0.contains(#""scope":"session:s-stay-0""#) }.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        })
        let watchId = try #require(watchFrame["watch"] as? String)
        let observedInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = watcher.tallies(for: "s-stay-1", connection: connection)
        } onChange: {
            observedInvalidations.withLock { $0 += 1 }
        }
        socket.yield("""
        {"type":"value","watch":"\(watchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[
          {"kind":"item","id":"crew","title":"Crew","link":"oppi://panel?session=s-stay-0&id=crew","tallies":[
            {"title":"Needs you","value":1,"tone":"warning"}
          ]}
        ]}]}}
        """)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            watcher.tallies(for: "s-stay-0", connection: connection).map(\.value) == [1]
        })
        // Scrolling s-stay-0 off screen unwatches it, but keeps its last known tallies in memory.
        watcher.didEndDisplaying(cell: stayedCells[0])
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            socket.sent.contains { $0.contains(#""type":"unwatch""#) && $0.contains(#""watch":"\#(watchId)""#) }
        })
        #expect(
            watcher.tallies(for: "s-stay-0", connection: connection).map(\.value) == [1],
            "scrolling off screen discarded cached tallies instead of keeping them while the screen lives"
        )
        try? await Task.sleep(for: .milliseconds(50))
        let invalidations = observedInvalidations.withLock { $0 }
        #expect(invalidations == 0, "unrelated row observation invalidated \(invalidations) times")
    }

    @Test(.timeLimit(.minutes(1)))
    func aRowHasALineForTalliesOnlyWhileItShowsSome() async throws {
        // Part A: All Sessions (SessionRowView) on a hasPlaces server for an idle session with no metrics.
        let serverId = "sha256:height-f5-\(UUID().uuidString)"
        let server = try #require(PairedServer(from: ServerCredentials(
            host: "height-f5.invalid",
            port: 7749,
            token: "sk_test",
            name: "Roam",
            serverFingerprint: serverId
        )))
        let root = makeTestAppRoot()
        root.coordinator.serverStore.replaceServersForPreview([server])
        #expect(root.navigation.chooseServer(server.id, coordinator: root.coordinator))
        let connection = try #require(root.coordinator.connection(for: server.id))
        connection.setPreviewServerId(serverId)
        connection.setSplitStreamCapabilitiesForTesting(pluginChat: [Self.entry("crew", inLists: true)])
        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                PluginScreenStream.Endpoint(
                    url: url, token: { "tok" }, renewer: nil,
                    tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct
                )
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)

        let now = Date()
        var idleSession = Session(
            id: "s-idle-height",
            workspaceId: "ws-1",
            workspaceName: "Shop",
            name: "Calm Session",
            status: .ready,
            createdAt: now,
            lastActivity: now,
            messageCount: 1,
            tokens: .init(input: 0, output: 0),
            cost: 0
        )
        idleSession.standing = SessionStanding(mark: nil)
        idleSession.engine = .durable
        connection.sessionStore.upsert(idleSession)
        // Elsewhere a session at rest has a word on that line.
        connection.serverCapabilities?.places = .init(version: 2)

        let inbox = SessionInboxViewController(root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let inboxWindow = UIWindow(windowScene: scene)
        inboxWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        inboxWindow.traitOverrides.preferredContentSizeCategory = .large
        inboxWindow.rootViewController = UINavigationController(rootViewController: inbox)
        inboxWindow.makeKeyAndVisible()
        defer { hideTestWindow(inboxWindow) }

        let inboxCollection = try #require(Self.descendants(of: inbox.view).compactMap { $0 as? UICollectionView }.first)
        let inboxReady = await waitForMainActorCondition(timeout: .seconds(3)) {
            inboxWindow.layoutIfNeeded()
            inboxCollection.layoutIfNeeded()
            return inboxCollection.visibleCells.contains { cell in
                Self.descendants(of: cell).compactMap { ($0 as? UILabel)?.text }.contains("Calm Session")
            }
        }
        #expect(inboxReady)
        let idleCellBefore = try #require(inboxCollection.visibleCells.first { cell in
            Self.descendants(of: cell).compactMap { ($0 as? UILabel)?.text }.contains("Calm Session")
        })
        let inboxHeightBefore = idleCellBefore.frame.height

        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            socket.sent.contains { $0.contains(#""scope":"session:s-idle-height""#) }
        })
        let watchId = try #require(socket.sent.first { $0.contains(#""scope":"session:s-idle-height""#) }.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }?["watch"] as? String)
        socket.yield("""
        {"type":"value","watch":"\(watchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[
          {"kind":"item","id":"crew","title":"Crew","link":"oppi://panel?session=s-idle-height&id=crew","tallies":[
            {"title":"Needs you","value":1,"tone":"warning"},
            {"title":"Working","value":2,"tone":"accent"}
          ]}
        ]}]}}
        """)
        let talliesShownInInbox = await waitForMainActorCondition(timeout: .seconds(2)) {
            inboxWindow.layoutIfNeeded()
            inboxCollection.layoutIfNeeded()
            return inboxCollection.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { $0 as? UILabel }
                .contains { $0.accessibilityIdentifier == "session.tallies.s-idle-height" && !$0.isHidden }
        }
        #expect(talliesShownInInbox)
        let idleCellAfter = try #require(inboxCollection.visibleCells.first { cell in
            Self.descendants(of: cell).compactMap { ($0 as? UILabel)?.text }.contains("Calm Session")
        })
        #expect(
            idleCellAfter.frame.height > inboxHeightBefore + 5,
            "a row without tallies left room for them: \(inboxHeightBefore), with them \(idleCellAfter.frame.height)"
        )
        socket.yield("""
        {"type":"value","watch":"\(watchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[]}]}}
        """)
        let talliesClearedInInbox = await waitForMainActorCondition(timeout: .seconds(2)) {
            inboxWindow.layoutIfNeeded()
            inboxCollection.layoutIfNeeded()
            return !inboxCollection.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { $0 as? UILabel }
                .contains { $0.accessibilityIdentifier == "session.tallies.s-idle-height" && !$0.isHidden }
        }
        #expect(talliesClearedInInbox)
        let idleCellCleared = try #require(inboxCollection.visibleCells.first { cell in
            Self.descendants(of: cell).compactMap { ($0 as? UILabel)?.text }.contains("Calm Session")
        })
        #expect(
            abs(idleCellCleared.frame.height - inboxHeightBefore) < 0.5,
            "an emptied line stayed: \(inboxHeightBefore) before, \(idleCellCleared.frame.height) after"
        )

        // Part B: Mounted PluginScreenViewController session row with a 2-line title + failure reason.
        let screen = PluginScreenViewController(
            entry: "oppi.place.page",
            scope: "server",
            page: "place-height",
            title: "Shop",
            root: root,
            connection: connection,
            given: try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(JSONValue.object([
                "title": .string("Shop"),
                "sections": .array([.object([
                    "id": .string("sessions"),
                    "rows": .array([.object([
                        "kind": .string("session"),
                        "id": .string("s-plug-height"),
                        "title": .string("Very long session title that wraps cleanly onto two full lines in the project page"),
                        "at": .number(1_766_394_000_000),
                        "mark": .string("failed"),
                        "reason": .string("Provider returned HTTP 503"),
                    ])]),
                ])]),
            ])))
        )
        let pluginWindow = UIWindow(windowScene: scene)
        pluginWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        pluginWindow.traitOverrides.preferredContentSizeCategory = .large
        pluginWindow.rootViewController = UINavigationController(rootViewController: screen)
        pluginWindow.makeKeyAndVisible()
        defer {
            screen.sessionTallies.stopAll()
            hideTestWindow(pluginWindow)
        }
        let pluginReady = await waitForMainActorCondition(timeout: .seconds(2)) {
            pluginWindow.layoutIfNeeded()
            screen.updatePropertiesIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return !screen.collectionView.visibleCells.isEmpty
        }
        #expect(pluginReady)
        let pluginHeightBefore = try #require(screen.collectionView.visibleCells.first).frame.height

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            socket.sent.contains { $0.contains(#""scope":"session:s-plug-height""#) }
        })
        let pluginWatchId = try #require(socket.sent.first { $0.contains(#""scope":"session:s-plug-height""#) }.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }?["watch"] as? String)
        socket.yield("""
        {"type":"value","watch":"\(pluginWatchId)","value":{"title":"Chat","sections":[{"id":"views","rows":[
          {"kind":"item","id":"crew","title":"Crew","link":"oppi://panel?session=s-plug-height&id=crew","tallies":[
            {"title":"Needs you","value":1,"tone":"warning"}
          ]}
        ]}]}}
        """)
        let talliesShownInPlugin = await waitForMainActorCondition(timeout: .seconds(2)) {
            pluginWindow.layoutIfNeeded()
            screen.updatePropertiesIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return screen.collectionView.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { $0 as? UILabel }
                .contains { $0.accessibilityIdentifier == "session.tallies.s-plug-height" && $0.attributedText?.string == "1 Needs you" }
        }
        #expect(talliesShownInPlugin)
        let pluginHeightAfter = try #require(screen.collectionView.visibleCells.first).frame.height
        #expect(
            pluginHeightAfter > pluginHeightBefore + 5,
            "a row without tallies left room for them: \(pluginHeightBefore), with them \(pluginHeightAfter)"
        )
    }
}
