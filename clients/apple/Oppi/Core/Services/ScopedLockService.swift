import Foundation
import Observation
import os
import UIKit

/// A server, workspace, or session that can carry a device-local lock flag.
/// Servers are keyed by their identity fingerprint (`PairedServer.id`);
/// workspaces and sessions by their server plus their own id.
enum ScopedLockScope: Hashable, Codable, Sendable {
    case server(serverId: String)
    case workspace(serverId: String, workspaceId: String)
    case session(serverId: String, sessionId: String)

    var serverId: String {
        switch self {
        case .server(let serverId), .workspace(let serverId, _), .session(let serverId, _):
            serverId
        }
    }

    func isWorkspace(on serverId: String) -> Bool {
        if case .workspace(serverId, _) = self { true } else { false }
    }
}

/// Something a gate, row, or cover checks: an item and the scopes above it.
struct ScopedLockTarget: Hashable, Sendable {
    let serverId: String
    let workspaceId: String?
    /// The projects `workspaceId` lies in, outermost first, on a server that keeps projects in projects. Only
    /// `ScopedLockService` sets it, each time it resolves the target.
    fileprivate(set) var outerWorkspaceIds: [String] = []
    /// It lies in a project, and its server has not said which or where: any locked project there may hold it.
    /// Set as `outerWorkspaceIds` is, and by `inUnlistedProject`.
    fileprivate(set) var isPlaceUnknown = false
    /// Ancestor sessions above `sessionId`, outermost first.
    let parentSessionIds: [String]
    let sessionId: String?
    /// Incognito sessions are always gated while App Lock is on.
    let isIncognito: Bool
    /// The session, or one above it, was first seen after its locked parent was deleted and has no
    /// flag of its own yet. Only `ScopedLockService` sets it, each time it resolves the target.
    var inheritsDeletedLock = false
    /// Something on `serverId` whose place there the server has not said yet: locked while anything of
    /// that server may be, and no unlock opens it until its home is known.
    private(set) var isHomeUnknown = false
    /// `workspaceId` is what somebody said of a session: the one it is listed with goes first.
    var workspaceIsHint = false
    /// Set by a surface that shows or tells something it may not be able to place: while the service finds
    /// neither the session nor its workspace, any lock on its server may be the one that holds it. Its unlock
    /// opens what can't be placed on that surface, and nothing that is known to be locked.
    var unplacedIn: String?
    /// What else the same content names: a lock on any of them holds it.
    var others: [Self] = []

    static func unknownHome(serverId: String) -> Self {
        var target = Self.server(serverId)
        target.isHomeUnknown = true
        return target
    }

    /// One target that a lock on any of `named` holds; the first gives its name. Nil for none.
    static func joined(_ named: [Self?]) -> Self? {
        var all: [Self] = []
        for var each in named.compactMap(\.self).flatMap({ [$0] + $0.others }) {
            each.others = []
            if !all.contains(each) { all.append(each) }
        }
        guard var first = all.first else { return nil }
        first.others = Array(all.dropFirst())
        return first
    }

    static func server(_ serverId: String) -> Self {
        Self(serverId: serverId, workspaceId: nil, parentSessionIds: [], sessionId: nil, isIncognito: false)
    }

    static func workspace(serverId: String, workspaceId: String) -> Self {
        Self(serverId: serverId, workspaceId: workspaceId, parentSessionIds: [], sessionId: nil, isIncognito: false)
    }

    static func session(
        serverId: String,
        workspaceId: String?,
        sessionId: String,
        parentSessionIds: [String] = [],
        isIncognito: Bool
    ) -> Self {
        Self(
            serverId: serverId,
            workspaceId: workspaceId?.isEmpty == false ? workspaceId : nil,
            parentSessionIds: Self.normalizedParents(parentSessionIds, excluding: sessionId),
            sessionId: sessionId,
            isIncognito: isIncognito
        )
    }

    /// The same, of something in a project that the server does not list for this device.
    var inUnlistedProject: Self {
        var target = self
        target.isPlaceUnknown = true
        return target
    }

    static func session(_ session: Session, serverId: String) -> Self {
        .session(
            serverId: serverId,
            workspaceId: session.workspaceId,
            sessionId: session.id,
            parentSessionIds: session.parentSessionId.map { [$0] } ?? [],
            isIncognito: session.ephemeral == true
        )
    }

    private static func normalizedParents(_ ids: [String], excluding sessionId: String) -> [String] {
        var seen: Set<String> = [sessionId]
        var result: [String] = []
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    /// The item's own scope.
    var scope: ScopedLockScope {
        if let sessionId { return .session(serverId: serverId, sessionId: sessionId) }
        if let workspaceId { return .workspace(serverId: serverId, workspaceId: workspaceId) }
        return .server(serverId: serverId)
    }

    /// Unlocked for everything `unplacedIn` can't place; never flagged, and no session's id.
    var unplacedScope: ScopedLockScope? {
        unplacedIn.map { .session(serverId: serverId, sessionId: "\u{1}unplaced.\($0)") }
    }

    /// Outermost first: server, then the projects above the workspace, then workspace, then ancestor
    /// sessions, then session.
    var chain: [ScopedLockScope] {
        var scopes: [ScopedLockScope] = [.server(serverId: serverId)]
        scopes += outerWorkspaceIds.map { .workspace(serverId: serverId, workspaceId: $0) }
        if let workspaceId { scopes.append(.workspace(serverId: serverId, workspaceId: workspaceId)) }
        for parentId in parentSessionIds {
            scopes.append(.session(serverId: serverId, sessionId: parentId))
        }
        if let sessionId { scopes.append(.session(serverId: serverId, sessionId: sessionId)) }
        if let unplacedScope { scopes.append(unplacedScope) }
        return scopes
    }
}

/// Lock state of an item. `none`: nothing gates it.
enum ScopedLockState: Equatable, Sendable {
    case none
    case locked
    case unlocked
}

/// Pure scoped-lock rules; `ScopedLockService` holds the state.
///
/// - A scope is gated when it carries a lock flag. An incognito session is
///   also gated while App Lock is on.
/// - A target is reachable when every gated scope in its chain is covered: it,
///   or a scope above it, was unlocked in the current generation. Unlocking a
///   server covers its workspaces and sessions; a workspace covers its
///   sessions, and a project also the projects inside it, at any depth.
/// - An unlock is valid only while `generation` (`AppLockService
///   .scopedUnlockGeneration`) is unchanged: until Oppi locks, or with App
///   Lock off, until Oppi leaves the foreground.
struct ScopedLockPolicy: Equatable, Sendable {
    var flags: Set<ScopedLockScope>
    /// Scope → generation it was unlocked in.
    var unlocks: [ScopedLockScope: Int]
    var generation: Int
    var appLockEnabled: Bool

    func isGated(_ scope: ScopedLockScope, in target: ScopedLockTarget) -> Bool {
        if flags.contains(scope) { return true }
        if case .session = scope, scope == target.scope {
            return target.inheritsDeletedLock || (target.isIncognito && appLockEnabled)
        }
        return scope == target.unplacedScope && flags.contains { $0.serverId == target.serverId }
    }

    /// What nobody could place, while every lock on its server is open: none can hold it then.
    private func isUnderNoClosedLock(_ scope: ScopedLockScope, in target: ScopedLockTarget) -> Bool {
        scope == target.unplacedScope && flags.allSatisfy { $0.serverId != target.serverId || isUnlocked($0) }
    }

    func gatedScopes(_ target: ScopedLockTarget) -> [ScopedLockScope] {
        target.chain.filter { isGated($0, in: target) }
    }

    /// Whether `target` counts as locked only because nobody can tell where it is.
    func isUnplaced(_ target: ScopedLockTarget) -> Bool {
        target.unplacedScope.map { gatedScopes(target) == [$0] } == true
    }

    /// The locked projects `target` may lie in while its server has not said its place.
    private func possibleHolders(_ target: ScopedLockTarget) -> Set<ScopedLockScope> {
        guard target.isPlaceUnknown else { return [] }
        return flags.filter { $0.isWorkspace(on: target.serverId) }.subtracting(target.chain)
    }

    /// A closed lock may hold `target`, and only its server knows.
    func isHeldByUnknown(_ target: ScopedLockTarget) -> Bool {
        !isUnlocked(.server(serverId: target.serverId)) && possibleHolders(target).contains { !isUnlocked($0) }
    }

    func isUnlocked(_ scope: ScopedLockScope) -> Bool {
        unlocks[scope] == generation
    }

    /// Whether `target`'s content may be shown now.
    func access(_ target: ScopedLockTarget) -> ScopedLockState {
        // App Lock alone holds Incognito sessions, and this may live in one.
        if target.isHomeUnknown {
            return appLockEnabled || flags.contains { $0.serverId == target.serverId } ? .locked : .none
        }
        if isHeldByUnknown(target) { return .locked }
        let chain = target.chain
        var sawGate = false
        var covered = false
        for scope in chain {
            covered = covered || isUnlocked(scope) || isUnderNoClosedLock(scope, in: target)
            guard isGated(scope, in: target) else { continue }
            sawGate = true
            if !covered { return .locked }
        }
        return sawGate ? .unlocked : .none
    }

    /// Badge on the item's row. Every item whose content is hidden shows
    /// `locked`; only the item that carries the lock shows `unlocked` once
    /// reachable, so an unlocked server does not badge everything under it.
    func badge(_ target: ScopedLockTarget) -> ScopedLockState {
        let state = access(target)
        if isGated(target.scope, in: target) { return state }
        return state == .locked ? .locked : .none
    }

    /// Notifications and Live Activities outlive a generation, so they hide
    /// text for anything gated, unlocked or not.
    func hidesContentOutsideApp(_ target: ScopedLockTarget) -> Bool {
        !gatedScopes(target).isEmpty || !possibleHolders(target).isEmpty
    }

    /// After device authentication for `target`: every gated scope in its
    /// chain counts as unlocked for `generation`, and so does every lock that may
    /// hold it while its place is unknown.
    mutating func recordUnlock(_ target: ScopedLockTarget, generation: Int) {
        let holders = possibleHolders(target)
        // A lock known to hold it opens it too: then nothing else on its surface was asked for.
        for scope in gatedScopes(target) where scope != target.unplacedScope || isUnplaced(target) {
            unlocks[scope] = generation
        }
        for scope in holders { unlocks[scope] = generation }
    }

    /// Remove every flag and unlock owned by a removed server.
    mutating func forgetServer(_ serverId: String) {
        flags = flags.filter { $0.serverId != serverId }
        unlocks = unlocks.filter { $0.key.serverId != serverId }
    }

    mutating func forget(_ scopes: some Sequence<ScopedLockScope>) {
        for scope in scopes {
            flags.remove(scope)
            unlocks.removeValue(forKey: scope)
        }
    }
}

/// Per-server, per-workspace, and per-session locks.
///
/// Flags are device-local (`UserDefaults.standard`) and never sent to a
/// server. Unlocks live in memory and end when `AppLockService
/// .scopedUnlockGeneration` advances. Authentication reuses App Lock's
/// LocalAuthentication path and works with App Lock off.
///
/// This is a UI lock: it protects against someone holding an unlocked phone,
/// not server-side data or other paired devices.
@MainActor @Observable
final class ScopedLockService {
    static let shared = ScopedLockService()

    static let flagsKey = "\(AppIdentifiers.subsystem).scopedLock.flags"
    static let parentLinksKey = "\(AppIdentifiers.subsystem).scopedLock.parentLinks"
    private static let parentLinksWriteQueue = DispatchQueue(
        label: "\(AppIdentifiers.subsystem).scopedLock.parentLinks",
        qos: .utility
    )

    /// The locks set by hand.
    private(set) var flags: Set<ScopedLockScope>
    /// The places locked because their server says they are Private, while that is on for it (`locksPrivate`).
    /// Made from `parentLinks` whenever they change.
    private var privateScopes: Set<ScopedLockScope> = []
    /// Everything that counts as locked.
    var locked: Set<ScopedLockScope> { privateScopes.isEmpty ? flags : flags.union(privateScopes) }
    /// Workspace of each locked session, recorded when it was locked, so
    /// deleting the workspace forgets session locks the device no longer lists.
    private var sessionWorkspaceIds: [ScopedLockScope: String] = [:]
    /// Learned child -> parent session links per server, persisted so list
    /// refreshes that prune busy subagents or cold starts before the server
    /// answers never drop a parent session's lock.
    ///
    /// A deleted session whose lock went to its children has a `deletedPrefix` record in place of
    /// its parent. A new link naming it gives that child its own flag, once: the stored link then
    /// says the child had it, so the user's Unlock holds. The record goes with its server, or as
    /// the oldest past `deletedRecordLimit` on one server; its children's links go after it.
    ///
    /// Which project lies in which is kept here too, under a key of its own (`projectsKey`): child -> parent,
    /// "" for one the server said lies in none. A project it no longer lists stays where it was.
    ///
    /// Which are Private is beside it (`privateKey`), `isPrivate` or `isNotPrivate` by project as the server said
    /// last, and under `locksPrivateSwitch` whether that locks them here.
    @ObservationIgnored private var parentLinks: [String: [String: String]] = [:]
    private static let projectsPrefix = "projects:"
    private static let privatePrefix = "private:"
    private static let isPrivate = "1"
    private static let isNotPrivate = "0"
    /// No place's id.
    private static let locksPrivateSwitch = ""
    private static let deletedPrefix = "deleted:"
    private static let deletedRecordLimit = 1000
    /// The newest links to store, counted: a write that finds itself overtaken stores them again.
    @ObservationIgnored private let parentLinksToStore = OSAllocatedUnfairLock(
        initialState: (generation: UInt64(0), links: [String: [String: String]]())
    )
    /// Observed version bumped only by explicit batch link updates (never inside render reads)
    /// so screens already on screen re-evaluate locks when background ancestor discovery completes.
    private var parentLinksVersion = 0
    private var unlocks: [ScopedLockScope: Int] = [:]
    /// A device-auth prompt from this service is up.
    private(set) var isAuthenticating = false
    @ObservationIgnored private var authorization: Task<Void, Never>?

    /// Workspace and incognito state for a session the caller only knows by id
    /// (deep links, notification taps). Set at launch from the session stores.
    @ObservationIgnored var sessionLookup: @MainActor (_ serverId: String, _ sessionId: String) -> Session? = { _, _ in nil }
    /// Whether `serverId` keeps sessions in places (so lock prompts say "project" instead of "workspace").
    @ObservationIgnored var serverHasPlaces: @MainActor (_ serverId: String) -> Bool = { _ in false }
    /// Follows where the projects of `serverId` lie while one is locked, and stops with the last lock
    /// (`ServerConnection.followLockedProjects`). Set at launch.
    @ObservationIgnored var followLockedProjects: @MainActor (_ serverId: String) -> Void = { _ in }
    /// Called after a lock turns on so Oppi's own notifications and the Live
    /// Activity stop showing text from the newly locked scope.
    @ObservationIgnored private let didLock: @MainActor (ScopedLockScope) -> Void

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let appLock: AppLockService
    @ObservationIgnored private let isProtectedDataAvailable: @MainActor () -> Bool
    /// The service started before the first unlock after a reboot (a push or
    /// Live Activity background launch): the stored flags may have been
    /// unreadable and read as empty. Cleared by the first read made with
    /// protected data available.
    @ObservationIgnored private var flagsMayBeUnread: Bool

    init(
        defaults: UserDefaults = .standard,
        appLock: AppLockService = .shared,
        didLock: @escaping @MainActor (ScopedLockScope) -> Void = { ScopedLockService.clearContentShownBeforeLock($0) },
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    ) {
        self.defaults = defaults
        self.appLock = appLock
        self.didLock = didLock
        self.isProtectedDataAvailable = isProtectedDataAvailable
        flagsMayBeUnread = !isProtectedDataAvailable()
        let stored = Self.loadFlags(from: defaults)
        flags = Set(stored.map(\.scope))
        sessionWorkspaceIds = Dictionary(
            stored.compactMap { flag in flag.workspaceId.map { (flag.scope, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        parentLinks = Self.loadParentLinks(from: defaults)
        privateScopes = Self.privateScopes(in: parentLinks)
    }

    private var policy: ScopedLockPolicy { policy(of: locked) }
    /// What a change of the locks starts from (`apply`): the ones set by hand alone.
    private var policyByHand: ScopedLockPolicy { policy(of: flags) }

    private func policy(of flags: Set<ScopedLockScope>) -> ScopedLockPolicy {
        ScopedLockPolicy(
            flags: flags,
            unlocks: unlocks,
            generation: appLock.scopedUnlockGeneration,
            appLockEnabled: appLock.isEnabled
        )
    }

    /// Once protected data is available after a launch before the first
    /// unlock, reads the stored flags again and adds them to the ones in
    /// memory (a refresh never removes a lock). The push redaction snapshot is
    /// republished with the union. Delivered and pending notifications are
    /// left alone: none showed locked text (the extension used the stored
    /// snapshot, and local asks start after this refresh), so clearing them
    /// would only wipe unrelated banners on the first unlock.
    /// Startup calls this as soon as protected data is available; every path
    /// that decides or writes flags repeats it. Not for render getters: it
    /// changes observed state.
    func refreshStoredFlagsAfterProtectedData() {
        guard flagsMayBeUnread, isProtectedDataAvailable() else { return }
        flagsMayBeUnread = false
        let stored = Self.loadFlags(from: defaults)
        let storedScopes = Set(stored.map(\.scope))
        let added = storedScopes.subtracting(flags)
        for flag in stored {
            if let workspaceId = flag.workspaceId, sessionWorkspaceIds[flag.scope] == nil {
                sessionWorkspaceIds[flag.scope] = workspaceId
            }
        }
        flags.formUnion(added)
        // Links learned meanwhile are new to the stored ones, so a deleted parent's record applies to them.
        let learned = parentLinks
        parentLinks = Self.loadParentLinks(from: defaults)
        privateScopes = Self.privateScopes(in: parentLinks)
        for (serverId, links) in learned where !serverId.hasPrefix(Self.privatePrefix) {
            if serverId.hasPrefix(Self.projectsPrefix) {
                let serverId = String(serverId.dropFirst(Self.projectsPrefix.count))
                let said = learned[Self.privateKey(serverId)]?.filter { $0.key != Self.locksPrivateSwitch } ?? [:]
                rememberProjects(serverId: serverId, parents: links, isPrivate: said.mapValues { $0 == Self.isPrivate })
                continue
            }
            rememberParentLinks(serverId: serverId, links: links.map { (child: $0.key, parent: $0.value) })
        }
        guard !added.isEmpty || flags != storedScopes else { return }
        // Writes the union (a flag set in memory while storage was unreadable
        // reaches storage) and publishes the snapshot the extension reads.
        save()
    }

    // MARK: - Queries

    func access(_ target: ScopedLockTarget) -> ScopedLockState {
        let policy = policy
        let own = policy.access(resolve(target))
        if target.others.isEmpty || own == .locked { return own }
        let states = target.others.map { policy.access(resolve($0)) }
        return states.contains(.locked) ? .locked : states.contains(.unlocked) ? .unlocked : own
    }

    func isUnplaced(_ target: ScopedLockTarget) -> Bool {
        policy.isUnplaced(resolve(target))
    }

    func badge(_ target: ScopedLockTarget) -> ScopedLockState {
        policy.badge(resolve(target))
    }

    func isLocked(_ target: ScopedLockTarget) -> Bool {
        access(target) == .locked
    }

    func isFlagged(_ scope: ScopedLockScope) -> Bool {
        flags.contains(scope)
    }

    func hidesContentOutsideApp(_ target: ScopedLockTarget) -> Bool {
        ([target] + target.others).contains { policy.hidesContentOutsideApp(resolve($0)) }
    }

    /// Whether `serverId` carries any session-scoped lock (or App Lock is on,
    /// which gates Incognito sessions and their children).
    func hasSessionLock(on serverId: String) -> Bool {
        refreshStoredFlagsAfterProtectedData()
        return appLock.isEnabled || flags.contains { scope in
            if case .session(let scopeServerId, _) = scope { return scopeServerId == serverId }
            return false
        }
    }

    /// Whether `serverId` carries any lock (server, workspace, or session) or
    /// App Lock is on.
    func hasAnyLock(on serverId: String) -> Bool {
        refreshStoredFlagsAfterProtectedData()
        return appLock.isEnabled || locked.contains { $0.serverId == serverId }
    }

    /// Whether a project (or workspace) of `serverId` carries a lock.
    func hasWorkspaceLock(on serverId: String) -> Bool {
        locked.contains { $0.isWorkspace(on: serverId) }
    }

    /// The nearest locked project above `target`'s, when `target` has no lock of its own: only there can the
    /// lock be removed.
    func projectHolding(_ target: ScopedLockTarget) -> String? {
        guard !locked.contains(target.scope) else { return nil }
        return resolve(target).outerWorkspaceIds.last {
            locked.contains(.workspace(serverId: target.serverId, workspaceId: $0))
        }
    }

    // MARK: - Projects in projects

    private static func projectsKey(_ serverId: String) -> String { projectsPrefix + serverId }
    private static func privateKey(_ serverId: String) -> String { privatePrefix + serverId }

    /// The projects above `id`, outermost first, by `parents` (a value of `projectsKey`).
    private static func above(_ id: String, in parents: [String: String]) -> (ids: [String], isUnknown: Bool) {
        var ids: [String] = []
        var visited: Set<String> = [id]
        var next = parents[id]
        while let parent = next, !parent.isEmpty, visited.insert(parent).inserted {
            ids.append(parent)
            next = parents[parent]
        }
        return (ids.reversed(), next == nil)
    }

    /// Learns every project `serverId` lists: `parents` by its id, "" for one that lies in none. Only this
    /// moves a project, so what the server does not say changes nothing: a project it no longer lists, and
    /// whatever was inside, stays as locked as it was.
    ///
    /// A project that comes out of a locked one because that one is gone gets its own lock, as a deleted
    /// session's children do: the server freed nothing, so the person does.
    ///
    /// `isPrivate`: the ones it says are Private, and are not. What it says of none stays as it was.
    func rememberProjects(serverId: String, parents listed: [String: String], isPrivate said: [String: Bool] = [:]) {
        refreshStoredFlagsAfterProtectedData()
        let key = Self.projectsKey(serverId)
        let old = parentLinks[key] ?? [:]
        let new = old.merging(listed) { _, said in said }
        let oldMarks = parentLinks[Self.privateKey(serverId)] ?? [:]
        let marks = oldMarks.merging(said.mapValues { $0 ? Self.isPrivate : Self.isNotPrivate }) { _, said in said }
        guard !serverId.isEmpty, new != parentLinks[key] || marks != oldMarks else { return }
        var links = parentLinks
        links[key] = new
        if marks != oldMarks { links[Self.privateKey(serverId)] = marks }
        let wasLocked = locked
        let isLocked = flags.union(Self.privateScopes(in: links))
        func lockedAbove(_ id: String, in parents: [String: String], _ locked: Set<ScopedLockScope>) -> [String] {
            Self.above(id, in: parents).ids.filter { locked.contains(.workspace(serverId: serverId, workspaceId: $0)) }
        }
        var next = policyByHand
        var newHolder = isLocked.subtracting(wasLocked).first
        for (id, parent) in listed where old[id] != parent {
            let before = lockedAbove(id, in: old, wasLocked)
            let now = lockedAbove(id, in: new, isLocked)
            if before.isEmpty, let holder = now.last { newHolder = .workspace(serverId: serverId, workspaceId: holder) }
            guard now.isEmpty, before.contains(where: { listed[$0] == nil }) else { continue }
            let scope = ScopedLockScope.workspace(serverId: serverId, workspaceId: id)
            if access(.workspace(serverId: serverId, workspaceId: id)) == .unlocked { next.unlocks[scope] = next.generation }
            next.flags.insert(scope)
        }
        // Stored before the links change, as in `forgetSession`.
        apply(next)
        let hadLock = hasWorkspaceLock(on: serverId)
        keep(links)
        guard hadLock || hasWorkspaceLock(on: serverId) || locksPrivate(on: serverId) else { return }
        publishRedaction()
        if let newHolder { didLock(newHolder) }
    }

    /// Takes over what a server said of its projects, or the switch beside it, and stores it before this returns.
    private func keep(_ links: [String: [String: String]]) {
        parentLinks = links
        saveParentLinks(now: true)
        parentLinksVersion &+= 1
        let next = Self.privateScopes(in: links)
        guard next != privateScopes else { return }
        // Made Private again it is closed again.
        for scope in privateScopes.subtracting(next) where !flags.contains(scope) { unlocks.removeValue(forKey: scope) }
        privateScopes = next
    }

    // MARK: - Private places

    private static func privateScopes(in links: [String: [String: String]]) -> Set<ScopedLockScope> {
        var scopes: Set<ScopedLockScope> = []
        for (key, places) in links where key.hasPrefix(privatePrefix) && places[locksPrivateSwitch] != nil {
            let serverId = String(key.dropFirst(privatePrefix.count))
            for (id, mark) in places where id != locksPrivateSwitch && mark == isPrivate {
                scopes.insert(.workspace(serverId: serverId, workspaceId: id))
            }
        }
        return scopes
    }

    /// Whether `serverId` ever said of a place if it is Private: only then can that lock one.
    func saysPrivate(_ serverId: String) -> Bool {
        _ = parentLinksVersion
        return parentLinks[Self.privateKey(serverId)]?.keys.contains { $0 != Self.locksPrivateSwitch } == true
    }

    /// Whether the places `serverId` says are Private count as locked here, as if by hand, with all inside them.
    func locksPrivate(on serverId: String) -> Bool {
        _ = parentLinksVersion
        return parentLinks[Self.privateKey(serverId)]?[Self.locksPrivateSwitch] != nil
    }

    /// Whether `scope` is locked because it is Private.
    func isLockedAsPrivate(_ scope: ScopedLockScope) -> Bool { privateScopes.contains(scope) }

    /// Never asks, as `lock(_:)`.
    func lockPrivate(on serverId: String) {
        refreshStoredFlagsAfterProtectedData()
        setLocksPrivate(true, on: serverId)
        if let scope = privateScopes.first(where: { $0.serverId == serverId }) { didLock(scope) }
    }

    /// Always asks for device authentication, as `removeLock(_:)`. A lock set by hand stays.
    func stopLockingPrivate(on serverId: String) async {
        refreshStoredFlagsAfterProtectedData()
        guard locksPrivate(on: serverId), !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        guard await appLock.authenticateScopedUnlock(reason: String(localized: "Stop locking Private projects")) else { return }
        setLocksPrivate(false, on: serverId)
    }

    private func setLocksPrivate(_ isOn: Bool, on serverId: String) {
        var links = parentLinks
        links[Self.privateKey(serverId), default: [:]][Self.locksPrivateSwitch] = isOn ? Self.isPrivate : nil
        keep(links)
        publishRedaction()
        followLockedProjects(serverId)
    }

    /// For what cannot ask this service (`PushRedactionSnapshot`): of each server with a locked project, the
    /// projects no lock holds, and of one whose Private projects are locked, whether or not it has any: a
    /// project it has not named yet may be. None while the server has not said which lie in which; no entry
    /// for a server without projects in projects.
    var openProjects: [String: Set<String>] {
        var open: [String: Set<String>] = [:]
        let servers = locked.compactMap { $0.isWorkspace(on: $0.serverId) ? $0.serverId : nil }
            + parentLinks.keys.filter { $0.hasPrefix(Self.privatePrefix) }.map { String($0.dropFirst(Self.privatePrefix.count)) }
            .filter(locksPrivate(on:))
        for serverId in Set(servers) {
            if let parents = parentLinks[Self.projectsKey(serverId)] {
                open[serverId] = Set(parents.keys.filter {
                    !hidesContentOutsideApp(.workspace(serverId: serverId, workspaceId: $0))
                })
            } else if serverHasPlaces(serverId) {
                open[serverId] = []
            }
        }
        return open
    }

    func publishRedaction() {
        PushRegistration.publishRedactionSnapshot(flags: locked, openProjects: openProjects)
    }

    // MARK: - Parent sessions

    /// Persists a child -> parent session link for `serverId` so list refreshes
    /// that prune a working subagent or cold starts before the server answers
    /// keep the parent session's lock intact.
    func rememberParent(serverId: String, childSessionId: String, parentSessionId: String?) {
        guard let parentSessionId else { return }
        rememberParentLinks(serverId: serverId, links: [(child: childSessionId, parent: parentSessionId)])
    }

    /// Persists every parent link present on `sessions` for `serverId` in one write.
    func rememberParents(serverId: String, sessions: [Session]) {
        let links = sessions.compactMap { session -> (child: String, parent: String)? in
            guard let parentId = session.parentSessionId, !parentId.isEmpty, parentId != session.id else { return nil }
            return (child: session.id, parent: parentId)
        }
        rememberParentLinks(serverId: serverId, links: links)
    }

    /// Persists a batch of `(child, parent)` links for `serverId` in one write and notifies observers if changed.
    /// A child whose new link names a deleted locked parent gets its own flag.
    func rememberParentLinks(serverId: String, links incoming: [(child: String, parent: String)]) {
        refreshStoredFlagsAfterProtectedData()
        guard !serverId.isEmpty else { return }
        let new = incoming.filter { child, parent in
            !child.isEmpty && !parent.isEmpty && child != parent
                && parentLinks[serverId]?[child] != parent
                && !isRecordedDeleted(serverId: serverId, sessionId: child)
        }
        guard !new.isEmpty else { return }
        let orphans = Set(new.filter { isRecordedDeleted(serverId: serverId, sessionId: $0.parent) }.map(\.child))
        if !orphans.isEmpty {
            var next = policyByHand
            addOwnLocks(to: orphans, serverId: serverId, in: &next)
            apply(next)
        }
        for (child, parent) in new { parentLinks[serverId, default: [:]][child] = parent }
        saveParentLinks()
        parentLinksVersion &+= 1
    }

    /// The remembered parent session id for `childSessionId` on `serverId`, if any.
    func knownParent(serverId: String, childSessionId: String) -> String? {
        guard let parentId = parentLinks[serverId]?[childSessionId], !parentId.hasPrefix(Self.deletedPrefix) else { return nil }
        return parentId
    }

    /// Whether `sessionId` was deleted and its lock went to its children.
    func isRecordedDeleted(serverId: String, sessionId: String) -> Bool {
        parentLinks[serverId]?[sessionId]?.hasPrefix(Self.deletedPrefix) == true
    }

    /// Whether a deleted session's lock may still reach a session this device has not seen on `serverId`.
    func hasDeletedRecord(on serverId: String) -> Bool {
        parentLinks[serverId]?.values.contains { $0.hasPrefix(Self.deletedPrefix) } == true
    }

    /// Records sessions whose lock went to their children. Written before this returns: a kill right
    /// after the delete must not lose what locks a child this device has not seen yet.
    private func recordDeleted(_ sessionIds: Set<String>, serverId: String) {
        guard !sessionIds.isEmpty else { return }
        var links = parentLinks[serverId] ?? [:]
        let record = Self.deletedPrefix + String(Int(Date().timeIntervalSince1970))
        for sessionId in sessionIds { links[sessionId] = record }
        let records = links.filter { $0.value.hasPrefix(Self.deletedPrefix) }
        if records.count > Self.deletedRecordLimit {
            let oldest = records.sorted { $0.value < $1.value }.prefix(records.count - Self.deletedRecordLimit)
            for (sessionId, _) in oldest { links.removeValue(forKey: sessionId) }
        }
        parentLinks[serverId] = links
        saveParentLinks(now: true)
    }

    /// After a server-wide session list, drops the links of sessions gone from the server: every
    /// `child -> parent` link that no session in `presentSessionIds`, no locked session, and no
    /// deleted session's record needs, as an ancestor or as a descendant.
    func pruneParentLinks(serverId: String, presentSessionIds: Set<String>) {
        refreshStoredFlagsAfterProtectedData()
        guard let links = parentLinks[serverId] else { return }
        var anchors = presentSessionIds
        for case .session(serverId, let sessionId) in flags { anchors.insert(sessionId) }
        for (sessionId, parentId) in links where parentId.hasPrefix(Self.deletedPrefix) { anchors.insert(sessionId) }
        var needed = anchors
        for id in anchors {
            var next = links[id]
            while let parentId = next, needed.insert(parentId).inserted { next = links[parentId] }
        }
        removeParentLinks(serverId: serverId) { child, _ in
            if needed.contains(child) { return false }
            var visited: Set<String> = [child]
            var next = links[child]
            while let parentId = next, visited.insert(parentId).inserted {
                if anchors.contains(parentId) { return false }
                next = links[parentId]
            }
            return true
        }
    }

    private func removeParentLinks(serverId: String, where isGone: (_ child: String, _ parent: String) -> Bool) {
        guard let links = parentLinks[serverId] else { return }
        let kept = links.filter { !isGone($0.key, $0.value) }
        guard kept.count != links.count else { return }
        parentLinks[serverId] = kept.isEmpty ? nil : kept
        saveParentLinks()
    }

    /// A session target from ids, filling workspace, parent sessions, and
    /// incognito state from the loaded session when the caller does not have it.
    func sessionTarget(serverId: String, sessionId: String, workspaceId: String? = nil) -> ScopedLockTarget {
        resolve(.session(
            serverId: serverId,
            workspaceId: workspaceId,
            sessionId: sessionId,
            isIncognito: false
        ))
    }

    /// The same for what shows what a session says, wherever it heard of it. `workspaceId` is only a word of
    /// it (`workspaceIsHint`), and no parent is taken from there: what the service learns, it keeps.
    /// `unplacedIn`: the surface, where nobody said the session's place (`ScopedLockTarget.unplacedIn`).
    func contentTarget(
        serverId: String, sessionId: String, workspaceId: String? = nil, unplacedIn surface: String? = nil
    ) -> ScopedLockTarget {
        var target = ScopedLockTarget.session(
            serverId: serverId, workspaceId: workspaceId, sessionId: sessionId, isIncognito: false
        )
        target.workspaceIsHint = true
        target.unplacedIn = surface
        return target
    }

    /// `target` with its session's workspace, parent chain, and Incognito state
    /// read from the loaded session now. A target captured when a screen opened
    /// names the workspace the session had then, and a refreshed record can move
    /// it. A session that is not loaded keeps the captured target.
    func current(_ target: ScopedLockTarget) -> ScopedLockTarget {
        resolve(target, prefersLiveWorkspace: true)
    }

    /// Everything above `target` that may hold a lock, as it is known now: the sessions above a session, and
    /// the projects above its project.
    private func resolve(_ target: ScopedLockTarget, prefersLiveWorkspace: Bool = false) -> ScopedLockTarget {
        var resolved = resolveSession(target, prefersLiveWorkspace: prefersLiveWorkspace)
        (resolved.outerWorkspaceIds, resolved.isPlaceUnknown) = ([], resolved.workspaceId == nil && target.isPlaceUnknown)
        // A file of the computer itself names no project.
        guard let workspaceId = resolved.workspaceId, !workspaceId.isEmpty, hasWorkspaceLock(on: resolved.serverId) else {
            return resolved
        }
        _ = parentLinksVersion
        if let parents = parentLinks[Self.projectsKey(resolved.serverId)] {
            (resolved.outerWorkspaceIds, resolved.isPlaceUnknown) = Self.above(workspaceId, in: parents)
        } else {
            resolved.isPlaceUnknown = serverHasPlaces(resolved.serverId)
        }
        return resolved
    }

    /// Resolves ancestor sessions (`parentSessionId`, outermost first) and missing
    /// workspace/incognito state from `sessionLookup` and persisted parent links, cycle-safe.
    private func resolveSession(_ target: ScopedLockTarget, prefersLiveWorkspace: Bool) -> ScopedLockTarget {
        guard let sessionId = target.sessionId else { return target }
        _ = parentLinksVersion
        let known = sessionLookup(target.serverId, sessionId)
        let liveWorkspace = known?.workspaceId.flatMap { $0.isEmpty ? nil : $0 }
        var workspaceId = prefersLiveWorkspace || target.workspaceIsHint ? (liveWorkspace ?? target.workspaceId) : (target.workspaceId ?? liveWorkspace)
        var isIncognito = target.isIncognito || known?.ephemeral == true

        var didLearn = false
        var inheritsDeletedLock = false
        func stageLink(child: String, parent: String) {
            guard !target.serverId.isEmpty, !child.isEmpty, !parent.isEmpty, child != parent else { return }
            guard parentLinks[target.serverId]?[child] != parent,
                  !isRecordedDeleted(serverId: target.serverId, sessionId: child) else { return }
            if isRecordedDeleted(serverId: target.serverId, sessionId: parent) {
                // Locked at once; the flag itself waits a turn, because a render may be reading this.
                inheritsDeletedLock = true
                Task { @MainActor [weak self] in
                    self?.rememberParent(serverId: target.serverId, childSessionId: child, parentSessionId: parent)
                }
                return
            }
            var links = parentLinks[target.serverId] ?? [:]
            links[child] = parent
            parentLinks[target.serverId] = links
            didLearn = true
        }

        var visited: Set<String> = [sessionId]
        var ancestorsInnerToOuter: [String] = []
        var nextParentId: String? = known?.parentSessionId.flatMap { $0.isEmpty ? nil : $0 }
        if let directParent = nextParentId {
            stageLink(child: sessionId, parent: directParent)
        } else if let directParent = target.parentSessionIds.last, !directParent.isEmpty, directParent != sessionId {
            stageLink(child: sessionId, parent: directParent)
            for parentId in target.parentSessionIds.reversed() where !parentId.isEmpty && visited.insert(parentId).inserted {
                ancestorsInnerToOuter.append(parentId)
                if let parentSession = sessionLookup(target.serverId, parentId) {
                    if workspaceId == nil, let ws = parentSession.workspaceId, !ws.isEmpty { workspaceId = ws }
                    if parentSession.ephemeral == true { isIncognito = true }
                    let grand = parentSession.parentSessionId.flatMap { $0.isEmpty ? nil : $0 }
                    if let grand { stageLink(child: parentId, parent: grand) }
                    nextParentId = grand ?? knownParent(serverId: target.serverId, childSessionId: parentId)
                } else {
                    nextParentId = knownParent(serverId: target.serverId, childSessionId: parentId)
                }
            }
        } else {
            nextParentId = knownParent(serverId: target.serverId, childSessionId: sessionId)
        }
        while let parentId = nextParentId, !parentId.isEmpty, visited.insert(parentId).inserted {
            ancestorsInnerToOuter.append(parentId)
            if let parentSession = sessionLookup(target.serverId, parentId) {
                if workspaceId == nil, let ws = parentSession.workspaceId, !ws.isEmpty { workspaceId = ws }
                if parentSession.ephemeral == true { isIncognito = true }
                let grand = parentSession.parentSessionId.flatMap { $0.isEmpty ? nil : $0 }
                if let grand { stageLink(child: parentId, parent: grand) }
                nextParentId = grand ?? knownParent(serverId: target.serverId, childSessionId: parentId)
            } else {
                nextParentId = knownParent(serverId: target.serverId, childSessionId: parentId)
            }
        }
        if didLearn { saveParentLinks() }

        var resolved = ScopedLockTarget.session(
            serverId: target.serverId,
            workspaceId: workspaceId,
            sessionId: sessionId,
            parentSessionIds: ancestorsInnerToOuter.reversed(),
            isIncognito: isIncognito
        )
        resolved.inheritsDeletedLock = inheritsDeletedLock
        resolved.workspaceIsHint = target.workspaceIsHint
        resolved.unplacedIn = known == nil && workspaceId == nil ? target.unplacedIn : nil
        resolved.others = target.others
        return resolved
    }

    /// Content whose scope is unknown might be locked: some lock exists, or
    /// App Lock is on (Incognito sessions are locked then).
    var mayLockUnknownScope: Bool {
        !locked.isEmpty || appLock.isEnabled
    }

    /// Something gated was unlocked in this generation, so locked content may
    /// be on screen or playing right now.
    var hasOpenUnlock: Bool {
        let generation = appLock.scopedUnlockGeneration
        return unlocks.values.contains(generation)
    }

    /// A scene going inactive (app switcher, Control Center) covers itself
    /// while an unlock is open, so the switcher snapshot never holds locked
    /// content. Not while a device-auth sheet is up: that sheet makes the
    /// scene inactive too.
    var obscuresInactiveScenes: Bool {
        hasOpenUnlock && !isAuthenticating && !appLock.isAuthenticating
    }

    // MARK: - Gates

    /// Whether a device authentication for a scope can run at all. App Lock on
    /// with no passcode refuses every scope (`authenticateScopedUnlock`), so a
    /// cover says what to change instead of offering an Unlock that must fail.
    var canAuthenticate: Bool {
        !appLock.isEnabled || appLock.isAvailable
    }

    /// What the device offers for that authentication, which the cover names
    /// on its button ("Unlock with Face ID").
    var authenticationMethod: DeviceOwnerAuthentication.Method {
        appLock.method
    }

    /// Device authentication for `target` unless it is already reachable.
    /// Success unlocks every gated scope in its chain for this generation, and
    /// every lock that may hold it while its place is unknown.
    func authorize(_ target: ScopedLockTarget) async -> Bool {
        refreshStoredFlagsAfterProtectedData()
        let named = ([target] + target.others).map { resolve($0) }
        let current = policy
        let locked = named.filter { current.access($0) == .locked }
        // The prompt says the widest of them, and its success opens them all.
        guard let widest = locked.min(by: { Self.breadth(of: $0, in: current) < Self.breadth(of: $1, in: current) }) else { return true }
        guard !locked.contains(where: \.isHomeUnknown) else { return false }
        // One prompt at a time. A request that arrives while a prompt is up
        // (several loaders for one screen) waits for it and opens only if
        // that unlock covers it.
        if let authorization {
            await authorization.value
            return !isLocked(target)
        }
        guard !isAuthenticating else { return false }
        let generation = current.generation
        let reason = Self.reason(for: widest, policy: current, serverHasPlaces: serverHasPlaces)
        let task = Task { @MainActor in
            isAuthenticating = true
            defer { isAuthenticating = false }
            guard await appLock.authenticateScopedUnlock(reason: reason) else { return }
            var next = policy
            for target in named { next.recordUnlock(target, generation: generation) }
            unlocks = next.unlocks
        }
        authorization = task
        await task.value
        authorization = nil
        // Oppi left the foreground or locked during the prompt: that unlock
        // belongs to an ended generation.
        return !isLocked(target)
    }

    /// Synchronous gate for navigation: true when `target` is reachable now.
    /// Otherwise asks for authentication and calls `onUnlock` after success;
    /// cancel or failure leaves the caller where it was.
    func gate(_ target: ScopedLockTarget, onUnlock: @escaping @MainActor () -> Void) -> Bool {
        refreshStoredFlagsAfterProtectedData()
        let target = resolve(target)
        guard isLocked(target) else { return true }
        Task { @MainActor in
            if await authorize(target) { onUnlock() }
        }
        return false
    }

    /// This device just created the session: it stays open for this
    /// generation even when it is gated (Incognito while App Lock is on).
    func noteCreated(_ target: ScopedLockTarget) {
        unlocks[target.scope] = appLock.scopedUnlockGeneration
    }

    // MARK: - Changing locks

    /// Turning a lock on never asks. `unlockedForNow` keeps the item open for
    /// the current generation when the user locks it from inside (settings).
    /// `workspaceId` is a session's workspace, kept for workspace deletion.
    func lock(_ scope: ScopedLockScope, workspaceId: String? = nil, unlockedForNow: Bool = false) {
        refreshStoredFlagsAfterProtectedData()
        guard !flags.contains(scope) else { return }
        flags.insert(scope)
        if case .session = scope, let workspaceId, !workspaceId.isEmpty {
            sessionWorkspaceIds[scope] = workspaceId
        }
        if unlockedForNow {
            unlocks[scope] = appLock.scopedUnlockGeneration
        } else if privateScopes.contains(scope) {
            // Open for now as a Private one, it closes as any other.
            unlocks.removeValue(forKey: scope)
        }
        save()
        didLock(scope)
        if scope.isWorkspace(on: scope.serverId) { followLockedProjects(scope.serverId) }
    }

    /// Turning a lock off always asks for device authentication.
    @discardableResult
    func removeLock(_ scope: ScopedLockScope) async -> Bool {
        refreshStoredFlagsAfterProtectedData()
        guard flags.contains(scope), !isAuthenticating else { return !flags.contains(scope) }
        isAuthenticating = true
        defer { isAuthenticating = false }
        guard await appLock.authenticateScopedUnlock(reason: Self.removeReason(for: scope, serverHasPlaces: serverHasPlaces)) else { return false }
        flags.remove(scope)
        if !privateScopes.contains(scope) { unlocks.removeValue(forKey: scope) }
        sessionWorkspaceIds.removeValue(forKey: scope)
        save()
        if scope.isWorkspace(on: scope.serverId) { followLockedProjects(scope.serverId) }
        return true
    }

    // MARK: - Cleanup

    func forgetServer(_ serverId: String) {
        refreshStoredFlagsAfterProtectedData()
        let forgotten = [serverId, Self.projectsKey(serverId), Self.privateKey(serverId)].compactMap { parentLinks.removeValue(forKey: $0) }
        if !forgotten.isEmpty {
            saveParentLinks()
        }
        var next = policyByHand
        next.forgetServer(serverId)
        privateScopes = privateScopes.filter { $0.serverId != serverId }
        apply(next)
        publishRedaction()
    }

    /// The sessions locked while recorded in the workspace. One that is loaded and names another
    /// workspace has moved: it is not among them, and its record follows it.
    func lockedSessionIds(serverId: String, workspaceId: String) -> Set<String> {
        refreshStoredFlagsAfterProtectedData()
        var sessionIds: Set<String> = []
        var moved: [ScopedLockScope: String] = [:]
        for (scope, recorded) in sessionWorkspaceIds where recorded == workspaceId {
            guard case .session(serverId, let id) = scope else { continue }
            if let current = sessionLookup(serverId, id)?.workspaceId, !current.isEmpty, current != workspaceId {
                moved[scope] = current
            } else {
                sessionIds.insert(id)
            }
        }
        if !moved.isEmpty {
            sessionWorkspaceIds.merge(moved) { _, current in current }
            save()
        }
        return sessionIds
    }

    /// Also forgets the workspace's sessions: every session locked while
    /// recorded in it, plus the listed ids the device still has for it.
    /// A child in another workspace that was locked through one of them gets
    /// its own lock flag in the same save.
    /// `hadIncognito`: one of its sessions was Incognito, which only a loaded record says.
    func forgetWorkspace(
        serverId: String, workspaceId: String, sessionIds: [String] = [], hadIncognito: Bool = false
    ) {
        let removedSessionIds = lockedSessionIds(serverId: serverId, workspaceId: workspaceId).union(sessionIds)
        var handedOn: Set<String> = []
        if flags.contains(where: { if case .session(serverId, _) = $0 { true } else { false } }) {
            handedOn = removedSessionIds.filter { hasSessionFlag(sessionTarget(serverId: serverId, sessionId: $0)) }
        }
        var orphans: Set<String> = []
        var isUnderIncognito = hadIncognito
        for (child, parent) in parentLinks[serverId] ?? [:]
            where removedSessionIds.contains(parent) && !removedSessionIds.contains(child) {
            if handedOn.contains(parent) {
                orphans.insert(child)
            } else if !isUnderIncognito {
                isUnderIncognito = sessionTarget(serverId: serverId, sessionId: parent).isIncognito
            }
        }
        var next = policyByHand
        addOwnLocks(to: orphans, serverId: serverId, in: &next)
        next.forget([ScopedLockScope.workspace(serverId: serverId, workspaceId: workspaceId)]
            + removedSessionIds.map { ScopedLockScope.session(serverId: serverId, sessionId: $0) })
        apply(next)
        recordDeleted(handedOn, serverId: serverId)
        // As in `forgetSession`.
        if isUnderIncognito { return }
        let unlocked = removedSessionIds.subtracting(handedOn)
        removeParentLinks(serverId: serverId) { unlocked.contains($0) || unlocked.contains($1) }
    }

    /// Forgets a truly deleted session's own lock flag and parent links.
    /// If the deleted session or any session ancestor above it carries a lock,
    /// each direct child (loaded or known from stored links) receives its own
    /// lock flag in the same save so it stays locked and offers Unlock on its own row.
    /// Incognito is not a flag: children of an ended Incognito session get none.
    func forgetSession(
        serverId: String,
        sessionId: String,
        parentSessionId: String? = nil,
        directChildren: [Session] = []
    ) {
        refreshStoredFlagsAfterProtectedData()
        rememberParent(serverId: serverId, childSessionId: sessionId, parentSessionId: parentSessionId)
        let target = sessionTarget(serverId: serverId, sessionId: sessionId)
        let handsOnLock = hasSessionFlag(target)
        if handsOnLock { rememberParents(serverId: serverId, sessions: directChildren) }
        var next = policyByHand
        if handsOnLock {
            let childIds = (parentLinks[serverId] ?? [:]).filter { $0.value == sessionId }.keys
            addOwnLocks(to: Set(childIds), serverId: serverId, in: &next)
        }
        next.forget([ScopedLockScope.session(serverId: serverId, sessionId: sessionId)])
        // Flags are stored before the links change: a kill in between leaves a stale link, never an unlocked child.
        apply(next)
        if handsOnLock {
            recordDeleted([sessionId], serverId: serverId)
            return
        }
        // Children under a running Incognito session stay gated through these links until it ends;
        // a later session list prunes them. A repeated delete keeps the record of the first.
        if target.isIncognito || isRecordedDeleted(serverId: serverId, sessionId: sessionId) { return }
        removeParentLinks(serverId: serverId) { $0 == sessionId || $1 == sessionId }
    }

    /// Flags each session on its own. One that is open through its parent now stays open for this
    /// generation, so a chat on screen is not covered because its parent was deleted.
    private func addOwnLocks(to sessionIds: Set<String>, serverId: String, in next: inout ScopedLockPolicy) {
        for sessionId in sessionIds {
            let scope = ScopedLockScope.session(serverId: serverId, sessionId: sessionId)
            if access(sessionTarget(serverId: serverId, sessionId: sessionId)) == .unlocked {
                next.unlocks[scope] = next.generation
            }
            next.flags.insert(scope)
            if let workspaceId = sessionLookup(serverId, sessionId)?.workspaceId, !workspaceId.isEmpty {
                sessionWorkspaceIds[scope] = workspaceId
            }
        }
    }

    /// Whether `target`'s session or a session above it carries a lock flag of its own, or is about to.
    private func hasSessionFlag(_ target: ScopedLockTarget) -> Bool {
        target.inheritsDeletedLock || target.chain.contains { scope in
            if case .session = scope { return flags.contains(scope) }
            return false
        }
    }

    // MARK: - Private

    private func apply(_ next: ScopedLockPolicy) {
        unlocks = next.unlocks
        guard next.flags != flags else { return }
        flags = next.flags
        sessionWorkspaceIds = sessionWorkspaceIds.filter { next.flags.contains($0.key) }
        save()
    }

    /// One stored lock flag.
    private struct StoredFlag: Codable {
        let scope: ScopedLockScope
        let workspaceId: String?
    }

    private func save() {
        let stored = flags.map { StoredFlag(scope: $0, workspaceId: sessionWorkspaceIds[$0]) }
        defaults.set(try? JSONEncoder().encode(stored), forKey: Self.flagsKey)
        // The Notification Service Extension redacts pushes for locked scopes.
        publishRedaction()
    }

    private static func loadFlags(from defaults: UserDefaults) -> [StoredFlag] {
        guard let data = defaults.data(forKey: flagsKey),
              let stored = try? JSONDecoder().decode([StoredFlag].self, from: data) else { return [] }
        return stored
    }

    /// Encodes off the main thread; only the newest snapshot is written. Links learned before the
    /// stored ones could be read wait for `refreshStoredFlagsAfterProtectedData`.
    ///
    /// `now` writes on this thread. It must not wait for the queue instead: a preferences write there
    /// waits for the main thread when anything observes `UserDefaults` on the main queue.
    private func saveParentLinks(now: Bool = false) {
        guard !flagsMayBeUnread else { return }
        let snapshot = parentLinks
        let key = Self.parentLinksKey
        nonisolated(unsafe) let targetDefaults = defaults
        let newest = parentLinksToStore
        let generation = newest.withLock { state -> UInt64 in
            state = (state.generation &+ 1, snapshot)
            return state.generation
        }
        if now {
            targetDefaults.set(try? JSONEncoder().encode(snapshot), forKey: key)
            return
        }
        Self.parentLinksWriteQueue.async {
            guard generation == newest.withLock({ $0.generation }) else { return }
            var written: UInt64
            repeat {
                let state = newest.withLock { $0 }
                targetDefaults.set(try? JSONEncoder().encode(state.links), forKey: key)
                written = state.generation
            } while written != newest.withLock({ $0.generation })
        }
    }

    private static func loadParentLinks(from defaults: UserDefaults) -> [String: [String: String]] {
        nonisolated(unsafe) let sourceDefaults = defaults
        let key = Self.parentLinksKey
        return parentLinksWriteQueue.sync {
            guard let data = sourceDefaults.data(forKey: key),
                  let stored = try? JSONDecoder().decode([String: [String: String]].self, from: data) else { return [:] }
            return stored
        }
    }

    private static func breadth(of target: ScopedLockTarget, in policy: ScopedLockPolicy) -> Int {
        switch policy.gatedScopes(target).first {
        case .server: 0
        // It opens every locked project of the server.
        case _ where policy.isHeldByUnknown(target): 1
        case .workspace: 2
        case .session, nil: 3
        }
    }

    private static func reason(
        for target: ScopedLockTarget,
        policy: ScopedLockPolicy,
        serverHasPlaces: @MainActor (_ serverId: String) -> Bool
    ) -> String {
        switch policy.gatedScopes(target).first {
        case let scope? where scope == target.unplacedScope:
            String(localized: "Unlock everything on this page whose project Oppi can\u{2019}t tell")
        case .server: String(localized: "Unlock this server")
        // It opens each of them, so it says so.
        case _ where policy.isHeldByUnknown(target): String(localized: "Unlock this server\u{2019}s locked projects")
        case .workspace(let serverId, _):
            if serverHasPlaces(serverId) { String(localized: "Unlock this project") } else { String(localized: "Unlock this workspace") }
        case .session, nil: String(localized: "Unlock this session")
        }
    }

    private static func removeReason(
        for scope: ScopedLockScope,
        serverHasPlaces: @MainActor (_ serverId: String) -> Bool
    ) -> String {
        switch scope {
        case .server: String(localized: "Remove the lock from this server")
        case .workspace(let serverId, _):
            if serverHasPlaces(serverId) {
                String(localized: "Remove the lock from this project")
            } else {
                String(localized: "Remove the lock from this workspace")
            }
        case .session: String(localized: "Remove the lock from this session")
        }
    }

    /// A new lock: delivered ask and `done` notifications may show its question
    /// text or session name; they follow the lock now. The Live Activity shows
    /// counts only.
    static func clearContentShownBeforeLock(_ scope: ScopedLockScope) {
        AttentionNotificationService.shared.removeLockSensitiveNotifications()
        if case .server(let serverId) = scope {
            AttentionNotificationService.shared.removePairingNotifications(serverId: serverId)
        }
    }
}
