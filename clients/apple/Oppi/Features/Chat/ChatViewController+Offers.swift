import UIKit

// What the chat's server offers behind "+" beside the app's own (`capabilities.chatOffers`): shown by its title and
// symbol, and opened by the link the server answers. The app knows none of the offers.

extension ChatViewController {
    /// Asks what this chat offers each time its stream comes up: a plugin may have come or gone meanwhile. What was
    /// offered before stays until the answer, without one, and while the connection is away.
    /// What is offered opens as a thing's own page: below iOS 26.2, which can't draw that, a tap would only make it.
    func loadOffersIfNeeded(draws: [String] = PlaceItemPage.draws) {
        guard let capabilities = connection.serverCapabilities else { return }
        guard connection.takesThingsInChats, capabilities.offersThings, draws.contains("dressed") else {
            if !model.offers.isEmpty { model.offers = [] }
            return
        }
        guard sessionManager.showsHostState else { return model.offersAsked = false }
        guard !model.offersAsked, let api = connection.apiClient else { return }
        model.offersAsked = true
        model.offersTask?.cancel()
        model.offersTask = Task { [weak self, sessionId] in
            do {
                let offers = try await api.chatOffers(sessionId)
                guard !Task.isCancelled, let self else { return }
                if model.offers != offers { model.offers = offers }
            } catch {
                // A refusal is an answer; what never got there is asked again on a later pass.
                guard !Task.isCancelled, !(error is APIError) else { return }
                self?.model.offersAsked = false
            }
        }
    }

    /// Loads what this chat has made while its tabs are on and no lock covers it
    /// (`ChatMadeThings`). Asks when the stream comes up, when the session goes from busy
    /// to not busy, when a lock lifts and when forced after a thing opened from "New…";
    /// clears when a lock falls.
    func loadMadeThingsIfNeeded(force: Bool = false) {
        let capabilities = connection.serverCapabilities
        let offered = usesTabs
            && connection.takesThingsInChats
            && capabilities?.offersThings == true
            && PlaceItemPage.draws.contains("dressed")
        let streamUp = sessionManager.showsHostState
        let busy = sessionManager.isBusy
        let server = resolvedServerId
        let lockTarget = server.map { serverId in
            ScopedLockService.shared.sessionTarget(
                serverId: serverId,
                sessionId: sessionId,
                workspaceId: session?.workspaceId ?? workspaceIdHint
            )
        }
        let locked = lockTarget.map { ScopedLockService.shared.isLocked($0) } ?? false
        let previous = barItems.madeThingsGate
        barItems.madeThingsGate = MadeThingsGateState(
            offered: offered, streamUp: streamUp, busy: busy, locked: locked, serverId: server
        )

        if locked {
            if previous?.locked != true { madeThings.clear() }
            return
        }
        if !offered {
            if previous?.offered != false { madeThings.clear() }
            return
        }
        guard let server else {
            if previous?.serverId != nil || previous?.offered != false { madeThings.clear() }
            return
        }
        let cameUp = streamUp && previous?.streamUp != true
        let wentIdle = previous?.busy == true && !busy
        let unlocked = previous?.locked == true
        let becameOffered = previous?.offered != true
        let switchedServer = previous?.serverId != server && previous?.serverId != nil
        let event = cameUp || wentIdle || unlocked || becameOffered || switchedServer
        if force || (streamUp && event) {
            madeThings.load(sessionId, on: server, api: connection.apiClient, offered: true)
        }
        // Before the session is known the chat has no views, and all of them would count as new after it.
        if capabilities != nil, session != nil { madeThings.list(views: menuChatViews) }
    }

    /// Finds or makes what `offer` stands for and opens it, beside this chat where there is room. When that takes
    /// `APIClient.chatOfferLimit` or is refused, it says so, and "+" is as before.
    func open(_ offer: ChatOffer) {
        guard model.openingOffer == nil else { return }
        // The large composer's draft is this chat's too.
        model.showComposer = false
        model.openingOffer = offer
        Task { [weak self, sessionId, api = connection.apiClient, server = resolvedServerId] in
            let opened = await Self.link(of: offer, in: sessionId, on: server, api: api)
            guard let self else { return }
            model.openingOffer = nil
            // He left meanwhile: nothing opens over what he looks at now.
            guard viewIfLoaded?.window != nil else { return }
            switch opened {
            case .success(let link):
                dismissKeyboard()
                if usesTabs, case .thing(let id) = link.route {
                    showPanel(.thing(id))
                    loadMadeThingsIfNeeded(force: true)
                } else {
                    root?.opener.follow(AppOpenRequest(link: link, origin: .link, sourceServerID: server))
                }
            case .failure(let why):
                // What isn't there any more goes from "+" too: the server says what is.
                if why.isGone {
                    model.offersAsked = false
                    loadOffersIfNeeded()
                }
                errorAlerts.show(title: String(localized: "Can\u{2019}t Open \(offer.title)"), message: why.words)
            }
        }
    }

    struct NotOpened: Error {
        let words: String
        /// The server has no such offer now: its plugin went.
        var isGone = false
    }

    /// The link the server answers for `offer`: only one to a thing of that very server. The limit is for the whole
    /// wait, whatever the connection does meanwhile.
    static func link(
        of offer: ChatOffer, in sessionId: String, on server: String?, api: APIClient?, limit: Duration = .seconds(APIClient.chatOfferLimit)
    ) async -> Result<PaneLink, NotOpened> {
        guard let api else { return .failure(NotOpened(words: ThingWords.unreached)) }
        let answer = await withTaskGroup(of: Result<String, any Error>.self) { group in
            group.addTask { await Result { try await api.openChatOffer(offer.id, in: sessionId) } }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .failure(URLError(.timedOut))
            }
            let first = await group.next() ?? .failure(URLError(.unknown))
            group.cancelAll()
            return first
        }
        switch answer {
        case .success(let text):
            guard let url = URL(string: text), case .success(let link)? = PaneLinkCodec.decode(url),
                  case .thing = link.route, link.server == server else {
                return .failure(NotOpened(words: String(localized: "Your computer answered with something Oppi can\u{2019}t open.")))
            }
            return .success(link)
        case .failure(let error):
            let isGone = switch error {
            case APIError.server(status: 404, _), APIError.codedServer(status: 404, _, _): true
            default: false
            }
            return .failure(NotOpened(words: ThingWords.why(error), isGone: isGone))
        }
    }
}

/// Why the server gave nothing of a thing: its own words when it has some.
enum ThingWords {
    static var unreached: String { String(localized: "Your computer can\u{2019}t be reached.") }

    static func why(_ error: any Error) -> String {
        switch error {
        case let error as URLError where error.code == .timedOut:
            String(localized: "Your computer took too long to answer. Try again.")
        case is URLError: unreached
        default: error.localizedDescription
        }
    }
}
