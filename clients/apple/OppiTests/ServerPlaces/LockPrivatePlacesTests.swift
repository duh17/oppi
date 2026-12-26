import Foundation
import Testing
import UIKit
@testable import Oppi

/// "Lock Private Projects": while it is on for a server, each place that server says is Private counts as locked
/// here, as if by hand. Orchard holds Greenhouse; Ledger stands beside them.
@Suite("Lock Private projects", .serialized)
@MainActor
struct LockPrivatePlacesTests {
    private static let serverId = "sha256:private"
    private static let tree = ["global": "", "orchard": "", "greenhouse": "orchard", "ledger": ""]
    private static let all = ["global", "orchard", "greenhouse", "ledger"]

    @MainActor
    private final class Device {
        let defaults = testDefaults(suite: "LockPrivatePlacesTests-\(UUID().uuidString)")
        let appLock: AppLockService
        private(set) var asked = 0
        private(set) var cleared: [ScopedLockScope] = []
        var outcomes: [DeviceOwnerAuthentication.Outcome] = []

        init(_ outcomes: [DeviceOwnerAuthentication.Outcome] = []) {
            self.outcomes = outcomes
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
                isProtectedDataAvailable: { true }
            )
        }
    }

    private func scope(_ project: String) -> ScopedLockScope { .workspace(serverId: Self.serverId, workspaceId: project) }
    private func project(_ id: String) -> ScopedLockTarget { .workspace(serverId: Self.serverId, workspaceId: id) }
    private func chat(in project: String) -> ScopedLockTarget {
        .session(serverId: Self.serverId, workspaceId: project, sessionId: "chat-\(project)", isIncognito: false)
    }

    /// The server's list, `isPrivate` of each place it says it of.
    private func said(_ locks: ScopedLockService, _ isPrivate: [String: Bool], tree: [String: String] = tree) {
        locks.rememberProjects(serverId: Self.serverId, parents: tree, isPrivate: isPrivate)
    }

    private func closed(_ locks: ScopedLockService) -> [String] { Self.all.filter { locks.isLocked(project($0)) } }

    // MARK: The switch

    @Test func offAtFirstOnWithoutAQuestionAndOffAgainOnlyByItsOwner() async {
        let device = Device([.cancelled, .success])
        let locks = device.start()
        #expect(!locks.saysPrivate(Self.serverId))
        said(locks, ["orchard": true, "greenhouse": false, "ledger": false])
        #expect(locks.saysPrivate(Self.serverId) && !locks.locksPrivate(on: Self.serverId))
        #expect(closed(locks).isEmpty && locks.openProjects.isEmpty)

        locks.lockPrivate(on: Self.serverId)
        #expect(device.asked == 0 && locks.locksPrivate(on: Self.serverId))
        #expect(closed(locks) == ["orchard", "greenhouse"])
        #expect(locks.isLocked(chat(in: "greenhouse")) && locks.badge(project("orchard")) == .locked)
        #expect(locks.flags.isEmpty && !locks.isFlagged(scope("orchard")), "no lock set by hand")
        #expect(device.cleared == [scope("orchard")], "alerts that name one of its chats go")
        #expect(locks.openProjects == [Self.serverId: ["global", "ledger"]])

        await locks.stopLockingPrivate(on: Self.serverId)
        #expect(device.asked == 1 && closed(locks) == ["orchard", "greenhouse"], "He cancelled")
        await locks.stopLockingPrivate(on: Self.serverId)
        #expect(device.asked == 2 && closed(locks).isEmpty && !locks.locksPrivate(on: Self.serverId))
        #expect(closed(device.start()).isEmpty)
    }

    @Test func itHoldsForItsServerAloneAndGoesWithIt() {
        let device = Device()
        let locks = device.start()
        said(locks, ["orchard": true])
        locks.rememberProjects(serverId: "sha256:other", parents: ["orchard": ""], isPrivate: ["orchard": true])
        locks.lockPrivate(on: Self.serverId)
        #expect(!locks.isLocked(.workspace(serverId: "sha256:other", workspaceId: "orchard")))
        locks.forgetServer(Self.serverId)
        said(locks, ["orchard": true])
        #expect(closed(locks).isEmpty && !locks.locksPrivate(on: Self.serverId))
    }

    // MARK: Only the server's own list

    @Test func whichArePrivateIsKeptForAStartWithoutTheServer() {
        let device = Device()
        do {
            let locks = device.start()
            said(locks, ["orchard": true])
            locks.lockPrivate(on: Self.serverId)
        }
        let locks = device.start()
        #expect(locks.locksPrivate(on: Self.serverId))
        #expect(closed(locks) == ["orchard", "greenhouse"])
        #expect(locks.hidesContentOutsideApp(chat(in: "greenhouse")))
    }

    @Test func aProjectMadePrivateIsLockedAtOnceAndFreeOnceTheServerSaysSo() {
        let device = Device()
        let locks = device.start()
        said(locks, ["orchard": false, "ledger": false])
        locks.lockPrivate(on: Self.serverId)
        #expect(closed(locks).isEmpty && device.cleared.isEmpty)

        said(locks, ["orchard": false, "ledger": true])
        #expect(closed(locks) == ["ledger"] && device.cleared == [scope("ledger")])
        #expect(closed(device.start()) == ["ledger"])

        // Open for now, then made public and Private again: closed again.
        locks.noteCreated(project("ledger"))
        #expect(closed(locks).isEmpty)
        said(locks, ["ledger": false])
        #expect(locks.access(project("ledger")) == .none)
        said(locks, ["ledger": true])
        #expect(closed(locks) == ["ledger"])
        said(locks, ["ledger": false])
        #expect(closed(device.start()).isEmpty)
    }

    /// An older plugin says it of none, an archived place's row leaves it out, and a list can be cut short.
    @Test func whatTheServerDoesNotSayLeavesTheMarkWhereItWas() {
        let device = Device()
        let locks = device.start()
        said(locks, ["orchard": true, "ledger": true])
        locks.lockPrivate(on: Self.serverId)
        said(locks, [:])
        #expect(closed(locks) == ["orchard", "greenhouse", "ledger"])
        said(locks, ["greenhouse": false], tree: ["global": "", "greenhouse": "orchard"])
        #expect(closed(locks) == ["orchard", "greenhouse", "ledger"])
        #expect(closed(device.start()) == ["orchard", "greenhouse", "ledger"])
        said(locks, ["orchard": false])
        #expect(closed(locks) == ["ledger"])
    }

    // MARK: Beside a lock set by hand

    @Test func aLockSetByHandStaysItsOwn() async {
        let device = Device([.success, .success, .success])
        let locks = device.start()
        said(locks, ["orchard": true])
        locks.lockPrivate(on: Self.serverId)
        #expect(await locks.authorize(chat(in: "greenhouse")))
        #expect(closed(locks).isEmpty)
        // Open for now as a Private one, it closes at once as any other.
        locks.lock(scope("orchard"))
        #expect(closed(locks) == ["orchard", "greenhouse"])
        #expect(locks.flags == [scope("orchard")])

        await locks.stopLockingPrivate(on: Self.serverId)
        #expect(closed(locks) == ["orchard", "greenhouse"], "his own lock stays")
        locks.lockPrivate(on: Self.serverId)
        #expect(await locks.removeLock(scope("orchard")))
        #expect(locks.flags.isEmpty && closed(locks) == ["orchard", "greenhouse"], "and so does what the server says")
        #expect(device.asked == 3)
    }

    /// Greenhouse is Private and lies in a project locked by hand, which goes while Greenhouse stands outside it.
    /// The lock it then gets is a lock by hand, so neither its server nor the switch takes it off.
    @Test(arguments: [true, false])
    func theLockAPrivateProjectGetsFromALockedOneThatIsGoneIsItsOwn(isMadePublic: Bool) async {
        let device = Device([.success])
        let locks = device.start()
        said(locks, ["greenhouse": true])
        locks.lockPrivate(on: Self.serverId)
        locks.lock(scope("orchard"))
        let left = ["global": "", "greenhouse": "", "ledger": ""]
        said(locks, ["greenhouse": true], tree: left)
        #expect(locks.flags == [scope("orchard"), scope("greenhouse")])

        if isMadePublic {
            said(locks, ["greenhouse": false], tree: left)
        } else {
            await locks.stopLockingPrivate(on: Self.serverId)
        }
        #expect(!locks.isLockedAsPrivate(scope("greenhouse")))
        #expect(locks.isLocked(project("greenhouse")) && locks.isLocked(chat(in: "greenhouse")))
        #expect(device.start().isLocked(project("greenhouse")))
    }

    // MARK: Alerts

    /// The first Private project may be made while Oppi is closed: its alerts come before its list.
    @Test func withTheSwitchOnAlertsHideAProjectTheListHasNotNamedYet() {
        let locks = Device().start()
        said(locks, ["orchard": false, "ledger": false])
        func alerts() -> PushRedactionSnapshot { PushSharedStore.loadRedactionSnapshot() }
        locks.lockPrivate(on: Self.serverId)
        #expect(locks.openProjects == [Self.serverId: Set(Self.all)])
        #expect(alerts().openProjects?[Self.serverId] == Set(Self.all))
        // Named and not Private, it is open there too.
        said(locks, ["new": false], tree: Self.tree.merging(["new": ""]) { $1 })
        #expect(alerts().openProjects?[Self.serverId]?.contains("new") == true)
        said(locks, ["new": true])
        #expect(alerts().openProjects?[Self.serverId] == Set(Self.all))
        #expect(alerts().lockedScopes.contains(.init(serverId: Self.serverId, workspaceId: "new", sessionId: nil)))

        locks.forgetServer(Self.serverId)
        #expect(alerts().openProjects?[Self.serverId] == nil)
        #expect(!alerts().lockedScopes.contains { $0.serverId == Self.serverId }, "a removed server leaves nothing there")
    }

    @Test func theMenuSaysWhyAndOffersNoRemoveLock() {
        let locks = Device().start()
        said(locks, ["orchard": true])
        let tree = PlaceTree(places: [.init(id: "orchard", title: "Orchard"), .init(id: "greenhouse", parent: "orchard", title: "Greenhouse")])
        func menu(_ id: String) -> [[String?]] {
            ProjectLock.items(.init(serverId: Self.serverId, placeId: id), tree: tree, server: "Home", locks: locks).map { [$0.title, $0.subtitle] }
        }
        #expect(menu("orchard") == [["Lock", nil]])
        locks.lockPrivate(on: Self.serverId)
        #expect(menu("orchard") == [["Unlock for Now", "Locked: Private in Home"]])
        #expect(menu("greenhouse") == [["Unlock for Now", "Locked with Orchard"]])
        locks.lock(scope("orchard"))
        #expect(menu("orchard") == [["Unlock for Now", "Locked: Private in Home"], ["Remove Lock", nil]])
    }

    // MARK: From the server's list to the screens

    private static func places(_ isPrivate: Bool?) -> String {
        let mark = isPrivate.map { #","private":\#($0)"# } ?? ""
        return #"{"places":[{"id":"global","title":"Global","symbol":"globe"},{"id":"orchard","title":"Orchard"\#(mark)}]}"#
    }

    private static let page = #"{"title":"Orchard","sections":[{"id":"sessions","rows":[{"kind":"session","id":"s","title":"Grafts","at":2000,"place":"orchard"}]}]}"#

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    @Test func theListIsFollowedWithNothingLockedYetAndAnOpenPageCloses() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { try mockJSONResponse(status: 404, json: "{}", for: $0) })
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places(nil))
        try places.set(ServerPlaces.placeEntry, "orchard", Self.page)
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
        let server = try #require(root.coordinator.serverStore.server(for: Self.serverId))
        let settings = ServerSettingsViewController(server: server, root: root)
        #expect(!settings.sections().flatMap(\.items).contains(.lockPrivate), "a server that does not say has no such switch")
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "orchard"), root: root)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        #expect(await eventually { screen.content is PluginScreenViewController && connection.heldPlaceTree?.value != nil })

        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places(false))
        #expect(await eventually { locks.saysPrivate(Self.serverId) })
        #expect(settings.sections().flatMap(\.items).contains(.lockPrivate))
        locks.lockPrivate(on: Self.serverId)
        connection.followLockedProjects()
        #expect(connection.lockedPlaceTree != nil, "what is made Private next is to be locked at once")

        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places(true))
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        let menu = (screen.navigationItem.titleView as? UIButton)?.menu?.children.compactMap { $0 as? UIMenu }.last
        #expect((menu?.children.first as? UIAction)?.subtitle == "Locked: Private in \(server.name)")
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.places(false))
        #expect(await eventually { screen.content is PluginScreenViewController })
    }
}
