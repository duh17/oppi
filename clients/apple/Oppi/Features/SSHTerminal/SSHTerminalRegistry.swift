import Foundation
import Observation
import os
import UIKit

/// When a terminal opens and ends, and why: no host, user, or folder.
private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "SSHTerminal")

/// Owns every live SSH terminal for the app, so a terminal outlives the screen
/// that opened it.
///
/// Lifetime of a terminal:
/// - It starts when a connect opens its shell (`adopt`). Leaving the screen
///   (Back, another tab, another session) does not touch it; showing that host's
///   terminal again attaches to the same channel and grid.
/// - It ends on Disconnect, when the remote shell or connection ends, when the
///   saved host is edited or deleted, and when the background grace ends.
///
/// Bound: one terminal per saved host profile and folder. A host's plain
/// terminal (the login shell or Run on Connect command) is its own terminal,
/// and every "open terminal here" folder is another, so opening a folder shell
/// never types into or replaces the host's terminal. At most as many terminals
/// as saved hosts plus folders opened. Connecting an identity that already has
/// one replaces it. Terminals that ended are dropped at once; none is kept for
/// a closed shell.
///
/// Background: when Oppi enters the background with a live terminal, they keep
/// running and reading output for `backgroundGrace` under a background task.
/// Returning in time changes nothing. Otherwise, when the grace ends or iOS
/// calls the expiration handler, every terminal closes with "Oppi went to the
/// background." (`closedForBackground`) before the process can suspend. A terminal
/// that is on screen then reconnects on return.
///
/// A connect still in flight when Oppi enters the background is cancelled
/// (`track`), and a connect that finishes while Oppi is in the background with
/// no grace running is discarded (`adopt`): a live SSH session must never be
/// left for iOS to suspend.

/// Which terminal a saved host holds: its plain one, one that started in a
/// folder ("Open Terminal here"), or a Rex session on that host. Nil `folder`
/// and `rexSession` is the host's own terminal.
struct SSHTerminalIdentity: Hashable, Sendable {
    let profileID: UUID
    let folder: String?
    /// The Rex session (its ID) the terminal shows instead of a shell. A
    /// terminal stands for the whole session and moves between its panes, so
    /// the pane is not part of what identifies it.
    var rexSession: String? = nil
}

extension SSHTerminalProfile {
    /// The terminal screen's name for the host: `user@host`, then the folder
    /// of a folder terminal as stored (`~` is the host's home, not this one's),
    /// or the Rex pane's name.
    func terminalLabel(folder: String?, rexPane: RexPaneTarget? = nil) -> String {
        if let rexPane { return endpointLabel + " \u{00B7} Rex \u{00B7} " + rexPane.label }
        guard let folder else { return endpointLabel }
        return endpointLabel + " \u{00B7} " + folder
    }
}

@MainActor @Observable
final class SSHTerminalRegistry {
    static let shared = SSHTerminalRegistry()
    /// Shorter than the roughly 30 seconds iOS usually grants a background task.
    static let backgroundGrace: Duration = .seconds(25)

    struct Terminal {
        /// What the shell was opened with. Only its saved-password flags change
        /// while it is live (`reconcile`).
        fileprivate(set) var profile: SSHTerminalProfile
        /// The folder this shell started in, or nil for the host's plain terminal.
        let folder: String?
        /// What the folder terminal runs instead of the plain login shell
        /// (the tmux attach command), so a Reconnect from any screen showing
        /// this terminal starts the same thing. Nil for the plain shell.
        let folderCommand: String?
        /// The Rex pane this terminal opened on, nil for a shell.
        let rexPane: RexPaneTarget?
        let channel: SSHTerminalChannel
        fileprivate let tasks: [Task<Void, Never>]

        /// The Rex pane on screen now: a Rex terminal moves between its
        /// session's panes. Nil for a shell.
        @MainActor var shownRexPane: RexPaneTarget? { channel.rex?.shownTarget ?? rexPane }
    }

    private struct Attempt {
        let task: Task<Void, Never>
        /// Runs when Oppi entering the background cancels this connect.
        let ended: @MainActor () -> Void
    }

    private var terminals: [SSHTerminalIdentity: Terminal] = [:]
    @ObservationIgnored private var attempts: [UUID: Attempt] = [:]
    @ObservationIgnored private var inBackground = false
    /// Keeps live terminals running for the grace period.
    @ObservationIgnored private let window: BackgroundTaskWindow
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let dictationDraftStore: SSHTerminalDictationDraftStore

    init(
        backgroundTasks: any AppBackgroundTasks = UIApplicationBackgroundTasks(name: "oppi.ssh.terminal.grace"),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        dictationDraftStore: SSHTerminalDictationDraftStore = .shared
    ) {
        self.window = BackgroundTaskWindow(backgroundTasks: backgroundTasks)
        self.sleep = sleep
        self.dictationDraftStore = dictationDraftStore
    }

    /// Registers a connect in flight under `id`. Oppi entering the background
    /// cancels it and calls `ended`. The connect calls `untrack` when it
    /// finishes.
    func track(attempt id: UUID, task: Task<Void, Never>, ended: @escaping @MainActor () -> Void) {
        attempts[id] = Attempt(task: task, ended: ended)
    }

    func untrack(attempt id: UUID) { attempts[id] = nil }

    /// The connected plain terminal for a saved host, if any.
    func terminal(for profileID: UUID) -> Terminal? { terminal(for: profileID, folder: nil) }

    /// The connected terminal for a saved host in `folder` (nil: the host's
    /// own), or showing `rexPane`'s session.
    func terminal(for profileID: UUID, folder: String?, rexPane: RexPaneTarget? = nil) -> Terminal? {
        let identity = SSHTerminalIdentity(profileID: profileID, folder: folder, rexSession: rexPane?.sessionID)
        guard let terminal = terminals[identity], terminal.channel.connected else { return nil }
        return terminal
    }

    /// Every connected terminal of `profileID`, the plain one first, then
    /// folder terminals in folder order.
    func terminals(for profileID: UUID) -> [Terminal] {
        terminals.values
            .filter { $0.profile.id == profileID && $0.channel.connected }
            .sorted { lhs, rhs in
                switch (lhs.folder, rhs.folder) {
                case (nil, nil): false
                case (nil, _): true
                case (_, nil): false
                case let (left?, right?): left < right
                }
            }
    }

    /// Every connected terminal, for the switcher: hosts in label order, each
    /// host's own terminal first, then its folders in folder order, then its
    /// Rex sessions by ID (a swipe renames the pane, and must not reorder the list).
    func openTerminals() -> [Terminal] {
        terminals.values
            .filter { $0.channel.connected }
            .sorted { lhs, rhs in
                let left = lhs.profile.endpointLabel, right = rhs.profile.endpointLabel
                if left != right { return left < right }
                if lhs.profile.id != rhs.profile.id { return lhs.profile.id.uuidString < rhs.profile.id.uuidString }
                switch (lhs.rexPane, rhs.rexPane) {
                case (nil, .some): return true
                case (.some, nil): return false
                case let (a?, b?): return a.sessionID < b.sessionID
                case (nil, nil): break
                }
                switch (lhs.folder, rhs.folder) {
                case (nil, _): return rhs.folder != nil
                case (_, nil): return false
                case let (a?, b?): return a < b
                }
            }
    }

    func isLive(_ profileID: UUID) -> Bool { terminal(for: profileID) != nil }

    /// Whether the registry currently holds a live terminal for `identity`.
    func hasTerminal(for identity: SSHTerminalIdentity) -> Bool {
        terminals[identity] != nil
    }

    /// Drops dictation drafts for `identity` when the registry no longer holds
    /// a terminal for `identity` (e.g. leaving after Disconnect or a drop).
    func clearDictationDraftsIfUnheld(for identity: SSHTerminalIdentity) {
        guard terminals[identity] == nil else { return }
        dictationDraftStore.clearTerminal(identity)
    }

    /// Whether the registry holds this channel, connected or not yet dropped.
    func holds(_ channel: SSHTerminalChannel) -> Bool {
        terminals.values.contains { $0.channel === channel }
    }

    /// Takes over a channel whose shell just opened. Its output is read here
    /// from now on, whichever screen is showing.
    ///
    /// Refused (the channel is closed, its reason says why) while Oppi is in the
    /// background with no grace running: nothing would close that session before
    /// iOS suspends the process.
    @discardableResult
    func adopt(
        _ channel: SSHTerminalChannel,
        profile: SSHTerminalProfile,
        folder: String? = nil,
        folderCommand: String? = nil,
        rexPane: RexPaneTarget? = nil,
        queue: SSHTerminalEventQueue
    ) -> Bool {
        guard !inBackground || window.isActive else {
            queue.finish()
            channel.closeForBackground()
            return false
        }
        let identity = SSHTerminalIdentity(profileID: profile.id, folder: folder, rexSession: rexPane?.sessionID)
        // Reconnecting replaces the channel under the same identity: keep any waiting dictation draft.
        close(identity, reason: "Replaced by a new connection.", clearDrafts: false)
        let consumer = Task { [weak self] in
            await channel.consume(queue)
            self?.release(channel)
        }
        // The screen's network watch ends with the screen; this one lasts as long as the terminal.
        let watcher = Task { await channel.watchNetwork() }
        terminals[identity] = Terminal(
            profile: profile, folder: folder, folderCommand: folderCommand, rexPane: rexPane,
            channel: channel, tasks: [consumer, watcher]
        )
        logger.notice("Terminal opened; \(self.terminals.count, privacy: .public) live")
        return true
    }

    /// Ends the terminal on `channel`, whichever identity holds it: the screen
    /// that showed it is gone and nothing returns to it.
    func close(_ channel: SSHTerminalChannel, reason: String) {
        guard let identity = terminals.first(where: { $0.value.channel === channel })?.key else { return }
        close(identity, reason: reason)
    }

    /// Ends one terminal: a host's plain one (`folder` nil) or one folder's.
    func close(_ profileID: UUID, folder: String? = nil, reason: String) {
        close(SSHTerminalIdentity(profileID: profileID, folder: folder), reason: reason)
    }

    private func close(_ identity: SSHTerminalIdentity, reason: String, clearDrafts: Bool = true) {
        guard let terminal = terminals.removeValue(forKey: identity) else {
            if clearDrafts {
                dictationDraftStore.clearTerminal(identity)
            }
            return
        }
        terminal.tasks.forEach { $0.cancel() }
        terminal.channel.close(reason: reason)
        if clearDrafts {
            dictationDraftStore.clearTerminal(identity)
        }
        logger.notice("Terminal closed: \(reason, privacy: .public); \(self.terminals.count, privacy: .public) live")
    }

    /// Ends every terminal the registry holds, including one whose channel has
    /// already dropped but is not released yet, so its tasks stop too.
    func closeAll(reason: String) {
        for identity in Array(terminals.keys) { close(identity, reason: reason) }
    }

    /// Ends every terminal of `profileID`: the plain one and every folder.
    func closeAllTerminals(of profileID: UUID, reason: String) {
        for identity in terminals.keys where identity.profileID == profileID {
            close(identity, reason: reason)
        }
    }

    /// A save of `saved`. Terminals opened with other connection settings (host,
    /// port, user, sign-in, Run on Connect) no longer match the host, wherever
    /// they started, and end. A save that only adds or removes a saved password
    /// leaves the shell alone and updates what the terminal knows, so Fill
    /// Password appears or goes without a reconnect.
    func reconcile(saved: SSHTerminalProfile) {
        for (identity, terminal) in terminals where identity.profileID == saved.id {
            if terminal.profile.sameConnection(as: saved) {
                terminals[identity]?.profile = saved
            } else {
                close(identity, reason: "The host was edited.")
            }
        }
    }

    /// The profile the live terminal on `channel` runs with, kept current by
    /// `reconcile`. Nil when the registry does not hold the channel.
    func profile(of channel: SSHTerminalChannel) -> SSHTerminalProfile? {
        terminals.values.first { $0.channel === channel }?.profile
    }

    private func release(_ channel: SSHTerminalChannel) {
        guard let identity = terminals.first(where: { $0.value.channel === channel })?.key,
              let terminal = terminals.removeValue(forKey: identity) else { return }
        terminal.tasks.forEach { $0.cancel() }
        if channel.ended || !channel.hasScreen {
            dictationDraftStore.clearTerminal(identity)
        }
        logger.notice("Terminal ended: \(channel.reason); \(self.terminals.count, privacy: .public) live")
    }

    // MARK: - Background grace

    /// Oppi entered the background. A connect in flight is cancelled; live
    /// terminals keep running and reading for the grace period.
    func appDidEnterBackground() {
        inBackground = true
        let pending = attempts
        attempts.removeAll()
        for attempt in pending.values {
            attempt.task.cancel()
            attempt.ended()
        }
        guard !window.isActive, terminals.values.contains(where: { $0.channel.connected }) else { return }
        guard let epoch = window.begin(onExpired: { [weak self] in self?.graceExpired() }) else {
            // Without a background task there is no grace: close before suspension.
            closeAllForBackground()
            return
        }
        timer = Task { [weak self, sleep] in
            do { try await sleep(Self.backgroundGrace) } catch { return }
            await self?.graceElapsed(epoch)
        }
    }

    /// Oppi is active again. Within the grace nothing closed, so nothing reconnects.
    func appDidBecomeActive() {
        inBackground = false
        timer?.cancel()
        timer = nil
        window.endCurrent()
    }

    /// The grace ran out while iOS still allows the process to run: let the
    /// connections finish closing before the background task ends.
    private func graceElapsed(_ epoch: Int) async {
        guard window.isCurrent(epoch) else { return }
        for task in closeAllForBackground() { await task.value }
        window.end(epoch)
    }

    /// iOS is about to suspend: close now, on the wire; the window then ends
    /// the task. The handler cannot wait.
    private func graceExpired() {
        timer?.cancel()
        timer = nil
        closeAllForBackground()
    }

    @discardableResult
    private func closeAllForBackground() -> [Task<Void, Never>] {
        var teardowns = [Task<Void, Never>]()
        for (identity, terminal) in terminals {
            terminals[identity] = nil
            terminal.tasks.forEach { $0.cancel() }
            terminal.channel.closeForBackground()
            if !terminal.channel.hasScreen {
                dictationDraftStore.clearTerminal(identity)
            }
            if let teardown = terminal.channel.teardown { teardowns.append(teardown) }
        }
        return teardowns
    }
}
