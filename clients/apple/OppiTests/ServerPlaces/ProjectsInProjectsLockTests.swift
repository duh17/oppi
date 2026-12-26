import Foundation
import Testing
import UIKit
@testable import Oppi

/// The lock of a project covers the projects inside it, at any depth. Which lies in which is the server's
/// word, kept on the device. Orchard holds Greenhouse, which holds Bench; Ledger stands beside them.
@Suite("Locks of projects in projects", .serialized)
@MainActor
struct ProjectsInProjectsLockTests {
    private static let serverId = "sha256:nested"
    private static let tree = ["global": "", "orchard": "", "greenhouse": "orchard", "bench": "greenhouse", "ledger": ""]

    @MainActor
    private final class Device {
        let defaults = testDefaults(suite: "ProjectsInProjectsLockTests-\(UUID().uuidString)")
        let appLock: AppLockService
        private(set) var asked = 0
        private(set) var cleared: [ScopedLockScope] = []
        var outcomes: [DeviceOwnerAuthentication.Outcome] = []
        var isReadable = true

        init() {
            let answer = Box()
            appLock = AppLockService(
                defaults: defaults, availability: { .available }, method: { .faceID },
                authenticator: { _, _ in await answer.device?.authenticate() ?? .failed }, didTurnOn: {}
            )
            answer.device = self
        }

        private final class Box { weak var device: Device? }

        private func authenticate() -> DeviceOwnerAuthentication.Outcome {
            asked += 1
            return outcomes.isEmpty ? .cancelled : outcomes.removeFirst()
        }

        /// The service as a start of the app makes it: from what the device kept.
        func start() -> ScopedLockService {
            ScopedLockService(
                defaults: defaults, appLock: appLock, didLock: { [weak self] in self?.cleared.append($0) },
                isProtectedDataAvailable: { [weak self] in self?.isReadable ?? true }
            )
        }
    }

    private func scope(_ project: String) -> ScopedLockScope { .workspace(serverId: Self.serverId, workspaceId: project) }
    private func project(_ id: String) -> ScopedLockTarget { .workspace(serverId: Self.serverId, workspaceId: id) }
    private func chat(in project: String) -> ScopedLockTarget {
        .session(serverId: Self.serverId, workspaceId: project, sessionId: "chat-\(project)", isIncognito: false)
    }

    private func learned(_ locks: ScopedLockService, _ changes: [String: String?] = [:]) {
        var tree = Self.tree
        for (id, parent) in changes { tree[id] = parent }
        locks.rememberProjects(serverId: Self.serverId, parents: tree)
    }

    private func closed(_ locks: ScopedLockService, among ids: [String] = ["global", "orchard", "greenhouse", "bench", "ledger"]) -> [String] {
        ids.filter { locks.isLocked(project($0)) }
    }

    // MARK: The rule

    @Test func aLockedProjectHoldsWhatIsInsideItAtAnyDepth() {
        let locks = Device().start()
        learned(locks)
        locks.lock(scope("orchard"))

        #expect(closed(locks) == ["orchard", "greenhouse", "bench"])
        for id in ["greenhouse", "bench"] {
            #expect(locks.badge(project(id)) == .locked)
            #expect(locks.isLocked(chat(in: id)))
            #expect(locks.badge(chat(in: id)) == .locked)
            #expect(locks.hidesContentOutsideApp(chat(in: id)))
            #expect(locks.isLocked(ThingHomes.lockTarget(.init(session: nil, workspace: id), on: Self.serverId, locks: locks)))
        }
        #expect(!locks.isLocked(chat(in: "ledger")))
        #expect(!locks.hidesContentOutsideApp(chat(in: "ledger")))
    }

    @Test func aLockInTheMiddleLeavesWhatIsAboveItOpen() {
        let locks = Device().start()
        learned(locks)
        locks.lock(scope("greenhouse"))
        #expect(closed(locks) == ["greenhouse", "bench"])
    }

    @Test func globalsLockHoldsItsOwnChatsAlone() {
        let locks = Device().start()
        learned(locks)
        locks.lock(scope("global"))
        #expect(closed(locks) == ["global"])
        #expect(locks.isLocked(chat(in: "global")))
        #expect(!locks.isLocked(chat(in: "bench")))
    }

    @Test func unlockForNowInsideOpensEverythingAboveItWithOneQuestionUntilOppiLeaves() async {
        let device = Device()
        device.outcomes = [.success]
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))
        locks.lock(scope("greenhouse"))

        #expect(await locks.authorize(chat(in: "bench")))
        #expect(device.asked == 1)
        #expect(closed(locks).isEmpty)
        #expect(locks.badge(project("bench")) == .none, "only what carries a lock shows it open")
        #expect(locks.badge(project("orchard")) == .unlocked)
        #expect(locks.hidesContentOutsideApp(chat(in: "bench")), "a banner outlives the unlock")

        device.appLock.appDidEnterBackground()
        device.appLock.sceneDidBecomeActive()
        #expect(closed(locks) == ["orchard", "greenhouse", "bench"])
    }

    @Test func theMenuOfAProjectLockedFromAboveNamesTheLockAndHasNoRemoveLock() throws {
        let locks = Device().start()
        learned(locks)
        let tree = PlaceTree(places: [
            .init(id: "orchard", title: "Orchard"), .init(id: "greenhouse", parent: "orchard", title: "Greenhouse"),
            .init(id: "bench", parent: "greenhouse", title: "Bench"),
        ])
        func menu(_ id: String, tree: PlaceTree? = tree) -> [[String?]] {
            ProjectLock.items(.init(serverId: Self.serverId, placeId: id), tree: tree, server: nil, locks: locks).map { [$0.title, $0.subtitle] }
        }
        locks.lock(scope("orchard"))
        #expect(menu("bench") == [["Unlock for Now", "Locked with Orchard"]])
        #expect(menu("bench", tree: nil) == [["Unlock for Now", "Locked with the project above"]])
        #expect(menu("orchard") == [["Unlock for Now", nil], ["Remove Lock", nil]])

        // A lock of its own comes off there, whatever is above.
        locks.lock(scope("greenhouse"))
        #expect(menu("greenhouse") == [["Unlock for Now", nil], ["Remove Lock", nil]])
        #expect(menu("bench") == [["Unlock for Now", "Locked with Greenhouse"]])

        locks.noteCreated(project("orchard"))
        #expect(menu("bench") == [["Lock", nil]], "open for now: it may have a lock of its own")
    }

    // MARK: Fails closed

    @Test func whichLiesInWhichIsKeptForAStartWithoutTheServer() {
        let device = Device()
        learned(device.start())
        device.start().lock(scope("orchard"))

        let locks = device.start()
        #expect(closed(locks) == ["orchard", "greenhouse", "bench"])
        #expect(!locks.isLocked(chat(in: "ledger")))
    }

    @Test func aProjectIsLockedAtOnceWhenItMovesInAndFreeOnlyWhenTheServerSaysItMovedOut() {
        let device = Device()
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))
        #expect(device.cleared == [scope("orchard")])

        learned(locks, ["ledger": "bench"])
        #expect(closed(locks) == ["orchard", "greenhouse", "bench", "ledger"])
        #expect(device.cleared.count == 2, "alerts that already name one of its chats go")
        #expect(closed(device.start()).contains("ledger"))

        // Not listed is not moved out.
        locks.rememberProjects(serverId: Self.serverId, parents: ["global": "", "orchard": ""])
        #expect(closed(locks) == ["orchard", "greenhouse", "bench", "ledger"])

        learned(locks, ["greenhouse": ""])
        #expect(closed(locks) == ["orchard"])
        #expect(locks.flags == [scope("orchard")])
        #expect(closed(device.start()) == ["orchard"])
    }

    /// The first start after an update, with the computer off: the locks are there, no place is. Each locked
    /// project may lie in the other.
    @Test func beforeTheServerSaidAnyPlaceAllIsClosedAndOneUnlockOpensIt() async {
        let device = Device()
        device.outcomes = [.cancelled, .success]
        let locks = device.start()
        locks.serverHasPlaces = { $0 == Self.serverId }
        locks.lock(scope("orchard"))
        locks.lock(scope("ledger"))
        let all = ["global", "orchard", "greenhouse", "bench", "ledger"]
        #expect(closed(locks) == all)

        // A wrong face, or Cancel.
        #expect(await !locks.authorize(project("orchard")))
        #expect(device.asked == 1 && closed(locks) == all)

        #expect(await locks.authorize(project("orchard")))
        #expect(device.asked == 2 && closed(locks).isEmpty)
        #expect(!locks.isLocked(chat(in: "global")))
        #expect(locks.hidesContentOutsideApp(chat(in: "global")), "an alert outlives the unlock")

        device.appLock.appDidEnterBackground()
        #expect(closed(locks) == all)
        learned(locks)
        #expect(closed(locks) == all.filter { $0 != "global" })
    }

    @Test func aProjectWithoutAKnownPlaceIsLockedUntilTheServerPlacesItOrItsOwnerOpensIt() async {
        let device = Device()
        device.outcomes = [.cancelled, .success]
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))

        // One made since, and one whose parent nobody placed.
        #expect(locks.isLocked(chat(in: "new")))
        #expect(await !locks.authorize(chat(in: "new")))
        #expect(locks.isLocked(chat(in: "new")) && locks.isLocked(project("orchard")))
        #expect(await locks.authorize(chat(in: "new")))
        #expect(device.asked == 2 && !locks.isLocked(chat(in: "new")))
        #expect(!locks.isLocked(project("orchard")), "it may lie in there, so that opens with it")
        device.appLock.appDidEnterBackground()
        learned(locks, ["shed": "elsewhere"])
        #expect(locks.isLocked(project("shed")))
        // Only a lock that is closed may hide it.
        locks.noteCreated(project("orchard"))
        #expect(!locks.isLocked(project("shed")))
        #expect(locks.hidesContentOutsideApp(project("shed")))
        device.appLock.appDidEnterBackground()
        #expect(locks.isLocked(project("shed")))
        locks.noteCreated(.server(Self.serverId))
        #expect(!locks.isLocked(project("shed")), "an open server opens all of it")
        // Nothing is locked: nothing holds it.
        #expect(!device.start().isLocked(.workspace(serverId: "sha256:other", workspaceId: "new")))
    }

    /// It has no row any more, so nothing takes its lock off: what it closes must still open.
    @Test func whatALockedProjectTheServerNoLongerListsClosesStillOpensForItsOwner() async {
        let device = Device()
        device.outcomes = [.success, .success, .success]
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))
        learned(locks, ["orchard": nil, "greenhouse": nil, "bench": nil])

        let thing = ThingHomes.lockTarget(.init(session: nil, workspace: nil), on: Self.serverId, locks: locks)
        for (count, target) in [thing, chat(in: "new"), chat(in: "bench")].enumerated() {
            #expect(locks.isLocked(target))
            #expect(await locks.authorize(target))
            #expect(device.asked == count + 1 && !locks.isLocked(target))
            device.appLock.appDidEnterBackground()
        }
        #expect(!locks.isLocked(chat(in: "ledger")))
    }

    @Test func aServerWithoutProjectsInProjectsKeepsItsLocksAsTheyWere() async {
        let device = Device()
        let locks = device.start()
        locks.lock(scope("orchard"))
        #expect(closed(locks) == ["orchard"])
        #expect(await locks.authorize(chat(in: "greenhouse")))
        #expect(device.asked == 0 && locks.openProjects.isEmpty)
    }

    /// A thing in a project the server keeps from this device: in the Archive, or without a role there.
    @Test func aThingInAProjectTheServerDoesNotListIsClosedWhileALockedOneMayHoldIt() async {
        let device = Device()
        device.outcomes = [.cancelled, .success]
        let locks = device.start()
        learned(locks)
        let thing = ThingHomes.lockTarget(.init(session: nil, workspace: nil), on: Self.serverId, locks: locks)
        #expect(!locks.isLocked(thing))
        locks.lock(scope("orchard"))
        #expect(locks.isLocked(thing))
        #expect(await !locks.authorize(thing))
        let inChat = ThingHomes.lockTarget(.init(session: "s", workspace: nil), on: Self.serverId, locks: locks)
        #expect(device.asked == 1 && locks.isLocked(thing) && locks.isLocked(inChat))
        #expect(await locks.authorize(thing))
        #expect(device.asked == 2 && !locks.isLocked(thing) && !locks.isLocked(inChat))
    }

    @Test func aFileOfTheComputerNamesNoProjectAndStaysWithTheServersLock() {
        let locks = Device().start()
        learned(locks)
        locks.lock(scope("orchard"))
        #expect(!locks.isLocked(project("")))
    }

    @Test func aLockedProjectThatIsGoneLeavesWhatWasInsideItLocked() async {
        let device = Device()
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))

        // It went with everything in it.
        learned(locks, ["orchard": nil, "greenhouse": nil, "bench": nil])
        #expect(closed(locks) == ["orchard", "greenhouse", "bench"])

        // What stands elsewhere now without a word of a move gets a lock of its own, and what is in it is held by that.
        learned(locks, ["orchard": nil, "greenhouse": ""])
        #expect(closed(locks) == ["orchard", "greenhouse", "bench"])
        #expect(locks.flags == [scope("orchard"), scope("greenhouse")])
        #expect(closed(device.start()) == ["orchard", "greenhouse", "bench"])

        // Once: the person takes it off for good.
        device.outcomes = [.success]
        #expect(await locks.removeLock(scope("greenhouse")))
        learned(locks, ["orchard": nil, "greenhouse": "", "bench": "ledger"])
        #expect(closed(locks) == ["orchard"])
    }

    @Test func anOpenOneStaysOpenForNowWhenTheLockedProjectAboveItGoes() {
        let device = Device()
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))
        locks.noteCreated(project("orchard"))
        learned(locks, ["orchard": nil, "greenhouse": ""])
        #expect(locks.access(project("bench")) == .unlocked)
        device.appLock.appDidEnterBackground()
        #expect(locks.isLocked(project("bench")))
    }

    @Test func whatTheServerSaidBeforeTheDeviceCouldBeReadJoinsWhatItKept() {
        let device = Device()
        do {
            let before = device.start()
            learned(before)
            before.lock(scope("orchard"))
        }
        let kept = device.defaults.dictionaryRepresentation().filter { $0.key.contains("scopedLock") }
        kept.keys.forEach(device.defaults.removeObject(forKey:))
        device.isReadable = false
        let locks = device.start()
        locks.rememberProjects(serverId: Self.serverId, parents: ["orchard": "", "ledger": "orchard"])
        kept.forEach { device.defaults.set($0.value, forKey: $0.key) }
        device.isReadable = true
        locks.refreshStoredFlagsAfterProtectedData()

        #expect(closed(locks) == ["orchard", "greenhouse", "bench", "ledger"])
        #expect(closed(device.start()) == ["orchard", "greenhouse", "bench", "ledger"])
    }

    @Test func aRemovedServersProjectsAreForgotten() throws {
        let device = Device()
        let locks = device.start()
        learned(locks)
        locks.lock(scope("orchard"))
        locks.forgetServer(Self.serverId)
        #expect(locks.flags.isEmpty)
        locks.lock(scope("orchard"))
        #expect(closed(locks) == ["orchard"], "a server paired anew says it anew")
    }

    // MARK: Alerts and the Live Activity's line

    @Test func theExtensionsHideWhatIsInsideAndWhatTheyCannotPlace() throws {
        let locks = Device().start()
        learned(locks)
        locks.lock(scope("orchard"))
        #expect(locks.openProjects == [Self.serverId: ["global", "ledger"]])

        let snapshot = PushRedactionSnapshot(
            appLockEnabled: false, lockedScopes: [.init(serverId: Self.serverId, workspaceId: "orchard", sessionId: nil)],
            openProjects: locks.openProjects
        )
        func hides(_ project: String?, on server: String = Self.serverId) -> Bool {
            snapshot.redacts(serverId: server, workspaceId: project, sessionId: "chat", parentSessionIds: [])
        }
        #expect(hides("orchard") && hides("greenhouse") && hides("bench"))
        #expect(hides("new") && hides(nil))
        #expect(!hides("ledger") && !hides("global"))
        #expect(!hides("bench", on: "sha256:other"))
        // One an older app wrote, which knew of no project inside another.
        let old = try JSONDecoder().decode(PushRedactionSnapshot.self, from: Data(
            #"{"appLockEnabled":false,"lockedScopes":[{"serverId":"\#(Self.serverId)","workspaceId":"orchard"},{"serverId":"sha256:other","sessionId":"s"}]}"#.utf8
        ))
        #expect(old.redacts(serverId: Self.serverId, workspaceId: "bench", sessionId: "chat", parentSessionIds: []))
        #expect(!old.redacts(serverId: "sha256:other", workspaceId: "bench", sessionId: "chat", parentSessionIds: []))
    }

    /// A start before the server said anything: only the stored list tells that it has projects.
    @Test(arguments: [true, false])
    func theStoredSessionsOfAStartHideAlertsOfAServerWithProjects(hasProjects: Bool) async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "nested-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = TimelineCache(rootURL: base)
        var session = makeTestSession(id: "chat", workspaceId: "bench")
        if hasProjects { session.standing = SessionStanding(mark: nil) }
        await cache.saveSessionList([session], serverId: Self.serverId)

        let connection = ServerConnection()
        await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: Self.serverId))
        // As before the first answer.
        connection.serverCapabilities = nil
        let locks = Device().start()
        connection.scopedLocks = locks
        locks.serverHasPlaces = { [weak connection] _ in connection?.hasPlaces == true }
        locks.lock(scope("orchard"))
        let open = { PushSharedStore.loadRedactionSnapshot().openProjects?[Self.serverId] }
        #expect(open() == nil, "nobody knows yet what the server has")

        let cached = try #require(await cache.loadSessionList(serverId: Self.serverId))
        // Nothing else runs on the main actor before the snapshot is read.
        connection.applyCachedSessions(cached, serverId: Self.serverId)
        #expect(connection.hasPlaces == hasProjects)
        #expect(open() == (hasProjects ? [] : nil), "none is known to be open; an Oppi server has no such list")
    }

    // MARK: From the server's tree

    private static let page = #"{"title":"Bench","sections":[{"id":"sessions","rows":[{"kind":"session","id":"s","title":"Seedlings","at":2000,"place":"bench"}]}]}"#
    private static func places(_ parents: [(id: String, parent: String?)]) -> String {
        let rows = parents.map { #"{"id":"\#($0.id)","title":"\#($0.id.capitalized)"\#($0.parent.map { #","parent":"\#($0)""# } ?? "")}"# }
        return #"{"places":[\#(rows.joined(separator: ","))]}"#
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    @Test func theTreeIsFollowedWhileAProjectIsLockedWithNoScreenOfIt() async throws {
        let connection = ServerConnection()
        await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places([("orchard", nil), ("ledger", nil)]))
        let device = Device()
        device.outcomes = [.success]
        let locks = device.start()
        connection.scopedLocks = locks
        locks.serverHasPlaces = { [weak connection] _ in connection?.hasPlaces == true }
        locks.followLockedProjects = { [weak connection] _ in connection?.followLockedProjects() }

        connection.followLockedProjects()
        #expect(connection.lockedPlaceTree == nil, "nothing is locked: nobody follows it")

        locks.lock(scope("orchard"))
        #expect(locks.isLocked(project("ledger")), "not said yet")
        #expect(await eventually { !locks.isLocked(project("ledger")) })
        #expect(connection.heldPlaceTree === connection.lockedPlaceTree)

        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places([("orchard", nil), ("ledger", "orchard")]))
        #expect(await eventually { locks.isLocked(chat(in: "ledger")) })
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places([("orchard", nil), ("ledger", nil)]))
        #expect(await eventually { !locks.isLocked(chat(in: "ledger")) })

        #expect(await locks.removeLock(scope("orchard")))
        #expect(connection.lockedPlaceTree == nil, "the last lock is off")
    }

    @Test func anOpenPageInsideIsCoveredWhenTheProjectAboveIsLockedAndSoAreItsChatThingFolderAndRow() async throws {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places([("orchard", nil), ("greenhouse", "orchard"), ("bench", "greenhouse")]))
        try places.set(ServerPlaces.placeEntry, "bench", Self.page)
        let locks = ScopedLockService.shared
        // What a run that was ended left on this simulator.
        locks.forgetServer(Self.serverId)
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(Self.serverId)
        }
        let bench = ServerPlaceNavTarget(serverId: Self.serverId, placeId: "bench")
        let screen = ServerPlaceViewController(target: bench, root: root)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        #expect(await eventually { screen.content is PluginScreenViewController && connection.heldPlaceTree?.value != nil })

        locks.lock(scope("orchard"))
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(screen.navigationItem.titleView?.accessibilityValue == "Locked")
        let menu = (screen.navigationItem.titleView as? UIButton)?.menu?.children.compactMap { $0 as? UIMenu }.last
        let item = try #require(menu?.children.first as? UIAction)
        #expect(menu?.children.count == 1 && item.title == "Unlock for Now" && item.subtitle == "Locked with Orchard")

        for route: PaneRoute in [.sessions(workspace: "bench"), .files(workspace: "bench", path: nil), .git(workspace: "bench", worktree: nil)] {
            let entry = PaneStackEntry(serverId: Self.serverId, route: route)
            #expect(locks.isLocked(PaneEntries.lockTarget(entry)))
        }
        #expect(await !IntentGate.passes(project("bench")), "Siri and Shortcuts send nothing")

        locks.noteCreated(project("orchard"))
        #expect(await eventually { screen.content is PluginScreenViewController })
    }

    private enum IntentGate {
        @MainActor static func passes(_ target: ScopedLockTarget) async -> Bool {
            struct NotForward: Error {}
            return await AppLockIntentGate.authorizeScope(target, isActive: { false }, continueInForeground: { throw NotForward() }, waitUntilActive: {})
        }
    }
}
