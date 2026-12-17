// ActivityKit's `Activity` is unavailable to Mac Catalyst in the SDK the app builds
// with; the Mac build gets the type at the end of this file instead.
#if !targetEnvironment(macCatalyst)
import ActivityKit
import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LiveActivity")

/// Oppi's Live Activity: one card per server whose card is on (`LiveActivitySettings`) for all
/// its agents: how many threads (a top-level session with its subagents) work, wait on you, and
/// finished, what has waited longest, and a timer the phone counts (`LiveActivityBoard`).
///
/// While Oppi runs it drives each card from the server's sessions, with the server's rules, so
/// the card says the same either way. While Oppi is closed, a server with push on drives the
/// same card through the relay (protocol/push/spec.md "Live Activity"); the server skips a
/// device that holds a live stream, so the two never drive the card at once. Every card is
/// requested with `pushType: .token`, and every card's update token, including those the relay
/// started, goes to `LiveActivityRelaySync`. Each update dims the card two hours on unless
/// another comes first, and going to the background pushes that out once more, since the server
/// counts its own two hours from when the app leaves.
///
/// A card the person dismissed stays away until that server's card is over: this app starts
/// none for it, and the relay, told through `LiveActivityRelaySync`, lets no server start one
/// until the server ends it. Dismissals survive the app being killed, and a dismissed card that
/// ActivityKit still lists when Oppi comes back counts as one.
@MainActor @Observable
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    typealias CardState = OppiActivityAttributes.ContentState

    /// Whether Settings allows Live Activities for Oppi.
    static var systemAllowsActivities: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }
    /// An ended card leaves the Lock Screen this long after it ends; the relay uses the same.
    static let dismissalDelay: TimeInterval = 30
    /// A card dims this long after its last update: the server's `LIVE_ACTIVITY_STALE_AFTER_SECONDS`.
    static let staleAfter: TimeInterval = 2 * 60 * 60
    /// Relevance among this phone's Oppi cards, as the relay sets it: one that waits on you leads.
    static func relevance(_ state: CardState) -> Double { state.needsYou > 0 ? 100 : 50 }

    /// The card of each synced server whose card is on, by server ID; no entry, no card.
    private(set) var cardByServer: [String: CardState] = [:]
    /// Each server's card model and the sessions it last folded.
    @ObservationIgnored private var boards: [String: LiveActivityBoard] = [:]
    @ObservationIgnored private var sessionsByServer: [String: [Session]] = [:]
    /// Folds a server's sessions again when its card would change on its own: a thread reaching
    /// its minute or finishing, or the "All done" running out.
    @ObservationIgnored private var wakes: [String: Task<Void, Never>] = [:]
    /// The card for each slot.
    private var activities: [String: Activity<OppiActivityAttributes>] = [:]
    /// The state this manager last sent each slot's card. ActivityKit's `content` is a
    /// synchronous call into the system, so `apply` compares against this instead. A card with
    /// no entry (adopted, or after a return to the foreground) gets one update.
    private var sentStates: [String: CardState] = [:]
    /// Token and state watchers, by activity ID.
    private var watchers: [String: Task<Void, Never>] = [:]
    private var systemObservers: [Task<Void, Never>] = []
    @ObservationIgnored private var dismissals: Dismissals {
        didSet {
            guard dismissals != oldValue else { return }
            dismissals.save(to: defaults)
            relaySync.setDismissed(dismissals.slots)
        }
    }

    /// Slots whose card the person dismissed: no new card until the counts reach zero.
    var dismissedSlots: Set<String> { dismissals.slots }

    private let isEnabled: @MainActor (String) -> Bool
    private let serverDrivesCard: @MainActor (String) -> Bool
    private let relaySync: LiveActivityRelaySync
    private let defaults: UserDefaults
    private let now: () -> Date

    init(
        isEnabled: @escaping @MainActor (String) -> Bool = { LiveActivitySettings.isEnabled(serverId: $0) },
        serverDrivesCard: @escaping @MainActor (String) -> Bool = { PushRegistration.isEnabled(serverId: $0) },
        relaySync: LiveActivityRelaySync = .shared,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.isEnabled = isEnabled
        self.serverDrivesCard = serverDrivesCard
        self.relaySync = relaySync
        self.defaults = defaults
        self.now = now
        // Before any card is requested: a dismissal from before the app was killed holds.
        dismissals = Dismissals.load(from: defaults)
        relaySync.setDismissed(dismissals.slots)
    }

    // MARK: - Dismissals

    /// Dismissed slots, and the IDs of the dismissed cards already counted, so a dismissed card
    /// ActivityKit still lists counts once.
    struct Dismissals: Codable, Equatable {
        var slots: Set<String> = []
        var activityIds: Set<String> = []

        private static let key = "\(AppIdentifiers.subsystem).liveActivity.dismissals"

        static func load(from defaults: UserDefaults) -> Self {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        }

        func save(to defaults: UserDefaults) {
            guard let data = try? JSONEncoder().encode(self) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    /// A card as ActivityKit lists it.
    struct ListedCard: Equatable {
        let id: String
        let slot: String
        let state: ActivityState
        let content: CardState
    }

    /// Listed cards the person dismissed that this app has not counted yet: dismissed while
    /// they showed work (one that says "All done" is ending anyway), with no live card for the
    /// slot since.
    static func uncountedDismissals(in listed: [ListedCard], counted: Set<String>) -> [ListedCard] {
        let live = Set(listed.filter { $0.state == .active || $0.state == .stale }.map(\.slot))
        return listed.filter { card in
            card.state == .dismissed && !card.content.isDone
                && !live.contains(card.slot) && !counted.contains(card.id)
        }
    }

    /// The person dismissed the card `activityId` for `slot`.
    func recordDismissal(slot: String, activityId: String) {
        dismissals.slots.insert(slot)
        dismissals.activityIds.insert(activityId)
    }

    // MARK: - Inputs

    /// The server's current sessions. `connectionId` is the server ID.
    func sync(connectionId serverId: String, sessions: [Session]) {
        guard isEnabled(serverId) else {
            forget(serverId)
            endCard(serverId: serverId)
            return
        }
        sessionsByServer[serverId] = sessions
        fold(serverId: serverId)
    }

    /// The app stopped following this server. A server with push on keeps the card current;
    /// otherwise nothing would, so it ends.
    func removeConnection(_ serverId: String) {
        forget(serverId)
        if !(isEnabled(serverId) && serverDrivesCard(serverId)) {
            endCard(serverId: serverId)
        }
    }

    /// The server stopped (This iPhone turned off): nothing keeps its card current, not even
    /// push, so the card ends. Its card setting stays.
    func serverStopped(_ serverId: String) {
        forget(serverId)
        endCard(serverId: serverId)
    }

    /// The server's card or push setting changed.
    func settingsChanged(serverId: String) {
        if !isEnabled(serverId) {
            forget(serverId)
            endCard(serverId: serverId)
        }
        relaySync.publish()
    }

    /// Every server's card setting may have changed at once (the Live Activity experiment):
    /// each card whose server's card is now off ends, and the relay learns the new state.
    /// A card that is on again starts from the server's next sync.
    func allSettingsChanged() {
        let held = activities.keys.compactMap { LiveActivitySettings.serverId(forSlot: $0, defaults: defaults) }
        for serverId in Set(sessionsByServer.keys).union(held) where !isEnabled(serverId) {
            forget(serverId)
            endCard(serverId: serverId)
        }
        relaySync.publish()
    }

    /// Oppi went to the background: from now on the server keeps the cards current, and it
    /// counts their two hours before they dim from now. Push each card's stale date out to match.
    func enterBackground() {
        let staleDate = now().addingTimeInterval(Self.staleAfter)
        for (slot, activity) in activities {
            guard let state = sentStates[slot] else { continue }
            nonisolated(unsafe) let detached = activity
            Task {
                await detached.update(
                    ActivityContent(state: state, staleDate: staleDate, relevanceScore: Self.relevance(state))
                )
            }
        }
    }

    // MARK: - Card model

    /// Fold the server's sessions into its card, apply it, and wake when it would change alone.
    private func fold(serverId: String) {
        var board = boards[serverId] ?? LiveActivityBoard()
        let state = board.observe(sessionsByServer[serverId] ?? [], serverId: serverId, now: now())
        boards[serverId] = board
        cardByServer[serverId] = state
        wakes.removeValue(forKey: serverId)?.cancel()
        if let wakeAt = board.nextChangeAt {
            let delay = max(0, wakeAt.timeIntervalSince(now()))
            wakes[serverId] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.sessionsByServer[serverId] != nil else { return }
                self.fold(serverId: serverId)
            }
        }
        apply(serverId: serverId)
    }

    private func forget(_ serverId: String) {
        sessionsByServer.removeValue(forKey: serverId)
        boards.removeValue(forKey: serverId)
        cardByServer.removeValue(forKey: serverId)
        wakes.removeValue(forKey: serverId)?.cancel()
    }

    /// Watch for cards the relay starts and for the push-to-start token. Call once at launch,
    /// including a background launch: iOS wakes Oppi so it can report a pushed card's token.
    func startObservingSystem() {
        guard systemObservers.isEmpty else { return }
        // The card's top line follows App Lock and scoped locks from this snapshot, which the
        // app otherwise writes only for push.
        PushRegistration.publishRedactionSnapshot()
        adoptExisting()
        systemObservers.append(Task { [weak self] in
            for await activity in Activity<OppiActivityAttributes>.activityUpdates {
                self?.adopt(activity)
            }
        })
        let relaySync = relaySync
        systemObservers.append(Task {
            for await token in Activity<OppiActivityAttributes>.pushToStartTokenUpdates {
                relaySync.setStartToken(token)
            }
        })
        // A state a relay had not accepted when the app was killed.
        relaySync.publish()
    }

    /// Back in the foreground: pick up cards started, ended, or dismissed while away, and send
    /// the relay any state it has not accepted.
    func recoverIfNeeded() {
        adoptExisting()
        // A relay may have moved the cards while away: send each card its state once more.
        // This runs inside the scene's activation update, where ActivityKit's blocking calls
        // can trip the scene-update watchdog, so the sends run after that update finishes, when
        // `AppScenePhase` has seen the activation. A scene that deactivated meanwhile starts no card.
        Task { @MainActor [weak self] in
            guard let self else { return }
            sentStates.removeAll()
            for serverId in sessionsByServer.keys { fold(serverId: serverId) }
        }
        relaySync.publish()
    }

    // MARK: - ActivityKit

    /// ActivityKit's authorization check and `Activity.request` block on a system queue, which
    /// deadlocks the launch scene update (watchdog 0x8BADF00D) while the scene is inactive, and a
    /// card cannot start in the background anyway. Until the scene is active, `apply` does not
    /// start a card; `recoverIfNeeded` applies every server then.
    private func apply(serverId: String) {
        guard sessionsByServer[serverId] != nil else { return }
        let slot = LiveActivitySettings.slot(serverId: serverId, defaults: defaults)
        guard let state = cardByServer[serverId] else {
            // The card is over: the dismissal with it.
            dismissals.slots.remove(slot)
            endCard(serverId: serverId)
            return
        }
        let content = ActivityContent(
            state: state,
            staleDate: now().addingTimeInterval(Self.staleAfter),
            relevanceScore: Self.relevance(state)
        )
        if let activity = activities[slot] {
            guard sentStates[slot] != state else { return }
            sentStates[slot] = state
            nonisolated(unsafe) let detached = activity
            Task { await detached.update(content) }
            return
        }
        // No card just to say "All done".
        guard !state.isDone, AppScenePhase.shared.phase == .active, !dismissals.slots.contains(slot),
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            let activity = try Activity.request(
                attributes: OppiActivityAttributes(slot: slot),
                content: content,
                pushType: .token
            )
            adopt(activity)
            sentStates[slot] = state
        } catch {
            logger.error("Live Activity request failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func endCard(serverId: String) {
        let slot = LiveActivitySettings.slot(serverId: serverId, defaults: defaults)
        let finished = sentStates.removeValue(forKey: slot)?.finished
        guard let activity = activities.removeValue(forKey: slot) else { return }
        end(activity, finished: finished, dismissal: .after(now().addingTimeInterval(Self.dismissalDelay)))
        relaySync.removeActivity(slot: slot)
    }

    /// End with nothing running or waiting, keeping what finished for the card's last seconds.
    private func end(
        _ activity: Activity<OppiActivityAttributes>,
        finished: Int? = nil,
        dismissal: ActivityUIDismissalPolicy
    ) {
        nonisolated(unsafe) let detached = activity
        let state = CardState(running: 0, needsYou: 0, finished: finished)
        Task { await detached.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: dismissal) }
    }

    /// Adopt every live card ActivityKit lists, count the dismissals that happened while Oppi
    /// was not running, and forget update tokens of cards that are gone.
    private func adoptExisting() {
        let listed = Activity<OppiActivityAttributes>.activities
        for activity in listed {
            adopt(activity)
        }
        let cards = listed.map {
            ListedCard(id: $0.id, slot: $0.attributes.slot, state: $0.activityState, content: $0.content.state)
        }
        for card in Self.uncountedDismissals(in: cards, counted: dismissals.activityIds)
            where LiveActivitySettings.serverId(forSlot: card.slot, defaults: defaults).map(isEnabled) == true {
            logger.info("Live Activity dismissed while Oppi was not running")
            recordDismissal(slot: card.slot, activityId: card.id)
        }
        // Only cards ActivityKit still lists can come back through it.
        dismissals.activityIds.formIntersection(cards.map(\.id))
        relaySync.keepActivities(slots: Set(activities.keys))
    }

    /// Track a card. A newer card for the same server replaces the one held: it is the one
    /// the relay just started.
    private func adopt(_ activity: Activity<OppiActivityAttributes>) {
        guard activity.activityState == .active || activity.activityState == .stale else { return }
        let slot = activity.attributes.slot
        guard LiveActivitySettings.serverId(forSlot: slot, defaults: defaults).map(isEnabled) == true else {
            // A card for a server whose card is off, or one this phone no longer knows.
            end(activity, dismissal: .immediate)
            return
        }
        let held = activities[slot]
        if held?.id == activity.id { return }
        if dismissals.slots.contains(slot) {
            guard relaySync.relayHoldsDismissal(slot) else {
                // A relay started it before it held the dismissal, or while it may be changing.
                end(activity, dismissal: .immediate)
                return
            }
            // The relay starts no card for a dismissed slot until a server ends it at zero:
            // this card is for new work.
            dismissals.slots.remove(slot)
        }
        if let held { end(held, dismissal: .immediate) }
        sentStates.removeValue(forKey: slot)
        activities[slot] = activity
        watch(activity, slot: slot)
    }

    private func watch(_ activity: Activity<OppiActivityAttributes>, slot: String) {
        guard watchers[activity.id] == nil else { return }
        let relaySync = relaySync
        watchers[activity.id] = Task { [weak self] in
            let tokens = Task {
                for await token in activity.pushTokenUpdates {
                    relaySync.setActivityToken(token, slot: slot)
                }
            }
            // Track what the card shows (relay pushes move it too) so `sentStates` never goes
            // stale against the card without a synchronous read of `activity.content`.
            let contents = Task { [weak self] in
                for await content in activity.contentUpdates {
                    guard let self, activities[slot]?.id == activity.id else { continue }
                    sentStates[slot] = content.state
                }
            }
            defer {
                tokens.cancel()
                contents.cancel()
            }
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                self?.cardEnded(activity, slot: slot, state: state)
                return
            }
        }
    }

    /// Apple ended the card (its 8 hours ran out), the person dismissed it, or someone ended it.
    private func cardEnded(_ activity: Activity<OppiActivityAttributes>, slot: String, state: ActivityState) {
        watchers.removeValue(forKey: activity.id)
        guard activities[slot]?.id == activity.id else { return }
        activities.removeValue(forKey: slot)
        sentStates.removeValue(forKey: slot)
        relaySync.removeActivity(slot: slot)
        logger.info("Live Activity ended (state=\(String(describing: state), privacy: .public))")
        // Apple's 8 hours ran out while work goes on: start a new card. A dismissed card
        // stays away until the work it showed is over.
        if state == .dismissed {
            recordDismissal(slot: slot, activityId: activity.id)
        } else if let serverId = LiveActivitySettings.serverId(forSlot: slot, defaults: defaults) {
            apply(serverId: serverId)
        }
    }
}
#else
/// The Mac build has no Live Activities (`PlatformCapabilities.liveActivities`),
/// so Settings shows no card switch and the inputs every platform sends here
/// start and end nothing.
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    static var systemAllowsActivities: Bool { false }

    func sync(connectionId serverId: String, sessions: [Session]) {}
    func removeConnection(_ serverId: String) {}
    func serverStopped(_ serverId: String) {}
    func settingsChanged(serverId: String) {}
    func allSettingsChanged() {}
    func startObservingSystem() {}
    func recoverIfNeeded() {}
    func enterBackground() {}
}
#endif
