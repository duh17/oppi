import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A `counts` row in a plugin page (`protocol/screens.json`'s `counts` fixture): side-by-side
/// count buttons, zero omission, closed rows, tap-to-open/close, one open at a time, "Show all",
/// push-only counts, full untruncated questions and failure reasons, survival across updates,
/// accessibility text-size wrapping, inner-row actions/menus, and device-lock redaction.
@MainActor
@Suite("Plugin screen counts row", .serialized)
struct PluginScreenCountsTests {
    private static let entry = "test.counts"

    private static func countsFixture() throws -> JSONValue {
        struct Fixture: Decodable { let pages: [String: JSONValue] }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
        return try #require(fixture.pages["counts"])
    }

    private func show(_ screen: PluginScreenViewController, category: UIContentSizeCategory? = nil) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        if let category {
            window.traitOverrides.preferredContentSizeCategory = category
        }
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func screen(
        scope: String = "server",
        page: String = "list",
        root: AppRootEnvironment = makeTestAppRoot()
    ) -> PluginScreenViewController {
        PluginScreenViewController(entry: Self.entry, scope: scope, page: page, title: "", root: root)
    }

    private func settle(
        _ screen: PluginScreenViewController,
        until ready: @escaping () -> Bool = { true }
    ) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.setNeedsUpdateProperties()
            screen.updatePropertiesIfNeeded()
            screen.view.window?.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return !screen.collectionView.visibleCells.isEmpty && ready()
        }
    }

    private func id(_ section: String, _ row: String, page: String = "list") -> String {
        "screen.\(Self.entry).\(page).\(section).\(row)"
    }

    private func views<T: UIView>(_ type: T.Type, _ identifier: String, in screen: PluginScreenViewController) -> [T] {
        screen.collectionView.visibleCells.flatMap { cell in
            ([cell] + Self.descendants(of: cell)).compactMap { $0 as? T }.filter { $0.accessibilityIdentifier == identifier }
        }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test("renders non-zero counts side by side >= 44 pt, shows closed rows, toggles open/close, and pushes Show all / push-only counts")
    func countsRowBehavior() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }

        screen.receive(.value(watch: "w", value: try Self.countsFixture()))
        let ready = await settle(screen) {
            !self.views(PluginScreenCountButton.self, self.id("subagents", "states.needs"), in: screen).isEmpty
        }
        #expect(ready)

        // Non-zero counts show side by side; zero count ("failed") is omitted.
        let needs = try #require(views(PluginScreenCountButton.self, id("subagents", "states.needs"), in: screen).first)
        let working = try #require(views(PluginScreenCountButton.self, id("subagents", "states.working"), in: screen).first)
        let done = try #require(views(PluginScreenCountButton.self, id("subagents", "states.done"), in: screen).first)
        #expect(views(PluginScreenCountButton.self, id("subagents", "states.failed"), in: screen).isEmpty)

        // At least 44 pt tall and side by side (same vertical center, increasing minX).
        for button in [needs, working, done] {
            #expect(button.frame.height >= 44)
            #expect(!button.accessibilityTraits.contains(.selected))
        }
        let needsRect = needs.convert(needs.bounds, to: screen.collectionView)
        let workingRect = working.convert(working.bounds, to: screen.collectionView)
        let doneRect = done.convert(done.bounds, to: screen.collectionView)
        #expect(abs(needsRect.midY - workingRect.midY) < 2)
        #expect(needsRect.minX < workingRect.minX && workingRect.minX < doneRect.minX)
        #expect(needs.accessibilityLabel == "1 Needs you")
        #expect(working.accessibilityLabel == "2 Working")
        #expect(done.accessibilityLabel == "281 Done")

        // Closed state shows the `closed` rows in order.
        #expect(screen.items(in: "subagents") == ["states", "migration-plan", "sync-engine"])

        // Tap Working: opens only its rows + "Show all" (value 2 > 1 row, push "working").
        let closedBorder = working.layer.borderWidth
        working.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) {
            screen.items(in: "subagents") == ["states", "sync-engine", PluginScreenViewController.showAllRow + "states"]
        })
        #expect(screen.items(in: "subagents") == ["states", "sync-engine", PluginScreenViewController.showAllRow + "states"])
        #expect(working.isSelected)
        #expect(working.accessibilityTraits.contains(.selected))
        #expect(working.accessibilityValue == "Expanded")
        #expect(needs.accessibilityValue == "Collapsed")
        #expect(!needs.accessibilityTraits.contains(.selected))
        // Non-colour marker: thicker border when open.
        #expect(working.layer.borderWidth > closedBorder)
        let showAll = try #require(views(UIButton.self, id("subagents", "states.working.showAll"), in: screen).first)
        #expect(showAll.accessibilityLabel == "Show all")

        // Tap Needs you: switches open count (only one open at a time), no Show all (value 1 == 1 row).
        needs.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "migration-plan"] })
        #expect(screen.items(in: "subagents") == ["states", "migration-plan"])
        #expect(needs.isSelected && needs.accessibilityTraits.contains(.selected))
        #expect(!working.isSelected && !working.accessibilityTraits.contains(.selected))
        #expect(views(UIButton.self, id("subagents", "states.working.showAll"), in: screen).isEmpty)

        // Second tap on Needs you closes it back to `closed` rows.
        needs.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "migration-plan", "sync-engine"] })
        #expect(screen.items(in: "subagents") == ["states", "migration-plan", "sync-engine"])
        #expect(!needs.isSelected && !needs.accessibilityTraits.contains(.selected))

        // Tapping a push-only count ("done", no inline rows) pushes its page immediately.
        let nav = try #require(screen.navigationController)
        done.sendActions(for: .primaryActionTriggered)
        let pushedDone = await waitForMainActorCondition(timeout: .seconds(2)) {
            (nav.topViewController as? PluginScreenViewController)?.page == "done"
        }
        #expect(pushedDone)
        nav.popToRootViewController(animated: false)
        #expect(await settle(screen))

        // Tapping "Show all" under Working pushes the "working" page.
        working.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) { !self.views(UIButton.self, self.id("subagents", "states.working.showAll"), in: screen).isEmpty })
        let showAllButton = try #require(views(UIButton.self, id("subagents", "states.working.showAll"), in: screen).first)
        showAllButton.sendActions(for: .touchUpInside)
        let pushedWorking = await waitForMainActorCondition(timeout: .seconds(2)) {
            (nav.topViewController as? PluginScreenViewController)?.page == "working"
        }
        #expect(pushedWorking)
    }

    @Test("open count survives updates, reuses buttons without jumping, and never truncates long questions or failure reasons")
    func survivesUpdatesAndNeverTruncates() async throws {
        let longQuestion = "Should we keep the existing compatibility view during the two-phase database rollout, or drop it immediately once all replicas finish catching up?"
        let longReason = "Provider returned HTTP 503 Service Unavailable after three retries across all configured fallback endpoints while streaming the final patch."
        let page: JSONValue = .object([
            "title": .string("Subagents"),
            "sections": .array([.object([
                "id": .string("subagents"),
                "rows": .array([.object([
                    "kind": .string("counts"),
                    "id": .string("states"),
                    "closed": .array([.string("q1")]),
                    "counts": .array([
                        .object([
                            "id": .string("needs"), "title": .string("Needs you"), "value": .number(1), "tone": .string("warning"),
                            "rows": .array([.object([
                                "kind": .string("item"), "id": .string("q1"), "title": .string("planner"),
                                "subtitle": .string(longQuestion),
                                "actions": .array([.object([
                                    "id": .string("archive"), "title": .string("Archive"), "symbol": .string("archivebox"), "fullSwipe": .bool(false),
                                ])]),
                            ])]),
                        ]),
                        .object([
                            "id": .string("failed"), "title": .string("Failed"), "value": .number(1), "tone": .string("danger"),
                            "rows": .array([.object([
                                "kind": .string("item"), "id": .string("f1"), "title": .string("migrator"),
                                "subtitle": .string(longReason),
                            ])]),
                        ]),
                    ]),
                ])]),
            ])]),
        ])

        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: page))
        #expect(await settle(screen) { !self.views(PluginScreenCountButton.self, self.id("subagents", "states.failed"), in: screen).isEmpty })

        // Closed question is rendered whole with numberOfLines == 0.
        let q1Button = try #require(views(UIButton.self, id("subagents", "q1"), in: screen).first)
        let q1Cell = try #require(screen.collectionView.visibleCells.first { q1Button.isDescendant(of: $0) })
        let q1Subtitle = try #require(Self.descendants(of: q1Cell).compactMap { $0 as? UILabel }.first { $0.text == longQuestion })
        #expect(q1Subtitle.numberOfLines == 0)

        // Inner row swipe action is wired through RowIndex.
        let swipe = screen.rowActions(for: "q1")
        #expect(swipe.map(\.title) == ["Archive"])
        #expect(swipe.first?.performsWithFullSwipe == false)

        // Open Failed: failure reason is whole with numberOfLines == 0.
        let failedButton = try #require(views(PluginScreenCountButton.self, id("subagents", "states.failed"), in: screen).first)
        failedButton.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "f1"] })
        let f1Button = try #require(views(UIButton.self, id("subagents", "f1"), in: screen).first)
        let f1Cell = try #require(screen.collectionView.visibleCells.first { f1Button.isDescendant(of: $0) })
        let f1Subtitle = try #require(Self.descendants(of: f1Cell).compactMap { $0 as? UILabel }.first { $0.text == longReason })
        #expect(f1Subtitle.numberOfLines == 0)

        // Update count value via ops: Failed stays open, button instance is reused, offset does not jump.
        let offsetBefore = screen.collectionView.contentOffset
        screen.receive(.ops(watch: "w", ops: [
            .set([.key("sections"), .index(0), .key("rows"), .index(0), .key("counts"), .index(1), .key("value")], .number(2)),
        ]))
        #expect(await settle(screen) { failedButton.accessibilityLabel == "2 Failed" })
        let failedAfter = try #require(views(PluginScreenCountButton.self, id("subagents", "states.failed"), in: screen).first)
        #expect(failedAfter === failedButton)
        #expect(failedAfter.accessibilityLabel == "2 Failed")
        #expect(failedAfter.isSelected)
        #expect(screen.items(in: "subagents") == ["states", "f1"])
        #expect(screen.collectionView.contentOffset == offsetBefore)
    }

    @Test("wraps counts vertically at accessibility text sizes with >= 44 pt buttons")
    func wrapsAtAccessibilityTextSizes() async throws {
        let screen = screen()
        let window = try show(screen, category: .accessibilityExtraLarge)
        defer { hideTestWindow(window) }

        screen.receive(.value(watch: "w", value: try Self.countsFixture()))
        let ready = await settle(screen) {
            !self.views(PluginScreenCountButton.self, self.id("subagents", "states.done"), in: screen).isEmpty
        }
        #expect(ready)

        let needs = try #require(views(PluginScreenCountButton.self, id("subagents", "states.needs"), in: screen).first)
        let working = try #require(views(PluginScreenCountButton.self, id("subagents", "states.working"), in: screen).first)
        let done = try #require(views(PluginScreenCountButton.self, id("subagents", "states.done"), in: screen).first)

        let needsRect = needs.convert(needs.bounds, to: screen.collectionView)
        let workingRect = working.convert(working.bounds, to: screen.collectionView)
        let doneRect = done.convert(done.bounds, to: screen.collectionView)
        #expect(needsRect.height >= 44 && workingRect.height >= 44 && doneRect.height >= 44)
        // Wrapped vertically: each count sits below the previous one.
        #expect(needsRect.maxY <= workingRect.minY + 1)
        #expect(workingRect.maxY <= doneRect.minY + 1)
    }

    @Test("a chat locked on the device shows counts and names only: no question, step, or failure reason")
    func lockedChatRedactsDetails() async throws {
        let fingerprint = "sha256:lock-\(UUID().uuidString)"
        let sessionId = "sess-lock-1"
        let server = try #require(PairedServer(from: ServerCredentials(
            host: "counts-lock.invalid",
            port: 7749,
            token: "sk_test",
            name: "Host",
            serverFingerprint: fingerprint
        )))
        let root = makeTestAppRoot()
        root.coordinator.serverStore.replaceServersForPreview([server])
        #expect(root.navigation.chooseServer(server.id, coordinator: root.coordinator))
        ScopedLockService.shared.lock(.session(serverId: server.id, sessionId: sessionId))
        defer { ScopedLockService.shared.forgetServer(server.id) }

        let screen = screen(scope: "session:\(sessionId)", root: root)
        let window = try show(screen)
        defer { hideTestWindow(window) }

        screen.receive(.value(watch: "w", value: try Self.countsFixture()))
        #expect(await settle(screen) { !self.views(UIButton.self, self.id("subagents", "migration-plan"), in: screen).isEmpty })

        // Counts are still visible.
        let needs = try #require(views(PluginScreenCountButton.self, id("subagents", "states.needs"), in: screen).first)
        #expect(needs.accessibilityLabel == "1 Needs you")

        // Names show, but question, step, and since timing are hidden.
        let migration = try #require(views(UIButton.self, id("subagents", "migration-plan"), in: screen).first)
        let syncEngine = try #require(views(UIButton.self, id("subagents", "sync-engine"), in: screen).first)
        #expect(migration.accessibilityLabel == "migration-plan")
        #expect(migration.accessibilityValue?.isEmpty != false)
        #expect(syncEngine.accessibilityLabel == "sync-engine")
        #expect(syncEngine.accessibilityValue?.isEmpty != false)

        let allLabels = screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }
            .compactMap { $0 as? UILabel }
            .compactMap(\.text)
        #expect(!allLabels.contains { $0.contains("cache table") || $0 == "bash" })
    }

    @Test("locked chat gates card row taps, Show all page row taps, and All Sessions subagent opens, and hides menus, swipes, VoiceOver actions, details, non-item rows, previews, and tiles")
    func lockedChatGatesAllPathsAndHidesAllDetails() async throws {
        let serverId = "sha256:locked-all-\(UUID().uuidString)"
        let parentId = "sess-parent-lock"
        let subId = "\(parentId).1"
        let previewRequests = OSAllocatedUnfairLock(initialState: 0)
        let routes = TestURLProtocol.routeScope { request in
            if request.url?.path.contains("files") == true || request.url?.path.contains("contents") == true {
                previewRequests.withLock { $0 += 1 }
            }
            return try mockJSONResponse(status: 404, json: "{}", for: request)
        }
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "locked-all.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        let parent = makeTestSession(id: parentId, workspaceId: "w1", name: "Parent Chat", status: .ready)
        var subagent = makeTestSession(id: subId, workspaceId: "w1", name: "Worker Subagent", status: .ready)
        subagent.parentSessionId = parentId
        subagent.lastMessage = "Secret subagent reply"
        connection.sessionStore.upsert(parent)
        connection.sessionStore.upsert(subagent)

        let locks = ScopedLockService.shared
        let restoreLookup = locks.sessionLookup
        locks.sessionLookup = { [coordinator = root.coordinator] sId, sessId in
            coordinator.connection(for: sId)?.sessionStore.session(id: sessId)
        }
        locks.lock(.session(serverId: serverId, sessionId: parentId))
        defer {
            locks.sessionLookup = restoreLookup
            locks.forgetServer(serverId)
        }

        // Inject an isolated ScopedLockService with a real cancelling-then-succeeding authenticator
        // so taps do not depend on AppLockService.shared.
        let authOutcomes = OSAllocatedUnfairLock(initialState: [
            DeviceOwnerAuthentication.Outcome.cancelled,
            .cancelled,
            .success,
        ])
        let authPrompts = OSAllocatedUnfairLock(initialState: 0)
        let lockDefaults = try #require(UserDefaults(suiteName: "PluginScreenCountsLock-\(UUID().uuidString)"))
        let testAppLock = AppLockService(
            defaults: lockDefaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in
                authPrompts.withLock { $0 += 1 }
                return authOutcomes.withLock { list in list.isEmpty ? .cancelled : list.removeFirst() }
            },
            didTurnOn: {}
        )
        let isolatedLocks = ScopedLockService(defaults: lockDefaults, appLock: testAppLock, didLock: { _ in })
        isolatedLocks.sessionLookup = locks.sessionLookup
        isolatedLocks.lock(.session(serverId: serverId, sessionId: parentId))

        var openedRequests: [AppOpenRequest] = []
        root.opener._openRequestObserverForTesting = { req in
            openedRequests.append(req)
            return true
        }

        // 1. Row tap in the subagents card (counts row) must ask to unlock; cancel opens nothing.
        let cardScreen = screen(scope: "session:\(parentId)", page: "list", root: root)
        cardScreen.scopedLocks = isolatedLocks
        let cardWindow = try show(cardScreen)
        defer { hideTestWindow(cardWindow) }
        cardScreen.receive(.value(watch: "w", value: try Self.countsFixture()))
        let cardReady = await settle(cardScreen) {
            !self.views(UIButton.self, self.id("subagents", "migration-plan"), in: cardScreen).isEmpty
        }
        #expect(cardReady)

        let cardRowButton = try #require(views(UIButton.self, id("subagents", "migration-plan"), in: cardScreen).first)
        cardRowButton.sendActions(for: .touchUpInside)
        let promptedCard = await waitForMainActorCondition(timeout: .seconds(2)) {
            authPrompts.withLock { $0 } == 1
        }
        #expect(promptedCard, "tapping a locked card row did not invoke device authentication")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(openedRequests.isEmpty, "cancelled unlock on a locked card row still followed its link")

        // 2. Show all page row tap must ask to unlock, and hides footers, failure text, state messages,
        //    menus, swipes, VoiceOver actions, details, trailing action buttons, non-item rows, previews, and tiles.
        let richLockedPage: JSONValue = .object([
            "title": .string("Working"),
            "note": .string("Secret page note"),
            "sections": .array([
                .object([
                    "id": .string("working"),
                    "footer": .string("Secret section footer"),
                    "rows": .array([
                        .object([
                            "kind": .string("item"),
                            "id": .string("sub-1"),
                            "title": .string("Worker Subagent"),
                            "subtitle": .string("Secret running step"),
                            "link": .string("oppi://session/\(subId)"),
                            "action": .object([
                                "id": .string("stop"),
                                "title": .string("Stop"),
                                "confirm": .object([
                                    "title": .string("Secret Stop Title"),
                                    "message": .string("Secret Stop Message"),
                                    "button": .string("Stop Now"),
                                ]),
                            ]),
                            "actions": .array([
                                .object([
                                    "id": .string("archive"),
                                    "title": .string("Archive"),
                                    "symbol": .string("archivebox"),
                                    "fullSwipe": .bool(false),
                                ]),
                            ]),
                            "menu": .array([
                                .object([
                                    "id": .string("purge"),
                                    "title": .string("Secret Menu Action"),
                                    "confirm": .object([
                                        "title": .string("Secret Confirm"),
                                        "message": .string("Secret Confirm Body"),
                                        "button": .string("Purge"),
                                    ]),
                                ]),
                            ]),
                            "detail": .array([
                                .object([
                                    "kind": .string("text"),
                                    "id": .string("det-1"),
                                    "text": .string("Secret detail text"),
                                ]),
                            ]),
                        ]),
                        .object([
                            "kind": .string("item"),
                            "id": .string("detail-only"),
                            "title": .string("Detail Only Row"),
                            "detail": .array([
                                .object([
                                    "kind": .string("text"),
                                    "id": .string("det-only-1"),
                                    "text": .string("Unlocked detail text"),
                                ]),
                            ]),
                        ]),
                        .object([
                            "kind": .string("item"),
                            "id": .string("file-item"),
                            "title": .string("Spec file"),
                            "link": .string("oppi://file/workspace/w1/README.md"),
                        ]),
                        .object([
                            "kind": .string("text"),
                            "id": .string("txt-1"),
                            "text": .string("Secret body text"),
                        ]),
                        .object([
                            "kind": .string("value"),
                            "id": .string("val-1"),
                            "label": .string("Branch"),
                            "value": .string("secret-branch-name"),
                        ]),
                        .object([
                            "kind": .string("markdown"),
                            "id": .string("md-1"),
                            "markdown": .string("# Secret Markdown Heading"),
                        ]),
                        .object([
                            "kind": .string("future_unknown"),
                            "id": .string("unk-1"),
                            "fallback": .string("Secret fallback text"),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("tiles"),
                    "header": .string("Pinned"),
                    "layout": .string("tiles"),
                    "rows": .array([
                        .object([
                            "kind": .string("item"),
                            "id": .string("tile-1"),
                            "title": .string("Tiled Worker"),
                            "subtitle": .string("Secret tile subtitle"),
                            "link": .string("oppi://session/\(subId)"),
                        ]),
                        .object([
                            "kind": .string("item"),
                            "id": .string("tile-2"),
                            "title": .string("Tiled File"),
                            "subtitle": .string("Secret file tile subtitle"),
                            "link": .string("oppi://file/workspace/w1/notes.md"),
                        ]),
                    ]),
                ]),
            ]),
        ])

        let showAllScreen = screen(scope: "session:\(parentId)", page: "working", root: root)
        showAllScreen.scopedLocks = isolatedLocks
        let showAllWindow = try show(showAllScreen)
        defer { hideTestWindow(showAllWindow) }
        showAllScreen.receive(.value(watch: "w2", value: richLockedPage))
        showAllScreen.failures["working"] = "Secret failure message"
        let showAllReady = await settle(showAllScreen) {
            !self.views(UIButton.self, self.id("working", "sub-1", page: "working"), in: showAllScreen).isEmpty
        }
        #expect(showAllReady)

        // Show all page row tap must ask to unlock; cancel opens nothing.
        let showAllRowButton = try #require(views(UIButton.self, id("working", "sub-1", page: "working"), in: showAllScreen).first)
        showAllRowButton.sendActions(for: .touchUpInside)
        let promptedShowAll = await waitForMainActorCondition(timeout: .seconds(2)) {
            authPrompts.withLock { $0 } == 2
        }
        #expect(promptedShowAll, "tapping a locked Show all row did not invoke device authentication")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(openedRequests.isEmpty, "cancelled unlock on a locked Show all row still followed its link")

        // No section footers or failure rows while locked.
        let workingSection = try #require(showAllScreen.content?.sections.first { $0.id == "working" })
        #expect(showAllScreen.footer(of: workingSection) == nil, "locked chat exposed section footer")
        #expect(!showAllScreen.items(in: "working").contains { $0.contains("failure") }, "locked chat exposed failure row")

        // Page state message is also dropped while locked.
        let stateScreen = screen(scope: "session:\(parentId)", page: "empty", root: root)
        stateScreen.scopedLocks = isolatedLocks
        let stateWindow = try show(stateScreen)
        defer { hideTestWindow(stateWindow) }
        stateScreen.receive(.value(watch: "w3", value: .object([
            "title": .string("Status"),
            "state": .object([
                "kind": .string("failed"),
                "title": .string("Secret State Title"),
                "message": .string("Secret State Message"),
            ]),
            "sections": .array([]),
        ])))
        #expect(await settle(stateScreen))
        let stateTexts = stateScreen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }
            .compactMap { ($0 as? UILabel)?.text }
        #expect(!stateTexts.contains { $0.contains("Secret State Title") || $0.contains("Secret State Message") })
        #expect(stateTexts.contains("Locked"), "locked empty/failed page was blank instead of showing a Locked row")

        // No row menus, swipe actions, VoiceOver actions, trailing action button, or detail chevron.
        let subRow = try #require(showAllScreen.locate("sub-1")?.row)
        #expect(showAllScreen.rowMenu(for: "sub-1") == nil, "locked chat row exposed a context menu")
        #expect(showAllScreen.rowActions(for: "sub-1").isEmpty, "locked chat row exposed swipe actions")
        #expect(showAllScreen.trailingSwipeActions(for: "sub-1") == nil, "locked chat row exposed trailing swipe configuration")
        #expect(showAllScreen.itemAccessibilityActions(subRow, section: "working").isEmpty, "locked chat row exposed VoiceOver actions")
        #expect(views(UIButton.self, id("working", "sub-1", page: "working") + ".action", in: showAllScreen).isEmpty, "locked chat row showed trailing action button")
        #expect(views(UIButton.self, id("working", "sub-1", page: "working") + ".detail", in: showAllScreen).isEmpty, "locked chat row showed detail disclosure chevron")
        showAllScreen.toggleDetail("sub-1")
        #expect(showAllScreen.openDetail(of: subRow).isEmpty, "locked chat row allowed expanding details")

        // No tiles rendered and no preview requests fired.
        #expect(showAllScreen.tileDrawing(of: "tile-1") == nil, "locked chat rendered a tile drawing")
        #expect(showAllScreen.tileDrawing(of: "tile-2") == nil, "locked chat rendered a file tile drawing")
        #expect(showAllScreen.collectionView.visibleCells.allSatisfy { !($0 is PluginScreenTileCell) }, "locked chat mounted a tile cell")
        #expect(previewRequests.withLock { $0 } == 0, "locked chat triggered preview network fetches")

        // No secret details, notes, footers, failures, non-item rows, or tile subtitles leaked anywhere on screen.
        let leakedTexts = showAllScreen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }
            .compactMap { ($0 as? UILabel)?.text ?? ($0 as? UITextView)?.text }
        for secret in [
            "Secret page note",
            "Secret section footer",
            "Secret failure message",
            "Secret running step",
            "Secret detail text",
            "Secret body text",
            "secret-branch-name",
            "Secret Markdown Heading",
            "Secret fallback text",
            "Secret tile subtitle",
            "Secret file tile subtitle",
        ] {
            #expect(!leakedTexts.contains { $0.contains(secret) }, "locked chat leaked '\(secret)'")
        }

        // After unlocking on a tap, openItem re-fetches the unredacted row by id (so detail-only expands!).
        let detailOnlyButton = try #require(views(UIButton.self, id("working", "detail-only", page: "working"), in: showAllScreen).first)
        detailOnlyButton.sendActions(for: .touchUpInside)
        let expandedAfterUnlock = await waitForMainActorCondition(timeout: .seconds(2)) {
            showAllScreen.updatePropertiesIfNeeded()
            return showAllScreen.expanded.contains("detail-only")
        }
        #expect(expandedAfterUnlock, "after unlocking, openItem ran with the stale redacted row instead of looking up the fresh row")

        // 3. Pins & PlaceTile: a pin/tile of a locked chat or its subagent shows locked, and its file gets no preview.
        let subPinRoute = PaneRoute.session(subId)
        let subTile = PlaceTile(id: "p1", link: "oppi://session/\(subId)", title: "Worker")
        let subTilePlace = subTile.place(route: subPinRoute, preview: nil, serverID: serverId, connection: connection)
        #expect(subTilePlace.isLocked, "PlaceTile for a subagent of a locked session did not show locked")
        let previewStore = PinPreviewStore()
        let fileRoute = PaneRoute.file(.session(subId), path: "secret.txt", line: nil)
        #expect(previewStore.preview(for: fileRoute, serverId: serverId, connection: connection, checksPresence: true) == nil)
        #expect(previewRequests.withLock { $0 } == 0, "PinPreviewStore fetched a preview for a locked subagent's file")

        // 4. All Sessions: a REAL row tap on a subagent of a locked parent does not open unlocked.
        // Put only the subagent in a standalone inbox connection (parent locked) so the subagent is a direct row.
        let subOnlyServerId = "sha256:inbox-tap-\(UUID().uuidString)"
        let subOnlyRoot = try await makeTestAppRoot(readyServerId: subOnlyServerId, apiClient: client)
        let subOnlyConn = try #require(subOnlyRoot.coordinator.connection(for: subOnlyServerId))
        var standaloneSub = makeTestSession(id: "sess-locked-parent.5", workspaceId: "w1", name: "Tap Subagent", status: .ready)
        standaloneSub.parentSessionId = "sess-locked-parent"
        subOnlyConn.sessionStore.upsert(standaloneSub)
        locks.sessionLookup = { sId, sessId in
            if sId == subOnlyServerId { return subOnlyConn.sessionStore.session(id: sessId) }
            return root.coordinator.connection(for: sId)?.sessionStore.session(id: sessId)
        }
        locks.lock(.session(serverId: subOnlyServerId, sessionId: "sess-locked-parent"))
        defer { locks.forgetServer(subOnlyServerId) }

        let inbox = SessionInboxViewController(root: subOnlyRoot)
        let inboxWindow = makeSceneWindow()
        defer { hideTestWindow(inboxWindow) }
        inboxWindow.rootViewController = UINavigationController(rootViewController: inbox)
        inboxWindow.makeKeyAndVisible()
        let inboxCollection = try #require(Self.descendants(of: inbox.view).compactMap { $0 as? UICollectionView }.first)
        let subIndexPath: IndexPath? = await {
            var found: IndexPath?
            _ = await waitForMainActorCondition(timeout: .seconds(5)) {
                inboxWindow.layoutIfNeeded()
                inboxCollection.layoutIfNeeded()
                for cell in inboxCollection.visibleCells {
                    if Self.descendants(of: cell).compactMap({ ($0 as? UILabel)?.text }).contains("Tap Subagent"),
                       let path = inboxCollection.indexPath(for: cell) {
                        found = path
                        return true
                    }
                }
                return false
            }
            return found
        }()
        let tapPath = try #require(subIndexPath, "subagent row did not appear in All Sessions")
        inboxCollection.delegate?.collectionView?(inboxCollection, didSelectItemAt: tapPath)
        #expect(subOnlyRoot.navigation.workspaceStackRouteElements.isEmpty, "real row tap in All Sessions opened a subagent of a locked parent")
    }

    @Test("search matches non-open count rows, shows No results when nothing matches, and Edit disables counts and Show all")
    func countsSearchEditInertAndAllZeroEdgeCases() async throws {
        let page: JSONValue = .object([
            "title": .string("Subagents"),
            "search": .object(["prompt": .string("Filter")]),
            "edit": .object(["action": .string("reorder")]),
            "sections": .array([
                .object([
                    "id": .string("subagents"),
                    "rows": .array([.object([
                        "kind": .string("counts"),
                        "id": .string("states"),
                        "closed": .array([.string("q1")]),
                        "counts": .array([
                            .object([
                                "id": .string("needs"), "title": .string("Needs you"), "value": .number(1), "tone": .string("warning"),
                                "rows": .array([.object(["kind": .string("item"), "id": .string("q1"), "title": .string("planner")])]),
                            ]),
                            .object([
                                "id": .string("working"), "title": .string("Working"), "value": .number(5), "tone": .string("accent"),
                                "push": .string("working"),
                                "rows": .array([.object(["kind": .string("item"), "id": .string("w1"), "title": .string("hidden-worker")])]),
                            ]),
                            .object([
                                "id": .string("failed"), "title": .string("Failed"), "value": .number(1), "tone": .string("danger"),
                                "rows": .array([.object(["kind": .string("item"), "id": .string("f1"), "title": .string("broken-job")])]),
                            ]),
                            .object([
                                "id": .string("inert"), "title": .string("Inert"), "value": .number(2), "tone": .string("secondary"),
                            ]),
                        ]),
                    ])]),
                ]),
                .object([
                    "id": .string("empty-counts"),
                    "rows": .array([.object([
                        "kind": .string("counts"),
                        "id": .string("all-zero"),
                        "counts": .array([.object(["id": .string("z"), "title": .string("Done"), "value": .number(0)])]),
                    ])]),
                ]),
                .object([
                    "id": .string("pins"),
                    "reorderable": .bool(true),
                    "rows": .array([.object(["kind": .string("item"), "id": .string("p1"), "title": .string("Pin One")])]),
                ]),
            ]),
        ])

        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: page))
        #expect(await settle(screen) {
            !self.views(PluginScreenCountButton.self, self.id("subagents", "states.inert"), in: screen).isEmpty
        })

        // All-zero counts row is omitted instead of drawing an empty card cell.
        #expect(screen.items(in: "empty-counts").isEmpty)

        // Inert count button (no rows, no push) is disabled with .staticText trait; 4 counts stack on 390pt width.
        let needs = try #require(views(PluginScreenCountButton.self, id("subagents", "states.needs"), in: screen).first)
        let working = try #require(views(PluginScreenCountButton.self, id("subagents", "states.working"), in: screen).first)
        let inert = try #require(views(PluginScreenCountButton.self, id("subagents", "states.inert"), in: screen).first)
        #expect(!inert.isEnabled)
        #expect(inert.accessibilityTraits == [.staticText])
        #expect(needs.accessibilityValue == "Collapsed")
        let needsRect = needs.convert(needs.bounds, to: screen.collectionView)
        let workingRect = working.convert(working.bounds, to: screen.collectionView)
        #expect(needsRect.maxY <= workingRect.minY + 1, "4 counts on 390pt width should stack vertically")

        // Search finds a row inside a closed count ("hidden-worker").
        screen.query = "hidden-worker"
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "w1"] })

        // Search with no match hides the counts section and shows "No results".
        screen.query = "zzzz-no-match"
        #expect(await settle(screen) {
            screen.collectionView.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { ($0 as? UILabel)?.text }
                .contains { $0.contains("No results") }
        })
        screen.query = ""
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "q1"] })

        // Open Working (shows Show all), then enter Edit mode: Show all hides and count buttons disable.
        working.sendActions(for: .primaryActionTriggered)
        #expect(await settle(screen) {
            screen.items(in: "subagents") == ["states", "w1", PluginScreenViewController.showAllRow + "states"]
        })
        screen.toggleEditing()
        #expect(await settle(screen) { screen.items(in: "subagents") == ["states", "w1"] })
        let workingInEdit = try #require(views(PluginScreenCountButton.self, id("subagents", "states.working"), in: screen).first)
        #expect(!workingInEdit.isEnabled)
        screen.tapCount(try #require(screen.locate("states")?.row.counts?[0]), in: try #require(screen.locate("states")?.row))
        #expect(screen.openCounts["states"] == "working", "tapCount mutated openCounts during Edit mode")
        screen.toggleEditing()
    }

    @Test("searching with no match on a locked page shows only Locked and never No results")
    func searchingWithNoMatchOnLockedPageShowsOnlyLocked() async throws {
        let fingerprint = "sha256:lock-search-\(UUID().uuidString)"
        let sessionId = "sess-lock-search"
        let server = try #require(PairedServer(from: ServerCredentials(
            host: "lock-search.invalid",
            port: 7749,
            token: "sk_test",
            name: "Host",
            serverFingerprint: fingerprint
        )))
        let root = makeTestAppRoot()
        root.coordinator.serverStore.replaceServersForPreview([server])
        #expect(root.navigation.chooseServer(server.id, coordinator: root.coordinator))
        ScopedLockService.shared.lock(.session(serverId: server.id, sessionId: sessionId))
        defer { ScopedLockService.shared.forgetServer(server.id) }

        let page: JSONValue = .object([
            "title": .string("Subagents"),
            "search": .object(["prompt": .string("Filter")]),
            "sections": .array([
                .object([
                    "id": .string("subagents"),
                    "rows": .array([
                        .object(["kind": .string("item"), "id": .string("r1"), "title": .string("planner")]),
                    ]),
                ]),
            ]),
        ])

        let screen = screen(scope: "session:\(sessionId)", root: root)
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: page))
        #expect(await settle(screen))

        screen.query = "zzzz-no-match"
        #expect(await settle(screen) {
            screen.collectionView.visibleCells
                .flatMap { Self.descendants(of: $0) }
                .compactMap { ($0 as? UILabel)?.text }
                .contains("Locked")
        })

        #expect(screen.sections().count == 1, "locked search with no match should show only the Locked section, got \(screen.sections().map(\.id))")
        let labels = screen.collectionView.visibleCells
            .flatMap { Self.descendants(of: $0) }
            .compactMap { ($0 as? UILabel)?.text }
        #expect(labels.contains("Locked"))
        #expect(!labels.contains { $0.contains("No results") }, "locked search with no match showed both Locked and No results: \(labels)")
    }
}
