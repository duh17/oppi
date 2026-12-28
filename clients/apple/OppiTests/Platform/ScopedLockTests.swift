import Foundation
import Testing
import UIKit
import UserNotifications
@testable import Oppi

// MARK: - Rules

@Suite("Scoped lock rules")
struct ScopedLockPolicyTests {
    private let server = ScopedLockTarget.server("srv")
    private let workspace = ScopedLockTarget.workspace(serverId: "srv", workspaceId: "w1")
    private let session = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "s1", isIncognito: false)
    private let otherServerSession = ScopedLockTarget.session(
        serverId: "other", workspaceId: "w1", sessionId: "s1", isIncognito: false
    )

    private func policy(
        _ flags: Set<ScopedLockScope>,
        unlocks: [ScopedLockScope: Int] = [:],
        generation: Int = 3,
        appLockEnabled: Bool = false
    ) -> ScopedLockPolicy {
        ScopedLockPolicy(flags: flags, unlocks: unlocks, generation: generation, appLockEnabled: appLockEnabled)
    }

    @Test func nothingFlaggedIsNeverGated() {
        let rules = policy([])
        for target in [server, workspace, session] {
            #expect(rules.access(target) == .none)
            #expect(rules.badge(target) == .none)
            #expect(!rules.hidesContentOutsideApp(target))
        }
    }

    @Test func aLockedServerGatesEverythingUnderItAndOnlyThatServer() {
        let rules = policy([.server(serverId: "srv")])

        #expect(rules.access(server) == .locked)
        #expect(rules.access(workspace) == .locked)
        #expect(rules.access(session) == .locked)
        #expect(rules.access(otherServerSession) == .none, "flags are keyed by server identity")
    }

    @Test func aLockedWorkspaceGatesItsSessionsButNotItsServer() {
        let rules = policy([.workspace(serverId: "srv", workspaceId: "w1")])

        #expect(rules.access(server) == .none)
        #expect(rules.access(workspace) == .locked)
        #expect(rules.access(session) == .locked)
        #expect(rules.access(.session(serverId: "srv", workspaceId: "w2", sessionId: "s2", isIncognito: false)) == .none)
    }

    @Test func unlockingAParentCoversLockedChildren() {
        let flags: Set<ScopedLockScope> = [
            .server(serverId: "srv"),
            .workspace(serverId: "srv", workspaceId: "w1"),
            .session(serverId: "srv", sessionId: "s1"),
        ]
        let serverUnlocked = policy(flags, unlocks: [.server(serverId: "srv"): 3])

        #expect(serverUnlocked.access(workspace) == .unlocked)
        #expect(serverUnlocked.access(session) == .unlocked)
    }

    @Test func unlockingAChildDoesNotOpenALockedParent() {
        var rules = policy([.server(serverId: "srv"), .session(serverId: "srv", sessionId: "s1")])
        rules.unlocks[.session(serverId: "srv", sessionId: "s1")] = 3

        #expect(rules.access(session) == .locked, "the server lock still applies")
        #expect(rules.access(server) == .locked)
    }

    @Test func authenticatingForATargetUnlocksEveryGatedScopeOnItsPath() {
        var rules = policy([.workspace(serverId: "srv", workspaceId: "w1"), .session(serverId: "srv", sessionId: "s1")])

        rules.recordUnlock(session, generation: 3)

        #expect(rules.access(session) == .unlocked)
        #expect(rules.access(workspace) == .unlocked)
        // Siblings in the unlocked workspace open too; the server was never locked.
        #expect(rules.access(.session(serverId: "srv", workspaceId: "w1", sessionId: "s9", isIncognito: false)) == .unlocked)
    }

    @Test func anUnlockFromAnEarlierGenerationNoLongerCounts() {
        let rules = policy([.session(serverId: "srv", sessionId: "s1")], unlocks: [.session(serverId: "srv", sessionId: "s1"): 2])

        #expect(rules.access(session) == .locked)
    }

    @Test func incognitoIsGatedOnlyWhileAppLockIsOn() {
        let incognito = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "s1", isIncognito: true)

        #expect(policy([], appLockEnabled: true).access(incognito) == .locked)
        #expect(policy([], appLockEnabled: true).badge(incognito) == .locked)
        #expect(policy([], appLockEnabled: false).access(incognito) == .none)
        #expect(policy([], unlocks: [incognito.scope: 3], appLockEnabled: true).access(incognito) == .unlocked)
    }

    @Test func badgesShowLockedOnEveryHiddenItemAndUnlockedOnlyOnTheItemThatCarriesTheLock() {
        let locked = policy([.workspace(serverId: "srv", workspaceId: "w1")])
        #expect(locked.badge(workspace) == .locked)
        #expect(locked.badge(session) == .locked, "a session hidden by its workspace shows the lock")

        let unlocked = policy([.workspace(serverId: "srv", workspaceId: "w1")], unlocks: [.workspace(serverId: "srv", workspaceId: "w1"): 3])
        #expect(unlocked.badge(workspace) == .unlocked)
        #expect(unlocked.badge(session) == .none, "an unlocked workspace does not badge every session")
    }

    @Test func notificationsAndLiveActivitiesHideTextForAnythingGatedEvenWhileUnlocked() {
        let rules = policy([.workspace(serverId: "srv", workspaceId: "w1")], unlocks: [.workspace(serverId: "srv", workspaceId: "w1"): 3])

        #expect(rules.access(session) == .unlocked)
        #expect(rules.hidesContentOutsideApp(session), "a banner outlives the unlock")
        #expect(!rules.hidesContentOutsideApp(server))
    }

    @Test func removingAServerForgetsItsFlagsAndUnlocksOnly() {
        var rules = policy(
            [.server(serverId: "srv"), .workspace(serverId: "srv", workspaceId: "w1"), .session(serverId: "other", sessionId: "s1")],
            unlocks: [.server(serverId: "srv"): 3]
        )

        rules.forgetServer("srv")

        #expect(rules.flags == [.session(serverId: "other", sessionId: "s1")])
        #expect(rules.unlocks.isEmpty)
    }
}

// MARK: - Service

@MainActor
@Suite("Scoped lock service")
struct ScopedLockServiceTests {
    private let session = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "s1", isIncognito: false)

    @Test func cancelledAuthenticationKeepsTheTargetLocked() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.cancelled])
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))

        #expect(await !harness.locks.authorize(session))
        #expect(harness.locks.isLocked(session))
        #expect(harness.prompts == 1)
    }

    @Test func anUnavailableDeviceStillOpensAScopeWithAppLockOff() async {
        // App Lock off: there is nothing to unlock, so the documented
        // no-passcode behaviour stands and the scope opens.
        let harness = ScopedHarness(appLock: .off, outcomes: [.unavailable])
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))

        #expect(await harness.locks.authorize(session))
        #expect(harness.locks.access(session) == .unlocked)
        #expect(harness.prompts == 1)
    }

    @Test func withAppLockOnADeviceThatCannotAuthenticateOpensNoScopeEvenWhileOppiIsUnlocked() async {
        // App Lock on and Oppi unlocked, then the passcode is removed in iOS
        // Settings: the app itself is not awaiting unlock, but a scope still
        // does not open without authentication.
        let harness = ScopedHarness(appLock: .fiveMinutes, outcomes: [.success, .unavailable, .unavailable])
        #expect(await harness.appLock.unlock())
        #expect(!harness.appLock.isLocked)
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))

        #expect(await !harness.locks.authorize(session))
        #expect(harness.locks.isLocked(session))
        #expect(!harness.appLock.isAvailable)
        // Turning the lock off asks the same gate, so it refuses too.
        #expect(await !harness.locks.removeLock(.session(serverId: "srv", sessionId: "s1")))
        #expect(harness.locks.isFlagged(.session(serverId: "srv", sessionId: "s1")))
        #expect(harness.prompts == 3)
    }

    @Test func scopedLocksAskEvenWithAppLockOffAndLastUntilOppiLeavesTheForeground() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))

        #expect(await harness.locks.authorize(session))
        #expect(harness.locks.access(session) == .unlocked)
        #expect(await harness.locks.authorize(session), "no second prompt in the same generation")
        #expect(harness.prompts == 1)

        harness.appLock.appDidEnterBackground()
        harness.appLock.sceneDidBecomeActive()

        #expect(harness.locks.isLocked(session))
    }

    @Test func scopedUnlocksEndWhenTheAppLocks() async {
        let harness = ScopedHarness(appLock: .immediately, outcomes: [.success, .success])
        #expect(await harness.appLock.unlock())
        harness.locks.lock(.workspace(serverId: "srv", workspaceId: "w1"))
        #expect(await harness.locks.authorize(session))
        #expect(harness.locks.access(session) == .unlocked)

        harness.appLock.appDidEnterBackground()

        #expect(harness.appLock.isLocked)
        #expect(harness.locks.isLocked(session))
        // Never prompts behind the App Lock cover.
        #expect(await !harness.locks.authorize(session))
        #expect(harness.prompts == 2)
    }

    @Test func whatASessionThisDeviceCannotPlaceSaysCountsAsLockedWhileALockMayHoldIt() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success, .success, .success])
        let locks = harness.locks
        func unplaced(_ id: String, in surface: String = "inbox") -> ScopedLockTarget {
            locks.contentTarget(serverId: "srv", sessionId: id, unplacedIn: surface)
        }
        let unlisted = unplaced("s9")
        #expect(locks.access(unlisted) == .none, "Nothing is locked")

        locks.lock(.workspace(serverId: "other", workspaceId: "w1"))
        #expect(locks.access(unlisted) == .none, "Another server's lock can't hold it")
        locks.lock(.workspace(serverId: "srv", workspaceId: "w1"))
        #expect(locks.isLocked(unlisted) && locks.hidesContentOutsideApp(unlisted))
        #expect(locks.access(locks.contentTarget(serverId: "srv", sessionId: "s9", workspaceId: "w2", unplacedIn: "inbox")) == .none, "Its project was said, and is open")
        #expect(locks.isLocked(locks.contentTarget(serverId: "srv", sessionId: "s9", workspaceId: "w1")))
        #expect(locks.access(locks.sessionTarget(serverId: "srv", sessionId: "s9")) == .none, "Opening one by its link looks it up first")

        // One known to be under a locked session opens by that lock, which opens nothing else here.
        locks.rememberParent(serverId: "srv", childSessionId: "s11", parentSessionId: "s5")
        locks.lock(.session(serverId: "srv", sessionId: "s5"))
        #expect(!locks.isUnplaced(unplaced("s11")) && locks.isUnplaced(unlisted))
        #expect(await locks.authorize(unplaced("s11")))
        #expect(!locks.isLocked(unplaced("s11")) && locks.isLocked(unlisted))
        // One unlock opens what can't be placed on that surface, and nothing else.
        #expect(await locks.authorize(unlisted))
        #expect(locks.access(unlisted) == .unlocked && !locks.isLocked(unplaced("s10")) && locks.isLocked(unplaced("s10", in: "archive")))
        #expect(locks.isLocked(.workspace(serverId: "srv", workspaceId: "w1")))
        // With the project open nothing closed may hold another.
        #expect(await locks.authorize(.workspace(serverId: "srv", workspaceId: "w1")))
        #expect(!locks.isLocked(unplaced("s10", in: "archive")))
        #expect(locks.hidesContentOutsideApp(unplaced("s10")), "An alert outlives the unlock")

        locks.sessionLookup = { _, id in id == "s9" ? makeTestSession(id: "s9", workspaceId: "w2") : nil }
        harness.appLock.appDidEnterBackground()
        #expect(locks.access(unlisted) == .none, "Listed now, in an open project")
    }

    @Test func aLockOnAnyOfWhatSomethingNamesHoldsItAndOneUnlockOpensThem() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        let locks = harness.locks
        var target = locks.contentTarget(serverId: "srv", sessionId: "s1", workspaceId: "w1")
        target.others = [.workspace(serverId: "srv", workspaceId: "w2"), locks.contentTarget(serverId: "srv", sessionId: "s2", workspaceId: "w2")]
        #expect(locks.access(target) == .none && !locks.hidesContentOutsideApp(target))
        locks.lock(.workspace(serverId: "srv", workspaceId: "w2"))
        locks.lock(.session(serverId: "srv", sessionId: "s2"))
        #expect(locks.isLocked(target) && locks.hidesContentOutsideApp(target))
        #expect(await locks.authorize(target))
        #expect(harness.prompts == 1 && locks.access(target) == .unlocked)
        // Where the device lists a session goes before what somebody says of it.
        locks.sessionLookup = { _, id in id == "s1" ? makeTestSession(id: "s1", workspaceId: "w3") : nil }
        locks.lock(.workspace(serverId: "srv", workspaceId: "w3"))
        #expect(locks.isLocked(target))
    }

    @Test func anUnlockThatFinishesAfterOppiLeftTheForegroundDoesNotCount() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))
        harness.authenticator.duringPrompt = { harness.appLock.appDidEnterBackground() }

        #expect(await !harness.locks.authorize(session))
        #expect(harness.locks.isLocked(session))
    }

    @Test func requestsWhileAPromptIsUpShareItInsteadOfFailing() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.workspace(serverId: "srv", workspaceId: "w1"))
        harness.locks.lock(.workspace(serverId: "srv", workspaceId: "w2"))
        let workspace = ScopedLockTarget.workspace(serverId: "srv", workspaceId: "w1")
        harness.authenticator.holdsPrompt = true

        // Quick Session's loaders all ask for the same workspace at once.
        let locks = harness.locks
        let first = Task { await locks.authorize(workspace) }
        while harness.prompts == 0 { await Task.yield() }
        let second = Task { await locks.authorize(session) }
        let third = Task { await locks.authorize(.workspace(serverId: "srv", workspaceId: "w2")) }
        for _ in 0..<20 { await Task.yield() }
        harness.authenticator.releasePrompt()
        let results = await [first.value, second.value, third.value]

        // The one prompt unlocked w1: w1 and its session open; w2 stays locked.
        #expect(results == [true, true, false])
        #expect(harness.prompts == 1)
    }

    @Test func turningALockOnNeverAsksAndTurningItOffAlwaysDoes() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.cancelled, .success])
        let scope = ScopedLockScope.workspace(serverId: "srv", workspaceId: "w1")

        harness.locks.lock(scope, unlockedForNow: true)
        #expect(harness.prompts == 0)
        #expect(harness.locks.access(session) == .unlocked, "settings that just turned it on stay open")

        #expect(await !harness.locks.removeLock(scope))
        #expect(harness.locks.isFlagged(scope), "cancel keeps the lock")
        #expect(await harness.locks.removeLock(scope))
        #expect(!harness.locks.isFlagged(scope))
        #expect(harness.prompts == 2)
    }

    @Test func flagsPersistOnThisDeviceAndAreForgottenWithTheirServerWorkspaceOrSession() {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        harness.locks.lock(.server(serverId: "gone"))
        harness.locks.lock(.workspace(serverId: "srv", workspaceId: "w1"))
        harness.locks.lock(.session(serverId: "srv", sessionId: "in-w1"))
        harness.locks.lock(.session(serverId: "srv", sessionId: "s2"))
        harness.locks.lock(.session(serverId: "srv", sessionId: "s3"))

        harness.locks.forgetServer("gone")
        harness.locks.forgetWorkspace(serverId: "srv", workspaceId: "w1", sessionIds: ["in-w1"])
        harness.locks.forgetSession(serverId: "srv", sessionId: "s2")

        let reloaded = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(reloaded.flags == [.session(serverId: "srv", sessionId: "s3")])
    }

    @Test func aSessionThisDeviceCreatedOpensWithoutAskingEvenWhenIncognito() {
        let harness = ScopedHarness(appLock: .immediately, outcomes: [])
        let incognito = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "new", isIncognito: true)
        #expect(harness.locks.isLocked(incognito))

        harness.locks.noteCreated(incognito)

        #expect(harness.locks.access(incognito) == .unlocked)
    }

    @Test func lockingAParentSessionGatesItsSubagentsAndRelocksWhenTheAppLeavesTheForeground() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.cancelled, .success])
        let parent = makeTestSession(id: "sess-parent", workspaceId: "w1", status: .ready)
        var subagent = makeTestSession(id: "sess-parent.1", workspaceId: "w1", status: .ready)
        subagent.parentSessionId = parent.id
        var grandchild = makeTestSession(id: "sess-grandchild", workspaceId: "w1", status: .ready)
        grandchild.parentSessionId = subagent.id
        let sessions = [parent.id: parent, subagent.id: subagent, grandchild.id: grandchild]
        harness.locks.sessionLookup = { serverId, sessionId in
            serverId == "srv" ? sessions[sessionId] : nil
        }

        harness.locks.lock(.session(serverId: "srv", sessionId: parent.id))

        let subTarget = ScopedLockTarget.session(subagent, serverId: "srv")
        let subById = harness.locks.sessionTarget(serverId: "srv", sessionId: subagent.id)
        let grandTarget = harness.locks.sessionTarget(serverId: "srv", sessionId: grandchild.id)

        #expect(harness.locks.isLocked(subTarget))
        #expect(harness.locks.isLocked(subById))
        #expect(harness.locks.isLocked(grandTarget))
        #expect(harness.locks.badge(subTarget) == .locked)
        #expect(harness.locks.hidesContentOutsideApp(subTarget))

        // Cancelled auth keeps the subagent and parent locked.
        #expect(await !harness.locks.authorize(subById))
        #expect(harness.locks.isLocked(subById))

        // Successful auth on the subagent unlocks the parent chain for this generation.
        #expect(await harness.locks.authorize(subById))
        #expect(harness.locks.access(subById) == .unlocked)
        #expect(harness.locks.access(grandTarget) == .unlocked)
        #expect(harness.locks.badge(subTarget) == .none)

        // Leaving foreground relocks the parent and its subagents.
        harness.appLock.appDidEnterBackground()
        harness.appLock.sceneDidBecomeActive()
        #expect(harness.locks.isLocked(subTarget))
        #expect(harness.locks.isLocked(subById))
        #expect(harness.locks.isLocked(grandTarget))
    }

    /// With an observer on the main queue, a preferences write on another thread waits for this one. The
    /// delete must not wait for it in turn, and what locks the children is still stored when it returns.
    @Test func aDeletedLockIsStoredAtOnceWhileAnotherWriteWaitsForThisThread() throws {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: harness.defaults, queue: .main
        ) { _ in }
        defer { NotificationCenter.default.removeObserver(observer) }
        harness.locks.lock(.session(serverId: "srv", sessionId: "parent"))
        harness.locks.rememberParent(serverId: "srv", childSessionId: "child", parentSessionId: "parent")
        // The links' own background write gets as far as the observer.
        Thread.sleep(forTimeInterval: 0.1)

        harness.locks.forgetSession(serverId: "srv", sessionId: "parent")

        let data = try #require(harness.defaults.data(forKey: ScopedLockService.parentLinksKey))
        let stored = try JSONDecoder().decode([String: [String: String]].self, from: data)
        #expect(stored["srv"]?["parent"]?.hasPrefix("deleted:") == true)
        #expect(harness.locks.isFlagged(.session(serverId: "srv", sessionId: "child")))
    }

    @Test func learnedParentLinksSurviveColdStartAndClearOnForgetServer() {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        let parent = makeTestSession(id: "sess-parent", workspaceId: "w1", status: .ready)
        var subagent = makeTestSession(id: "sess-parent.1", workspaceId: "w1", status: .ready)
        subagent.parentSessionId = parent.id
        let sessions = [parent.id: parent, subagent.id: subagent]
        harness.locks.sessionLookup = { serverId, sessionId in
            serverId == "srv" ? sessions[sessionId] : nil
        }
        harness.locks.lock(.session(serverId: "srv", sessionId: parent.id))
        // Learn the link while the record is in the store.
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: subagent.id)))

        // Cold start: new ScopedLockService from defaults with empty sessionLookup (server hasn't answered yet).
        let reloaded = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(
            reloaded.isLocked(reloaded.sessionTarget(serverId: "srv", sessionId: subagent.id)),
            "cold start lost the child-to-parent lock link before the server answered"
        )

        // Removing the server forgets its persisted parent links too.
        reloaded.forgetServer("srv")
        reloaded.lock(.session(serverId: "srv", sessionId: parent.id))
        let afterForget = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(!afterForget.isLocked(afterForget.sessionTarget(serverId: "srv", sessionId: subagent.id)))
    }

    @Test func parentLoopsOrdinaryServerChildSessionsAndIncognitoChildrenAreHandledCleanly() {
        let harness = ScopedHarness(appLock: .immediately, outcomes: [])
        // Parent loop (a <-> b) and self-loop (c -> c) must terminate cleanly.
        var loopA = makeTestSession(id: "loop-a", workspaceId: "w1", status: .ready)
        loopA.parentSessionId = "loop-b"
        var loopB = makeTestSession(id: "loop-b", workspaceId: "w1", status: .ready)
        loopB.parentSessionId = "loop-a"
        var selfLoop = makeTestSession(id: "loop-self", workspaceId: "w1", status: .ready)
        selfLoop.parentSessionId = "loop-self"

        // Ordinary server child session (UUID-like ids, no dots).
        let ordinaryRoot = makeTestSession(id: "ordinary-root-uuid", workspaceId: "w1", status: .ready)
        var ordinaryChild = makeTestSession(id: "ordinary-child-uuid", workspaceId: "w1", status: .ready)
        ordinaryChild.parentSessionId = ordinaryRoot.id

        // Incognito parent gates its child while App Lock is on.
        var incogParent = makeTestSession(id: "incog-parent", workspaceId: "w1", status: .ready)
        incogParent.ephemeral = true
        var incogChild = makeTestSession(id: "incog-child", workspaceId: "w1", status: .ready)
        incogChild.parentSessionId = incogParent.id

        let sessions = [
            loopA.id: loopA, loopB.id: loopB, selfLoop.id: selfLoop,
            ordinaryRoot.id: ordinaryRoot, ordinaryChild.id: ordinaryChild,
            incogParent.id: incogParent, incogChild.id: incogChild,
        ]
        harness.locks.sessionLookup = { serverId, id in serverId == "srv" ? sessions[id] : nil }

        // Loops terminate cleanly and still enforce locks on any node in the cycle.
        #expect(!harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: loopA.id)))
        #expect(!harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: selfLoop.id)))
        harness.locks.lock(.session(serverId: "srv", sessionId: loopB.id))
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: loopA.id)))

        // Ordinary server child inherits parent lock.
        harness.locks.lock(.session(serverId: "srv", sessionId: ordinaryRoot.id))
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: ordinaryChild.id)))
        #expect(harness.locks.isLocked(.session(ordinaryChild, serverId: "srv")))

        // Child of an Incognito parent is gated while App Lock is on.
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: incogChild.id)))
    }

    @Test func forgettingAMiddleSessionLocksItsChildrenAndPruningDropsOnlyLinksNobodyNeeds() {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        var grandchild = makeTestSession(id: "grandchild", workspaceId: "w1", status: .ready)
        grandchild.parentSessionId = "middle"
        harness.locks.sessionLookup = { serverId, sessionId in
            serverId == "srv" && sessionId == "grandchild" ? grandchild : nil
        }
        harness.locks.lock(.session(serverId: "srv", sessionId: "root"))
        harness.locks.rememberParentLinks(serverId: "srv", links: [
            (child: "middle", parent: "root"),
            (child: "grandchild", parent: "middle"),
            (child: "leaf", parent: "root"),
            (child: "orphan-child", parent: "orphan-parent"),
        ])

        // Locked grandparent, unlocked parent deleted: grandchild gets its own lock flag and middle's link goes.
        harness.locks.forgetSession(serverId: "srv", sessionId: "middle", directChildren: [grandchild])
        #expect(harness.locks.knownParent(serverId: "srv", childSessionId: "middle") == nil)
        #expect(!harness.locks.isFlagged(.session(serverId: "srv", sessionId: "middle")))
        #expect(harness.locks.isFlagged(.session(serverId: "srv", sessionId: "grandchild")))
        #expect(harness.locks.isLocked(.session(grandchild, serverId: "srv")))
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: "grandchild")))

        // Pruning after a server session list drops links no present or flagged session needs. A present
        // session keeps its whole chain, so a later lock at its top still reaches it.
        harness.locks.rememberParentLinks(serverId: "srv", links: [
            (child: "present", parent: "old-parent"),
            (child: "old-parent", parent: "old-middle"),
            (child: "old-middle", parent: "old-top"),
        ])
        harness.locks.pruneParentLinks(serverId: "srv", presentSessionIds: ["leaf", "present"])
        #expect(harness.locks.knownParent(serverId: "srv", childSessionId: "leaf") == "root")
        #expect(harness.locks.knownParent(serverId: "srv", childSessionId: "orphan-child") == nil)
        harness.locks.lock(.session(serverId: "srv", sessionId: "old-top"))
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: "present")))
    }

    @Test func anEndedIncognitoSessionLeavesNoLockOnItsChildrenAndARunningOneKeepsGatingThem() {
        let harness = ScopedHarness(appLock: .immediately, outcomes: [])
        var incognito = makeTestSession(id: "incognito", workspaceId: "w1", status: .ready)
        incognito.ephemeral = true
        var child = makeTestSession(id: "child", workspaceId: "w1", status: .ready)
        child.parentSessionId = incognito.id
        var grandchild = makeTestSession(id: "grandchild", workspaceId: "w1", status: .ready)
        grandchild.parentSessionId = child.id
        var loaded = [incognito.id: incognito, child.id: child, grandchild.id: grandchild]
        harness.locks.sessionLookup = { serverId, sessionId in serverId == "srv" ? loaded[sessionId] : nil }
        harness.locks.rememberParents(serverId: "srv", sessions: Array(loaded.values))

        // The session between is deleted while the Incognito session runs: still gated, no flag.
        loaded.removeValue(forKey: child.id)
        harness.locks.forgetSession(
            serverId: "srv", sessionId: child.id, parentSessionId: incognito.id, directChildren: [grandchild]
        )
        harness.locks.pruneParentLinks(serverId: "srv", presentSessionIds: Set(loaded.keys))
        #expect(harness.locks.isLocked(.session(grandchild, serverId: "srv")))
        #expect(harness.locks.flags.isEmpty)

        // The Incognito session ends: a child still running under it opens, with no flag of its own.
        var sibling = makeTestSession(id: "sibling", workspaceId: "w1", status: .ready)
        sibling.parentSessionId = incognito.id
        loaded[sibling.id] = sibling
        #expect(harness.locks.isLocked(.session(sibling, serverId: "srv")))
        loaded.removeValue(forKey: incognito.id)
        harness.locks.forgetSession(serverId: "srv", sessionId: incognito.id, directChildren: [sibling])
        #expect(harness.locks.flags.isEmpty)
        #expect(!harness.locks.isLocked(.session(sibling, serverId: "srv")))
        #expect(!harness.locks.isLocked(.session(grandchild, serverId: "srv")))
    }

    @Test func aChildFirstSeenAfterItsLockedParentWasDeletedIsLockedOnceAndStaysUnlockedAfterUnlock() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.session(serverId: "srv", sessionId: "parent"))
        harness.locks.forgetSession(serverId: "srv", sessionId: "parent")
        // The delete is reported twice (the row's own request and the server's event).
        harness.locks.forgetSession(serverId: "srv", sessionId: "parent")
        #expect(harness.locks.flags.isEmpty)

        // First seen after a restart: locked in the very first render, then with a flag of its own.
        let locks = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        var child = makeTestSession(id: "child", workspaceId: "w1", status: .stopped)
        child.parentSessionId = "parent"
        let scope = ScopedLockScope.session(serverId: "srv", sessionId: "child")
        #expect(locks.isLocked(.session(child, serverId: "srv")))
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { locks.isFlagged(scope) })

        // Unlocked, then seen again: by a list, after pruning without it, and after a restart.
        #expect(await locks.removeLock(scope))
        locks.pruneParentLinks(serverId: "srv", presentSessionIds: [])
        locks.rememberParents(serverId: "srv", sessions: [child])
        #expect(!locks.isLocked(.session(child, serverId: "srv")))
        let reloaded = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        reloaded.rememberParents(serverId: "srv", sessions: [child])
        #expect(!reloaded.isLocked(.session(child, serverId: "srv")))

        // Another late child still gets its lock, from a session list too.
        var late = makeTestSession(id: "late", workspaceId: "w1", status: .stopped)
        late.parentSessionId = "parent"
        reloaded.rememberParents(serverId: "srv", sessions: [child, late])
        #expect(reloaded.flags == [.session(serverId: "srv", sessionId: "late")])
    }

    @Test func deletingTheParentOfAnOpenChildLeavesItOpenUntilOppiLeavesTheForeground() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.rememberParent(serverId: "srv", childSessionId: "child", parentSessionId: "parent")
        harness.locks.lock(.session(serverId: "srv", sessionId: "parent"))
        let child = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "child", isIncognito: false)
        #expect(await harness.locks.authorize(child))

        harness.locks.forgetSession(serverId: "srv", sessionId: "parent")
        #expect(harness.locks.access(child) == .unlocked)

        harness.appLock.appDidEnterBackground()
        harness.appLock.sceneDidBecomeActive()
        #expect(harness.locks.isLocked(child))
    }

    @Test func deletedLockedParentPromotesOwnFlagToLoadedAndUnloadedChildrenAndLastChildLeavesNoFlag() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        let parent = makeTestSession(id: "parent", workspaceId: "w1", status: .stopped)
        var loadedChild = makeTestSession(id: "child-loaded", workspaceId: "w1", status: .ready)
        loadedChild.parentSessionId = parent.id
        let unloadedChildId = "child-unloaded"

        let unlockedParent = makeTestSession(id: "unlocked-parent", workspaceId: "w1", status: .stopped)
        var unlockedChild = makeTestSession(id: "unlocked-child", workspaceId: "w1", status: .ready)
        unlockedChild.parentSessionId = unlockedParent.id

        var loaded: [String: Session] = [
            parent.id: parent,
            loadedChild.id: loadedChild,
            unlockedParent.id: unlockedParent,
            unlockedChild.id: unlockedChild,
        ]
        harness.locks.sessionLookup = { serverId, sessionId in
            serverId == "srv" ? loaded[sessionId] : nil
        }
        harness.locks.rememberParentLinks(serverId: "srv", links: [
            (child: loadedChild.id, parent: parent.id),
            (child: unloadedChildId, parent: parent.id),
            (child: unlockedChild.id, parent: unlockedParent.id),
        ])
        harness.locks.lock(.session(serverId: "srv", sessionId: parent.id))

        // Delete locked parent: parent's flag and links go; BOTH loaded and unloaded direct children get their own flag.
        loaded.removeValue(forKey: parent.id)
        harness.locks.forgetSession(serverId: "srv", sessionId: parent.id, directChildren: [loadedChild])
        #expect(!harness.locks.isFlagged(.session(serverId: "srv", sessionId: parent.id)))
        #expect(harness.locks.isFlagged(.session(serverId: "srv", sessionId: loadedChild.id)))
        #expect(harness.locks.isFlagged(.session(serverId: "srv", sessionId: unloadedChildId)))
        #expect(harness.locks.isLocked(.session(loadedChild, serverId: "srv")))
        #expect(harness.locks.isLocked(harness.locks.sessionTarget(serverId: "srv", sessionId: unloadedChildId)))

        // Cold start reload still keeps both children flagged and locked, with no dead parent flag.
        let reloaded = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(reloaded.flags == [
            .session(serverId: "srv", sessionId: loadedChild.id),
            .session(serverId: "srv", sessionId: unloadedChildId),
        ])
        #expect(reloaded.isLocked(reloaded.sessionTarget(serverId: "srv", sessionId: loadedChild.id)))
        #expect(reloaded.isLocked(reloaded.sessionTarget(serverId: "srv", sessionId: unloadedChildId)))

        // A promoted child carries its own flag, so Unlock (removeLock) can remove it cleanly.
        #expect(await reloaded.removeLock(.session(serverId: "srv", sessionId: loadedChild.id)))
        #expect(!reloaded.isFlagged(.session(serverId: "srv", sessionId: loadedChild.id)))

        // Deleting an unlocked parent gives its child no lock flag.
        loaded.removeValue(forKey: unlockedParent.id)
        reloaded.forgetSession(serverId: "srv", sessionId: unlockedParent.id, directChildren: [unlockedChild])
        #expect(!reloaded.isFlagged(.session(serverId: "srv", sessionId: unlockedChild.id)))
        #expect(!reloaded.isLocked(.session(unlockedChild, serverId: "srv")))

        // Deleting the last remaining locked child leaves zero flags behind.
        reloaded.forgetSession(serverId: "srv", sessionId: unloadedChildId)
        #expect(reloaded.flags.isEmpty)
        let afterLastChild = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(afterLastChild.flags.isEmpty)

        // Deleting a workspace forgets its session flags/links and promotes a lock to any surviving child in another workspace.
        reloaded.lock(.session(serverId: "srv", sessionId: "ws1-parent"), workspaceId: "w1")
        reloaded.rememberParentLinks(serverId: "srv", links: [
            (child: "ws1-child", parent: "ws1-parent"),
            (child: "ws2-child", parent: "ws1-parent"),
        ])
        reloaded.forgetWorkspace(serverId: "srv", workspaceId: "w1", sessionIds: ["ws1-parent", "ws1-child"])
        #expect(!reloaded.isFlagged(.session(serverId: "srv", sessionId: "ws1-parent")))
        #expect(!reloaded.isFlagged(.session(serverId: "srv", sessionId: "ws1-child")))
        #expect(reloaded.isFlagged(.session(serverId: "srv", sessionId: "ws2-child")))
        #expect(reloaded.knownParent(serverId: "srv", childSessionId: "ws1-child") == nil)
        // The kept link says ws2-child has had its flag, so an Unlock there holds.
        #expect(reloaded.knownParent(serverId: "srv", childSessionId: "ws2-child") == "ws1-parent")
    }

    @Test func archivedSessionOnPlacesServerKeepsLockAndLinkWhileOrdinaryServerDeletePromotesAndForgets() async throws {
        // 1. Places server (Pi Roam): archiving / session_deleted keeps the lock flag and link so it returns locked.
        let placesHarness = ScopedHarness(appLock: .off, outcomes: [])
        let placesServerId = "sha256:places-archive"
        let placesConn = ServerConnection()
        await configureTestConnection(placesConn, credentials: makeTestCredentials(fingerprint: placesServerId))
        placesConn.setSplitStreamCapabilitiesForTesting()
        placesConn.serverCapabilities?.places = ServerInfo.CapabilityVersion(version: 1)
        placesConn.scopedLocks = placesHarness.locks
        placesHarness.locks.sessionLookup = { sId, sessId in
            sId == placesServerId ? placesConn.sessionStore.session(id: sessId) : nil
        }

        let archivedParent = makeTestSession(id: "arch-parent", workspaceId: "place-1", status: .ready)
        var archivedChild = makeTestSession(id: "arch-child", workspaceId: "place-1", status: .ready)
        archivedChild.parentSessionId = archivedParent.id
        placesConn.sessionStore.upsert(archivedParent)
        placesConn.sessionStore.upsert(archivedChild)
        placesHarness.locks.rememberParents(serverId: placesServerId, sessions: placesConn.sessionStore.sessions)
        placesHarness.locks.lock(.session(serverId: placesServerId, sessionId: archivedParent.id))

        // Server reports session_deleted via both AppEvent and stream update (Pi Roam archive).
        placesConn.handleAppEvent(.sessionDeleted(sessionId: archivedParent.id, workspaceId: "place-1", emittedAt: 1))
        placesConn.applySharedStoreUpdate(for: .sessionDeleted(sessionId: archivedParent.id), sessionId: archivedParent.id)
        #expect(placesHarness.locks.isFlagged(.session(serverId: placesServerId, sessionId: archivedParent.id)))
        #expect(placesHarness.locks.knownParent(serverId: placesServerId, childSessionId: archivedChild.id) == archivedParent.id)
        #expect(placesHarness.locks.isLocked(.session(archivedChild, serverId: placesServerId)))

        // Restored from archive: returns locked.
        placesConn.sessionStore.upsert(archivedParent)
        #expect(placesHarness.locks.isLocked(.session(archivedParent, serverId: placesServerId)))

        // 2. Unknown capabilities (serverCapabilities == nil): keep the flag when deletion vs archive cannot be known.
        let unknownHarness = ScopedHarness(appLock: .off, outcomes: [])
        let unknownServerId = "sha256:unknown-caps"
        let unknownConn = ServerConnection()
        await configureTestConnection(unknownConn, credentials: makeTestCredentials(fingerprint: unknownServerId))
        unknownConn.serverCapabilities = nil
        unknownConn.scopedLocks = unknownHarness.locks
        unknownHarness.locks.lock(.session(serverId: unknownServerId, sessionId: "maybe-archived"))
        unknownConn.handleAppEvent(.sessionDeleted(sessionId: "maybe-archived", workspaceId: "w1", emittedAt: 1))
        #expect(unknownHarness.locks.isFlagged(.session(serverId: unknownServerId, sessionId: "maybe-archived")))

        // 3. Ordinary server (serverCapabilities loaded, no places): true delete promotes lock to direct child and drops parent.
        let ordinaryHarness = ScopedHarness(appLock: .off, outcomes: [])
        let ordinaryServerId = "sha256:ordinary-delete"
        let ordinaryConn = ServerConnection()
        await configureTestConnection(ordinaryConn, credentials: makeTestCredentials(fingerprint: ordinaryServerId))
        ordinaryConn.setSplitStreamCapabilitiesForTesting()
        ordinaryConn.scopedLocks = ordinaryHarness.locks
        ordinaryHarness.locks.sessionLookup = { sId, sessId in
            sId == ordinaryServerId ? ordinaryConn.sessionStore.session(id: sessId) : nil
        }

        let root = makeTestSession(id: "root", workspaceId: "w1", status: .ready)
        var middle = makeTestSession(id: "middle", workspaceId: "w1", status: .ready)
        middle.parentSessionId = root.id
        var grandchild = makeTestSession(id: "grandchild", workspaceId: "w1", status: .ready)
        grandchild.parentSessionId = middle.id
        var leaf = makeTestSession(id: "leaf", workspaceId: "w1", status: .ready)
        leaf.parentSessionId = root.id
        for session in [root, middle, grandchild, leaf] {
            ordinaryConn.sessionStore.upsert(session)
        }
        ordinaryHarness.locks.rememberParents(serverId: ordinaryServerId, sessions: ordinaryConn.sessionStore.sessions)
        ordinaryHarness.locks.lock(.session(serverId: ordinaryServerId, sessionId: root.id))

        ordinaryConn.handleAppEvent(.sessionDeleted(sessionId: leaf.id, workspaceId: "w1", emittedAt: 1))
        #expect(await waitForMainActorCondition {
            ordinaryHarness.locks.knownParent(serverId: ordinaryServerId, childSessionId: leaf.id) == nil
        })

        ordinaryConn.handleAppEvent(.sessionDeleted(sessionId: middle.id, workspaceId: "w1", emittedAt: 2))
        #expect(ordinaryHarness.locks.isLocked(.session(grandchild, serverId: ordinaryServerId)), "never open in between")
        #expect(await waitForMainActorCondition {
            ordinaryHarness.locks.isFlagged(.session(serverId: ordinaryServerId, sessionId: grandchild.id))
        })
        #expect(ordinaryHarness.locks.knownParent(serverId: ordinaryServerId, childSessionId: middle.id) == nil)
        #expect(ordinaryHarness.locks.isLocked(.session(grandchild, serverId: ordinaryServerId)))
    }
}

// MARK: - Locked launch

/// A launch before the first unlock after a reboot cannot read the stored
/// flags. The service starts empty, then reads them once data is available.
@Suite("Scoped lock locked launch")
@MainActor
struct ScopedLockLockedLaunchTests {
    private let server = ScopedLockScope.server(serverId: "srv")
    private let workspace = ScopedLockScope.workspace(serverId: "srv", workspaceId: "w1")
    private let session = ScopedLockScope.session(serverId: "srv", sessionId: "s1")

    private final class Availability {
        var isAvailable: Bool
        init(_ isAvailable: Bool) { self.isAvailable = isAvailable }
    }

    private struct Launch {
        let defaults: UserDefaults
        let availability: Availability
        let locks: ScopedLockService
        let locked: Locked
    }

    @MainActor
    private final class Locked {
        var scopes: [ScopedLockScope] = []
    }

    /// Stored flags exist in `defaults`, but the service started while they
    /// could not be read: they appear after init, as if data had been unreadable.
    private func launch(
        stored: [ScopedLockScope],
        sessionWorkspaceId: String? = nil,
        availableAtLaunch: Bool
    ) -> Launch {
        guard let defaults = UserDefaults(suiteName: "ScopedLockLaunchTests-\(UUID().uuidString)") else {
            preconditionFailure("isolated UserDefaults suite")
        }
        let availability = Availability(availableAtLaunch)
        let appLock = AppLockService(
            defaults: defaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .success },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        let locked = Locked()
        if availableAtLaunch { seed(stored, sessionWorkspaceId: sessionWorkspaceId, in: defaults) }
        let locks = ScopedLockService(
            defaults: defaults, appLock: appLock,
            didLock: { locked.scopes.append($0) },
            isProtectedDataAvailable: { availability.isAvailable }
        )
        if !availableAtLaunch { seed(stored, sessionWorkspaceId: sessionWorkspaceId, in: defaults) }
        return Launch(defaults: defaults, availability: availability, locks: locks, locked: locked)
    }

    private func seed(_ scopes: [ScopedLockScope], sessionWorkspaceId: String?, in defaults: UserDefaults) {
        let appLock = AppLockService(
            defaults: defaults, availability: { .available }, method: { .faceID },
            authenticator: { _, _ in .success }, didTurnOn: {}, isProtectedDataAvailable: { true }
        )
        let writer = ScopedLockService(
            defaults: defaults, appLock: appLock, didLock: { _ in }, isProtectedDataAvailable: { true }
        )
        for scope in scopes { writer.lock(scope, workspaceId: sessionWorkspaceId) }
    }

    private func storedScopes(_ defaults: UserDefaults) -> Set<ScopedLockScope> {
        ScopedLockService(
            defaults: defaults, appLock: AppLockService(
                defaults: defaults, availability: { .available }, method: { .faceID },
                authenticator: { _, _ in .success }, didTurnOn: {}, isProtectedDataAvailable: { true }
            ),
            didLock: { _ in }, isProtectedDataAvailable: { true }
        ).flags
    }

    @Test func aLaunchBeforeFirstUnlockEnforcesStoredLocksOnceDataIsAvailable() {
        let launch = launch(stored: [server, session], sessionWorkspaceId: "w1", availableAtLaunch: false)
        let target = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "s1", isIncognito: false)
        #expect(launch.locks.flags.isEmpty)
        #expect(!launch.locks.isLocked(target))

        launch.locks.refreshStoredFlagsAfterProtectedData()
        #expect(launch.locks.flags.isEmpty, "still unavailable: nothing is read")

        launch.availability.isAvailable = true
        launch.locks.refreshStoredFlagsAfterProtectedData()

        #expect(launch.locks.flags == [server, session])
        #expect(launch.locks.isLocked(target))
        #expect(launch.locked.scopes.isEmpty, "learning stored locks must not wipe notifications that never showed locked text")
    }

    @Test func aLockToggledBeforeTheRefreshKeepsTheStoredLocks() {
        let launch = launch(stored: [server], availableAtLaunch: false)
        launch.availability.isAvailable = true

        launch.locks.lock(workspace)

        #expect(launch.locks.flags == [server, workspace])
        #expect(storedScopes(launch.defaults) == [server, workspace], "the toggle must not save over the stored locks")
    }

    @Test func removingALockBeforeTheRefreshKeepsTheOtherStoredLocks() async {
        let launch = launch(stored: [server, workspace], availableAtLaunch: false)
        launch.availability.isAvailable = true

        #expect(await launch.locks.removeLock(workspace))

        #expect(storedScopes(launch.defaults) == [server])
    }

    @Test func aLaunchWithDataAvailableLearnsNoNewLocksAndClearsNothing() {
        let launch = launch(stored: [server], availableAtLaunch: true)

        launch.locks.refreshStoredFlagsAfterProtectedData()

        #expect(launch.locks.flags == [server])
        #expect(launch.locked.scopes.isEmpty)
    }

    @Test func aRefreshNeverRemovesALockHeldInMemory() {
        let launch = launch(stored: [server], availableAtLaunch: false)
        // A lock set while storage was unreadable exists only in memory.
        launch.locks.lock(session)
        launch.defaults.removeObject(forKey: ScopedLockService.flagsKey)
        seed([server], sessionWorkspaceId: nil, in: launch.defaults)
        launch.availability.isAvailable = true

        launch.locks.refreshStoredFlagsAfterProtectedData()

        #expect(launch.locks.flags == [server, session])
        #expect(storedScopes(launch.defaults) == [server, session], "the in-memory lock reaches storage")
        #expect(launch.locked.scopes == [session], "only lock() clears content, and only once")
    }
}

// MARK: - Surfaces outside the open screen

@MainActor
@Suite("Scoped lock surfaces", .serialized)
struct ScopedLockSurfaceTests {
    @Test func aQuestionOfASessionNobodyCanPlaceStaysOutOfItsAlertWhileAProjectIsLocked() async throws {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        let conn = ServerConnection()
        _ = await configureTestConnection(conn, credentials: makeTestCredentials(fingerprint: "sha256:scoped-unlisted"))
        let serverId = try #require(conn.currentServerId)
        conn.scopedLocks = harness.locks
        func ask(in workspace: String?) -> AskRequest {
            AskRequest(id: "a", sessionId: "far", questions: [], allowCustom: true, timeout: nil, workspaceId: workspace)
        }
        #expect(!conn.askTextIsLocked(ask(in: nil))())
        harness.locks.lock(.workspace(serverId: serverId, workspaceId: "w1"))
        #expect(conn.askTextIsLocked(ask(in: nil))() && conn.askTextIsLocked(ask(in: "w1"))())
        #expect(!conn.askTextIsLocked(ask(in: "w2"))())
        // A subagent's chat, whose session is locked.
        harness.locks.lock(.session(serverId: serverId, sessionId: "lead"))
        #expect(!conn.alertTextIsLocked(sessionId: "lead.3", workspaceId: "w2", parentSessionIds: ["other"])())
        #expect(conn.alertTextIsLocked(sessionId: "lead.3", workspaceId: "w2", parentSessionIds: ["lead"])())
    }

    @Test func aWorkspaceAttentionRefreshNeverPutsALockedQuestionInANotification() async throws {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        let conn = ServerConnection()
        _ = await configureTestConnection(conn, credentials: makeTestCredentials(fingerprint: "sha256:scoped-srv"))
        let serverId = try #require(conn.currentServerId)
        conn.scopedLocks = harness.locks
        conn.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1"))
        harness.locks.lock(.workspace(serverId: serverId, workspaceId: "w1"))

        func ask(_ id: String) -> AskRequest {
            AskRequest(
                id: id,
                sessionId: "s2",
                questions: [AskQuestion(id: "q", question: "Rotate the prod key?", options: [], multiSelect: false)],
                allowCustom: true,
                timeout: nil,
                workspaceId: "w1"
            )
        }

        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._deliverForTesting = nil
            service._appLockEnabledForTesting = nil
        }
        service._applicationStateForTesting = .background
        service._appLockEnabledForTesting = false
        service._skipSchedulingForTesting = true
        conn.storeAskRequest(ask("a1"), for: "s2", isFocusedSession: false)
        conn.storeAskRequest(ask("a2"), for: "s2", isFocusedSession: false)
        service._skipSchedulingForTesting = false

        let body: String? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            service._deliverForTesting = { once.resume($0.content.body) }
            // The snapshot drops a1, so a2 is announced again.
            conn.applyWorkspaceAttentionSnapshot(
                APIClient.WorkspaceAttentionResponse(workspaceId: "w1", serverNow: 0, attention: .init(asks: [ask("a2")]))
            )
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                once.resume(nil)
            }
        }

        #expect(body == String(localized: "Open Oppi to answer a question."))
    }

    @Test func anOpenUnlockCoversTheSwitcherUntilOppiLeavesWithAppLockOff() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))
        #expect(!harness.locks.obscuresInactiveScenes, "nothing open, nothing to cover")
        #expect(await harness.locks.authorize(.session(serverId: "srv", workspaceId: nil, sessionId: "s1", isIncognito: false)))
        #expect(harness.locks.obscuresInactiveScenes)

        harness.appLock.appDidEnterBackground()

        #expect(!harness.locks.hasOpenUnlock, "leaving Oppi ended the unlock")
    }

    @Test func theSwitcherIsNotCoveredWhileTheDeviceAuthSheetIsUp() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.noteCreated(.session(serverId: "srv", workspaceId: nil, sessionId: "open", isIncognito: false))
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))
        var coveredDuringPrompt: Bool?
        harness.authenticator.duringPrompt = { coveredDuringPrompt = harness.locks.obscuresInactiveScenes }

        _ = await harness.locks.authorize(.session(serverId: "srv", workspaceId: nil, sessionId: "s1", isIncognito: false))

        #expect(coveredDuringPrompt == false)
    }

    @Test func deletingAWorkspaceForgetsSessionLocksTheDeviceNoLongerLists() {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        harness.locks.lock(.session(serverId: "srv", sessionId: "old-archived"), workspaceId: "w1")
        harness.locks.lock(.session(serverId: "srv", sessionId: "elsewhere"), workspaceId: "w2")

        harness.locks.forgetWorkspace(serverId: "srv", workspaceId: "w1")

        let reloaded = ScopedLockService(defaults: harness.defaults, appLock: harness.appLock, didLock: { _ in })
        #expect(reloaded.flags == [.session(serverId: "srv", sessionId: "elsewhere")])
        reloaded.forgetWorkspace(serverId: "srv", workspaceId: "w2")
        #expect(reloaded.flags.isEmpty, "the recorded workspace survives a reload")
    }
}

// MARK: - Siri and Shortcuts

@MainActor
@Suite("Scoped lock intent gate")
struct ScopedLockIntentGateTests {
    private let target = ScopedLockTarget.workspace(serverId: "srv", workspaceId: "w1")

    @Test func anOpenWorkspaceNeedsNoPromptAndNoForeground() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [])
        var foregrounded = false

        let allowed = await AppLockIntentGate.authorizeScope(
            target,
            locks: harness.locks,
            isActive: { false },
            continueInForeground: { foregrounded = true },
            waitUntilActive: {}
        )

        #expect(allowed)
        #expect(!foregrounded)
        #expect(harness.prompts == 0)
    }

    @Test func aLockedWorkspaceSendsNothingWhenOppiCannotComeForward() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.success])
        harness.locks.lock(.workspace(serverId: "srv", workspaceId: "w1"))

        let allowed = await AppLockIntentGate.authorizeScope(
            target,
            locks: harness.locks,
            isActive: { false },
            continueInForeground: { throw CancellationError() },
            waitUntilActive: {}
        )

        #expect(!allowed)
        #expect(harness.prompts == 0, "no prompt from the background")
    }

    @Test func aLockedServerAsksInTheForegroundAndCancelSendsNothing() async {
        let harness = ScopedHarness(appLock: .off, outcomes: [.cancelled, .success])
        harness.locks.lock(.server(serverId: "srv"))
        var foregrounded = 0

        let cancelled = await AppLockIntentGate.authorizeScope(
            target,
            locks: harness.locks,
            isActive: { false },
            continueInForeground: { foregrounded += 1 },
            waitUntilActive: {}
        )
        let approved = await AppLockIntentGate.authorizeScope(
            target,
            locks: harness.locks,
            isActive: { true },
            continueInForeground: { foregrounded += 1 },
            waitUntilActive: {}
        )

        #expect(!cancelled)
        #expect(approved)
        #expect(foregrounded == 1)
        #expect(harness.prompts == 2)
    }
}

// MARK: - Cover

@MainActor
@Suite("Scoped lock cover")
struct ScopedLockCoverTests {
    private let session = ScopedLockTarget.session(serverId: "srv", workspaceId: "w1", sessionId: "s1", isIncognito: false)

    private func find<T: UIView>(_ type: T.Type, id: String, in root: UIView) -> T? {
        if let match = root as? T, match.accessibilityIdentifier == id { return match }
        for subview in root.subviews {
            if let match = find(type, id: id, in: subview) { return match }
        }
        return nil
    }

    @Test func unlockOnAPasscodeLessDeviceSaysHowOutInsteadOfDoingNothing() async throws {
        let target = session
        // App Lock on and Oppi unlocked, then the passcode is removed in iOS
        // Settings: Unlock can never complete, so the cover says what to
        // change instead of refusing without a word.
        let harness = ScopedHarness(appLock: .fiveMinutes, outcomes: [.success, .success])
        #expect(await harness.appLock.unlock())
        #expect(!harness.appLock.isLocked)
        harness.locks.lock(.session(serverId: "srv", sessionId: "s1"))
        // Coming back from Settings re-checks what the device can do.
        harness.availability.status = .noPasscode
        harness.appLock.refreshAvailability()
        #expect(!harness.appLock.isAvailable)

        let cover = ScopedLockCoverViewController(target: target, title: "Session", locks: harness.locks)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = cover
        window.isHidden = false
        cover.view.layoutIfNeeded()
        defer { hideTestWindow(window) }
        let status = try #require(find(UILabel.self, id: "scopedLock.status", in: cover.view))
        let button = try #require(find(UIButton.self, id: "scopedLock.unlock", in: cover.view))
        #expect(status.text == "Locked")

        button.sendActions(for: .primaryActionTriggered)
        cover.updateProperties()

        #expect(status.text == "Set a device passcode in iOS Settings to unlock Oppi.")
        #expect(
            await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) {
                harness.prompts == 1 && harness.locks.isLocked(target)
            },
            "the tap neither prompts nor opens the scope"
        )

        // A passcode set in iOS Settings makes the same button unlock again,
        // and the directions go with it.
        harness.availability.status = .available
        harness.appLock.refreshAvailability()
        button.sendActions(for: .primaryActionTriggered)
        for _ in 0..<50 where harness.locks.isLocked(target) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.prompts == 2)
        #expect(!harness.locks.isLocked(target))
        cover.updateProperties()
        #expect(status.text == "Locked")
    }
}

// MARK: - Test doubles

/// Resumes a continuation once; later calls are ignored.
@MainActor
private final class ResumeOnce {
    private var continuation: CheckedContinuation<String?, Never>?

    init(_ continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: String?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
private final class ScopedAuthenticator {
    var outcomes: [DeviceOwnerAuthentication.Outcome]
    private(set) var calls = 0
    var duringPrompt: (() -> Void)?

    init(outcomes: [DeviceOwnerAuthentication.Outcome]) {
        self.outcomes = outcomes
    }

    var holdsPrompt = false
    private var heldPrompt: CheckedContinuation<Void, Never>?

    func authenticate() async -> DeviceOwnerAuthentication.Outcome {
        calls += 1
        duringPrompt?()
        if holdsPrompt {
            await withCheckedContinuation { heldPrompt = $0 }
        }
        return outcomes.isEmpty ? .failed : outcomes.removeFirst()
    }

    func releasePrompt() {
        holdsPrompt = false
        heldPrompt?.resume()
        heldPrompt = nil
    }
}

@MainActor
private final class ScopedAvailability {
    var status: DeviceOwnerAuthentication.Availability

    init(_ status: DeviceOwnerAuthentication.Availability) {
        self.status = status
    }
}

@MainActor
private struct ScopedHarness {
    let defaults: UserDefaults
    let appLock: AppLockService
    let locks: ScopedLockService
    let authenticator: ScopedAuthenticator
    let availability: ScopedAvailability

    var prompts: Int { authenticator.calls }

    init(
        appLock timeout: AppLockTimeout,
        outcomes: [DeviceOwnerAuthentication.Outcome],
        availability: DeviceOwnerAuthentication.Availability = .available
    ) {
        guard let defaults = UserDefaults(suiteName: "ScopedLockTests-\(UUID().uuidString)") else {
            preconditionFailure("isolated UserDefaults suite")
        }
        AppLockSettings.setTimeout(timeout, in: defaults)
        self.defaults = defaults
        let authenticator = ScopedAuthenticator(outcomes: outcomes)
        self.authenticator = authenticator
        let availability = ScopedAvailability(availability)
        self.availability = availability
        let clock = ScopedClock()
        appLock = AppLockService(
            defaults: defaults,
            monotonicNow: { clock.now },
            availability: { availability.status },
            method: { .faceID },
            authenticator: { _, _ in await authenticator.authenticate() },
            didTurnOn: {}
        )
        locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in })
    }
}

@MainActor
private final class ScopedClock {
    var now: TimeInterval = 10_000
}
