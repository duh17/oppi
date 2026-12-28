import Foundation
import Observation

// Things a link names by their id (`oppi://thing/<id>`). The server says what kind a thing is and where it
// lives first (`lookupThing`); its name comes only on its own screen, after the lock there allows
// (`ServerItemViewController`). A link only opens: it never sends, answers, approves or signs in.

/// One thing open.
struct ThingOpen: Equatable, Sendable {
    /// The server the link names.
    var serverId: String?
    /// The server the link was found on.
    var sourceServerID: String?
    var thingId: String
    /// The link came from another app, a web page or a code: the person is asked first.
    var isFromOutside = false
}

/// The one question before something from outside the app opens, as the window's root shows it.
@MainActor @Observable
final class OutsideQuestion {
    struct Asked: Equatable {
        let id: Int
        let title: String
        /// How often the same link came again meanwhile.
        fileprivate(set) var reminders = 0
    }

    /// The question now; nil when there is none.
    private(set) var asked: Asked? {
        didSet { if asked != oldValue { onChange(asked) } }
    }
    /// The root sets it. A call, not observation: under a full-screen modal the root's view is out of the
    /// window and its property passes stop.
    @ObservationIgnored var onChange: @MainActor (Asked?) -> Void = { _ in }
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var lastId = 0

    /// Asks `title` in place of the question before it, which is then refused.
    func ask(_ title: String) async -> Bool {
        withdraw()
        lastId += 1
        return await withCheckedContinuation {
            // First: showing it may refuse it at once.
            answer = $0
            asked = Asked(id: lastId, title: title)
        }
    }

    /// The person's answer to question `id`; one to an older question changes nothing.
    func answer(_ id: Int, opens: Bool) {
        guard asked?.id == id else { return }
        end(opens)
    }

    func withdraw() { end(false) }

    /// The same link came again while its question is up: shown anew if something took it off the screen.
    func remind() {
        asked?.reminders += 1
    }

    private func end(_ opens: Bool) {
        asked = nil
        answer?.resume(returning: opens)
        answer = nil
    }
}

extension AppOpenRequest {
    /// The request as a page or an app other than Oppi makes it: what has a question for such asks it.
    func fromOutside() -> Self {
        guard case .thing(var open) = self else { return self }
        open.isFromOutside = true
        return .thing(open)
    }

    /// The request as text of `serverId`'s own makes it, where the text's own view did not say.
    func sourced(from serverId: String?) -> Self {
        switch self {
        case .webLink(let url, nil, let isSignIn):
            return .webLink(url, sourceServerID: serverId, isSignIn: isSignIn)
        case .thing(var open) where open.sourceServerID == nil:
            open.sourceServerID = serverId
            return .thing(open)
        default:
            return self
        }
    }
}

extension AppOpener {
    func performThing(_ open: ThingOpen, generation: UInt64) async -> AppOpenOutcome {
        let found: (serverId: String, thing: ServerThing)
        switch await findThing(open) {
        case .success(let known): found = known
        case .failure(let reason):
            guard isCurrent(generation) else { return .finished }
            if case .unreachable(let serverId) = reason {
                toastUnreachableIfFirstAttempt(serverId)
                return .unreachable
            }
            toast(reason.words { resourceReferenceServerName($0) })
            return .finished
        }
        guard isCurrent(generation) else { return .finished }
        let serverId = found.serverId
        let lock = ThingHomes.lockTarget(found.thing.home, on: serverId, locks: scopedLock)
        if open.isFromOutside {
            // Asked before any lock is, and it says no more than the lock allows.
            let kind = scopedLock.isLocked(lock) ? nil : found.thing.kind
            let server = serverStore.server(for: serverId)?.nameWithHost ?? resourceReferenceServerName(serverId)
            let title = String(localized: "Open \(kind ?? ServerPlaceWords.thing) on \(server)?")
            guard await outsideQuestion.ask(title), isCurrent(generation) else { return .finished }
        }
        // Behind a lock the thing's own screen asks, when tapped, and the window's server stays. One that
        // cannot be reached says so there, and shows the thing once it can.
        if !scopedLock.isLocked(lock) {
            _ = await openServer(serverId, generation: generation)
            guard isCurrent(generation) else { return .finished }
        }
        await dismissCoveringDocumentOverlayThenNavigateIfCurrent(generation: generation) { [self] in
            openSideContent(PaneOpenContent(entry: PaneStackEntry(serverId: serverId, route: .thing(open.thingId))), kind: .view)
        }
        return .finished
    }

    // MARK: Which server

    /// Why a link's thing opens nowhere.
    enum ThingNotFound: Error, Equatable {
        case notPaired
        case notThere
        /// More than one server has a thing of this id.
        case ambiguous
        case older(serverId: String)
        case unreachable(serverId: String)

        func words(serverName: (String) -> String) -> String {
            switch self {
            case .notPaired: String(localized: "This link is for a server that isn\u{2019}t paired with this device")
            case .notThere, .unreachable: ServerPlaceWords.thingNotThere
            case .ambiguous: String(localized: "More than one of your servers has this. Use a link that names its server.")
            case .older(let id): ServerPlaceWords.updateForThing(on: serverName(id))
            }
        }
    }

    /// The server the link names, else the one it was found on, and only that one; else the one paired
    /// server that knows the thing.
    func findThing(_ open: ThingOpen) async -> Result<(serverId: String, thing: ServerThing), ThingNotFound> {
        guard let serverId = open.serverId ?? open.sourceServerID else {
            guard !serverStore.servers.isEmpty else { return .failure(.notPaired) }
            return Self.theOne(of: await coordinator.lookupThing(open.thingId), first: windowServerId)
        }
        guard serverStore.server(for: serverId) != nil else {
            return .failure(serverStore.isPaired(serverId) ? .unreachable(serverId: serverId) : .notPaired)
        }
        return Self.theOne(of: [serverId: await coordinator.lookupThing(open.thingId, on: serverId)], first: serverId)
    }

    /// The one server that has the thing, else why none is taken; `first` is named before the others.
    static func theOne(
        of answers: [String: ThingLookup], first: String?
    ) -> Result<(serverId: String, thing: ServerThing), ThingNotFound> {
        let servers = answers.keys.sorted { ($0 != first ? 1 : 0, $0) < ($1 != first ? 1 : 0, $1) }
        let found = servers.compactMap { id -> (serverId: String, thing: ServerThing)? in
            if case .found(let thing)? = answers[id] { (id, thing) } else { nil }
        }
        if let only = found.first { return found.count == 1 ? .success(only) : .failure(.ambiguous) }
        if let silent = servers.first(where: { answers[$0] == .unreachable }) { return .failure(.unreachable(serverId: silent)) }
        if let old = servers.first(where: { answers[$0] == .older }) { return .failure(.older(serverId: old)) }
        return .failure(.notThere)
    }
}
