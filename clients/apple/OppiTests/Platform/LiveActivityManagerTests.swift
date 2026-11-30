@testable import Oppi
import Foundation
import Testing

@Suite("Live Activity card")
@MainActor
struct LiveActivityBoardTests {
    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(
        _ id: String,
        _ state: ProgramStatusState,
        kind: ProgramStatusKind? = nil,
        message: String? = nil,
        status: SessionStatus = .busy,
        parent: String? = nil,
        since: Date = t0
    ) -> Session {
        var session = makeTestSession(
            id: id,
            workspaceId: "w1",
            name: "Session \(id)",
            status: status,
            programStatus: ProgramStatus(state: state, kind: kind, message: message, since: since),
            messageCount: 2,
            firstMessage: "go"
        )
        session.parentSessionId = parent
        return session
    }

    private func at(_ seconds: TimeInterval) -> Date { Self.t0.addingTimeInterval(seconds) }

    @Test func countsEachThreadOnceAndNamesTheLongestWait() throws {
        var board = LiveActivityBoard()
        let observed = board.observe([
            session("a", .working),
            session("b", .working),
            session("c", .blocked, kind: .permission, since: at(50)),
            session("d", .blocked, kind: .auth, since: at(40)),
            session("e", .done, status: .ready),
            session("f", .idle, status: .ready),
            session("g", .working, status: .stopped),
            // A lead idling while its subagents work runs, once.
            session("lead", .idle, status: .ready),
            session("lead-child-1", .working, parent: "lead"),
            session("lead-child-2", .working, parent: "lead"),
            session("lead-grandchild", .working, parent: "lead-child-1"),
            // A blocked subagent makes its working lead's thread need you; it waited longest.
            session("child-1", .working, parent: "a"),
            session("child-2", .blocked, kind: .question, message: "Ship it?", parent: "b", since: at(10)),
            // Finished subagents add nothing.
            session("child-3", .done, status: .ready, parent: "f"),
        ], serverId: "sha256:srv", now: at(3600))
        let card = try #require(observed)
        #expect(card.running == 2)
        #expect(card.needsYou == 3)
        #expect(card.finished == nil)
        // The timer counts the longest wait, and the top line names it.
        #expect(card.since == Int(at(10).timeIntervalSince1970))
        #expect(card.waiting == .init(
            serverId: "sha256:srv", workspaceId: "w1", sessionId: "child-2",
            name: "Session child-2", message: "Ship it?", kind: "question"
        ))
        #expect(card.top == nil)
    }

    @Test func showsARunOnlyOnceItHasWorkedAMinute() {
        var board = LiveActivityBoard()
        let early = board.observe([session("a", .working)], serverId: "s", now: at(59))
        #expect(early == nil)
        #expect(board.nextChangeAt == at(60))
        // Stopped before its minute: it never shows, and nothing counts it as finished.
        let stopped = board.observe([], serverId: "s", now: at(59.5))
        #expect(stopped == nil)
        #expect(board.nextChangeAt == nil)

        let card = board.observe([session("b", .working, since: at(100))], serverId: "s", now: at(160))
        #expect(card == .init(running: 1, needsYou: 0, since: Int(at(100).timeIntervalSince1970)))
    }

    @Test func showsAWaitAtOnce() {
        var board = LiveActivityBoard()
        let card = board.observe([session("a", .blocked, kind: .question, since: at(0))], serverId: "s", now: at(1))
        #expect(card?.needsYou == 1)
    }

    @Test func countsAThreadFinishedTwoMinutesAfterItStopsThenSaysAllDoneForTenMinutes() {
        var board = LiveActivityBoard()
        _ = board.observe([session("a", .working)], serverId: "s", now: at(120))
        // Stopped: still on the card as running for two minutes.
        let stopped = board.observe([], serverId: "s", now: at(130))
        #expect(stopped?.running == 1)
        #expect(board.nextChangeAt == at(250))
        let done = board.observe([], serverId: "s", now: at(250))
        #expect(done == .init(running: 0, needsYou: 0, finished: 1))
        #expect(done?.isDone == true)
        #expect(board.nextChangeAt == at(850))
        let lingering = board.observe([], serverId: "s", now: at(849))
        #expect(lingering?.finished == 1)
        let over = board.observe([], serverId: "s", now: at(850))
        #expect(over == nil)
    }

    @Test func keepsAThreadThatWorksAgainWithinTwoMinutesAsIfItNeverStopped() {
        var board = LiveActivityBoard()
        let a = session("a", .working)
        _ = board.observe([a], serverId: "s", now: at(120))
        _ = board.observe([], serverId: "s", now: at(130))
        let again = board.observe([session("a", .working, since: at(200))], serverId: "s", now: at(200))
        // Not finished, and its timer still counts from the first start.
        #expect(again == .init(running: 1, needsYou: 0, since: Int(at(0).timeIntervalSince1970)))
    }

    @Test func syncTracksOnlyServersWhoseCardIsOn() {
        let manager = LiveActivityManager(
            isEnabled: { $0 == "on" },
            serverDrivesCard: { _ in false },
            now: { Self.t0.addingTimeInterval(3600) }
        )
        manager.sync(connectionId: "off", sessions: [session("a", .working)])
        manager.sync(connectionId: "on", sessions: [session("a", .working), session("b", .blocked)])
        #expect(manager.cardByServer.keys.sorted() == ["on"])
        #expect(manager.cardByServer["on"]?.running == 1)
        #expect(manager.cardByServer["on"]?.needsYou == 1)

        manager.removeConnection("on")
        #expect(manager.cardByServer.isEmpty)
    }
}

@Suite("Live Activity relay contract")
struct LiveActivityRelayContractTests {
    private typealias State = OppiActivityAttributes.ContentState

    /// The relay's payloads (protocol/push/spec.md "Live Activity"). ActivityKit decodes
    /// `content-state` and `attributes` with a default `JSONDecoder`; a renamed field breaks
    /// every pushed update.
    @Test func decodesTheRelayTemplate() throws {
        let start = Data("""
        {"aps":{"timestamp":1760000000,"event":"start","content-state":{"running":3,"needsYou":1},\
        "attributes-type":"OppiActivityAttributes","attributes":{"slot":"SSSSSSSSSSSSSSSSSSSSSS"},\
        "input-push-token":1,"alert":{"title":"Oppi","body":"Agents are working."}}}
        """.utf8)
        let aps = try #require(
            (try JSONSerialization.jsonObject(with: start) as? [String: Any])?["aps"] as? [String: Any]
        )
        let contentState = try JSONSerialization.data(withJSONObject: try #require(aps["content-state"]))
        let attributes = try JSONSerialization.data(withJSONObject: try #require(aps["attributes"]))

        // An older server sends the two counts alone: nothing else is set.
        #expect(try JSONDecoder().decode(State.self, from: contentState) == .init(running: 3, needsYou: 1))
        #expect(try JSONDecoder().decode(OppiActivityAttributes.self, from: attributes).slot
            == "SSSSSSSSSSSSSSSSSSSSSS")
        #expect(aps["attributes-type"] as? String == String(describing: OppiActivityAttributes.self))
    }

    @Test func decodesTheCardsFinishedCountTimerAndSealedLine() throws {
        let state = try JSONDecoder().decode(State.self, from: Data(
            #"{"running":2,"needsYou":1,"finished":3,"since":1800000000,"top":"ENVELOPE"}"#.utf8
        ))
        #expect(state == .init(running: 2, needsYou: 1, finished: 3, since: 1_800_000_000, top: "ENVELOPE"))
        #expect(state.sinceDate == Date(timeIntervalSince1970: 1_800_000_000))
        // "All done": an update may carry only what finished.
        let done = try JSONDecoder().decode(State.self, from: Data(#"{"running":0,"needsYou":0,"finished":4}"#.utf8))
        #expect(done.isDone && done.finished == 4)
    }

    /// An app that predates the new keys keeps decoding a new server's cards: Swift's derived
    /// decoding skips keys a type does not name.
    @Test func anOlderAppReadsTheCountsOfANewCard() throws {
        struct OlderContentState: Codable, Equatable {
            var running: Int
            var needsYou: Int
        }
        let new = State(running: 0, needsYou: 0, finished: 4)
        let pushed = #"{"running":2,"needsYou":1,"finished":3,"since":1800000000,"top":"ENVELOPE"}"#
        #expect(try JSONDecoder().decode(OlderContentState.self, from: Data(pushed.utf8))
            == .init(running: 2, needsYou: 1))
        #expect(try JSONDecoder().decode(OlderContentState.self, from: JSONEncoder().encode(new))
            == .init(running: 0, needsYou: 0))
    }

    @Test func keepsTheAppsPlainLineThroughActivityKitsCoding() throws {
        let local = State(
            running: 1,
            needsYou: 1,
            since: 1_800_000_000,
            waiting: .init(
                serverId: "sha256:srv", workspaceId: "w1", sessionId: "s1",
                name: "Release notes", message: "Ship it?", kind: "question"
            )
        )
        #expect(try JSONDecoder().decode(State.self, from: JSONEncoder().encode(local)) == local)
    }

    @Test func rejectsAContentStateWithoutBothCounts() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(State.self, from: Data(#"{"running":1}"#.utf8))
        }
    }
}

@Suite("Live Activity top line")
struct LiveActivityTopLineTests {
    private typealias State = OppiActivityAttributes.ContentState
    private static let unlocked = PushRedactionSnapshot(appLockEnabled: false, lockedScopes: [])

    private func sealedLine(_ redaction: PushRedactionSnapshot = unlocked) throws -> LiveActivityTopLine? {
        let vectors = try PushEnvelopeTests.vectors()
        let envelope = try #require(vectors.valid.first { $0.name == "blocked-permission" }).envelope
        return LiveActivityTopLine.resolve(
            State(running: 1, needsYou: 1, top: envelope),
            key: try PushEnvelopeTests.keyLookup(vectors),
            redaction: { redaction }
        )
    }

    @Test func opensASealedLineHoweverOldWithTheSessionsNameAndALinkToIt() throws {
        // The vector was sealed long ago: the card shows what waits for as long as it lasts.
        let line = try #require(try sealedLine())
        #expect(line.name == "Fix the flaky test")
        #expect(line.message == "Waiting for your approval.")
        #expect(line.url?.absoluteString == "oppi://session/s_vector?server=sha256:vector-server")
        #expect(LiveActivityPresentation.line(line) == "Fix the flaky test: Waiting for your approval.")
    }

    @Test func hidesTheNameAndQuestionUnderALockButStillOpensTheSession() throws {
        let server = PushRedactionSnapshot.Scope(serverId: PushEnvelopeTests.serverId, workspaceId: nil, sessionId: nil)
        let session = PushRedactionSnapshot.Scope(serverId: PushEnvelopeTests.serverId, workspaceId: nil, sessionId: "s_vector")
        let workspace = PushRedactionSnapshot.Scope(serverId: PushEnvelopeTests.serverId, workspaceId: "w_vector", sessionId: nil)
        for redaction in [
            PushRedactionSnapshot(appLockEnabled: true, lockedScopes: []),
            PushRedactionSnapshot(appLockEnabled: false, lockedScopes: [server]),
            PushRedactionSnapshot(appLockEnabled: false, lockedScopes: [workspace]),
            PushRedactionSnapshot(appLockEnabled: false, lockedScopes: [session]),
            // The snapshot cannot be read: everything is hidden.
            .unknown,
        ] {
            let line = try #require(try sealedLine(redaction))
            #expect(line.name == nil && line.message == nil)
            #expect(LiveActivityPresentation.line(line) == "Waiting for your approval.")
            #expect(line.url != nil)
        }
    }

    @Test func showsNoLineWhenNothingWaitsOrTheLineDoesNotOpen() throws {
        let vectors = try PushEnvelopeTests.vectors()
        let key = try PushEnvelopeTests.keyLookup(vectors)
        let valid = try #require(vectors.valid.first { $0.name == "blocked-permission" }).envelope
        #expect(LiveActivityTopLine.resolve(State(running: 1, needsYou: 0, top: valid), key: key, redaction: { Self.unlocked }) == nil)
        for name in ["tampered-ciphertext", "wrong-signer", "other-recipient-key"] {
            let envelope = try #require(vectors.invalid.first { $0.name == name }).envelope
            #expect(LiveActivityTopLine.resolve(State(running: 1, needsYou: 1, top: envelope), key: key, redaction: { Self.unlocked }) == nil, "\(name)")
        }
        // A genuine push that is not a Needs you is no top line.
        let notify = try #require(vectors.valid.first { $0.name == "notify-no-workspace" }).envelope
        #expect(LiveActivityTopLine.resolve(State(running: 1, needsYou: 1, top: notify), key: key, redaction: { Self.unlocked }) == nil)
    }

    @Test func readsTheAppsOwnLineInTheClear() throws {
        let state = State(
            running: 0,
            needsYou: 1,
            waiting: .init(serverId: "sha256:srv", workspaceId: "w1", sessionId: "s1", name: "Release notes", message: nil, kind: "auth")
        )
        let line = try #require(LiveActivityTopLine.resolve(state, key: { _ in nil }, redaction: { Self.unlocked }))
        #expect(LiveActivityPresentation.line(line) == "Release notes: Waiting for you to sign in.")
        #expect(line.url?.absoluteString == "oppi://session/s1?server=sha256:srv")
    }
}

@Suite("Live Activity settings")
struct LiveActivitySettingsTests {
    private func defaults() -> UserDefaults {
        let name = "LiveActivitySettingsTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: name)
        defaults.removePersistentDomain(forName: name)
        defaults.set(true, forKey: AppPreferenceStore.Experiments.liveActivityKey)
        return defaults
    }

    @Test func theExperimentOffTurnsEveryCardOffAndKeepsEachServersChoice() {
        let defaults = defaults()
        LiveActivitySettings.setEnabled(true, serverId: "sha256:a", defaults: defaults)
        let slot = LiveActivitySettings.slot(serverId: "sha256:a", defaults: defaults)

        defaults.set(false, forKey: AppPreferenceStore.Experiments.liveActivityKey)
        #expect(!LiveActivitySettings.isEnabled(serverId: "sha256:a", defaults: defaults))
        // The relay is told of no card, so it refuses every server's card pushes.
        #expect(LiveActivitySettings.enabledServers(defaults: defaults).isEmpty)
        // Nothing stored is off too.
        defaults.removeObject(forKey: AppPreferenceStore.Experiments.liveActivityKey)
        #expect(!LiveActivitySettings.isEnabled(serverId: "sha256:a", defaults: defaults))

        defaults.set(true, forKey: AppPreferenceStore.Experiments.liveActivityKey)
        #expect(LiveActivitySettings.isEnabled(serverId: "sha256:a", defaults: defaults))
        #expect(LiveActivitySettings.enabledServers(defaults: defaults) == ["sha256:a": slot])
    }

    @Test func offByDefaultAndPerServer() {
        let defaults = defaults()
        #expect(!LiveActivitySettings.isEnabled(serverId: "sha256:a", defaults: defaults))
        LiveActivitySettings.setEnabled(true, serverId: "sha256:a", defaults: defaults)
        #expect(LiveActivitySettings.isEnabled(serverId: "sha256:a", defaults: defaults))
        #expect(!LiveActivitySettings.isEnabled(serverId: "sha256:b", defaults: defaults))
    }

    @Test func eachServerKeepsOneRandomSlotInTheRelayFormat() throws {
        let defaults = defaults()
        let a = LiveActivitySettings.slot(serverId: "sha256:a", defaults: defaults)
        let b = LiveActivitySettings.slot(serverId: "sha256:b", defaults: defaults)
        #expect(a.wholeMatch(of: /[A-Za-z0-9_-]{22}/) != nil)
        #expect(a != b)
        #expect(!a.contains("sha256"))
        #expect(LiveActivitySettings.slot(serverId: "sha256:a", defaults: defaults) == a)
        #expect(LiveActivitySettings.serverId(forSlot: b, defaults: defaults) == "sha256:b")

        LiveActivitySettings.setEnabled(true, serverId: "sha256:b", defaults: defaults)
        #expect(LiveActivitySettings.enabledServers(defaults: defaults) == ["sha256:b": b])
        // Turning a card on gives its server a slot the relay can list.
        LiveActivitySettings.setEnabled(true, serverId: "sha256:c", defaults: defaults)
        #expect(LiveActivitySettings.enabledServers(defaults: defaults)["sha256:c"] != nil)
    }

    @Test @MainActor func eachRegistrationListsOnlyItsOwnServersCardsWithTheirPermissions() {
        let cards = [
            LiveActivityRelaySync.Card(slot: "on", registrationId: "r_A", permissionId: "p_on"),
            LiveActivityRelaySync.Card(slot: "gone", registrationId: "r_A", permissionId: "p_gone"),
            LiveActivityRelaySync.Card(slot: "other", registrationId: "r_B", permissionId: "p_other"),
        ]
        let state = LiveActivityRelaySync.state(
            startToken: "5555",
            activityTokens: ["on": "aaaa", "gone": "bbbb", "off": "cccc"],
            dismissedSlots: ["gone", "off"],
            cards: cards,
            registrationId: "r_A"
        )
        #expect(state == .init(startToken: "5555", activities: [
            // A dismissed card has no token.
            .init(permissionId: "p_gone", slot: "gone", token: nil, dismissed: true),
            .init(permissionId: "p_on", slot: "on", token: "aaaa", dismissed: false),
        ]))
        // A registration that lists no card gets no start token, so it can start nothing.
        let none = LiveActivityRelaySync.state(
            startToken: "5555",
            activityTokens: ["off": "cccc"],
            dismissedSlots: [],
            cards: cards,
            registrationId: "r_C"
        )
        #expect(none == .init(startToken: nil, activities: []))
    }

    @Test func relayBodyCarriesNullsForNoStartTokenAndNoCard() throws {
        let body = try JSONEncoder().encode(PushRelayClient.LiveActivityState(
            startToken: nil,
            activities: [.init(permissionId: "p_a", slot: "s", token: nil, dismissed: false)]
        ))
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(json.keys) == ["startToken", "activities"])
        #expect(json["startToken"] is NSNull)
        let activity = try #require((json["activities"] as? [[String: Any]])?.first)
        #expect(Set(activity.keys) == ["permissionId", "slot", "token", "dismissed"])
        #expect(activity["token"] is NSNull)
    }

    @Test func sendTokenNamesItsRegistrationAndPermission() {
        let parsed = PushRelayClient.permission(ofSendToken: "osp1.r_AAA.p_BBB.secret")
        #expect(parsed?.registrationId == "r_AAA")
        #expect(parsed?.permissionId == "p_BBB")
        #expect(PushRelayClient.permission(ofSendToken: "osp1.r_AAA.p_BBB") == nil)
        #expect(PushRelayClient.permission(ofSendToken: "osp2.r_AAA.p_BBB.secret") == nil)
    }
}

@Suite("Live Activity relay upload")
@MainActor
struct LiveActivityRelayUploadTests {
    private static let registration = PushRelayClient.Registration(
        relay: "https://relay.example",
        environment: "sandbox",
        apnsToken: String(repeating: "a", count: 64),
        registrationId: "r_AAAAAAAAAAAAAAAAAAAAAA",
        registrationSecret: "secret",
        appAttestKeyId: nil
    )

    private static func defaults() -> UserDefaults {
        let name = "LiveActivityRelayUploadTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: name)
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// What the fake relay saw.
    @MainActor private final class Relay {
        var answers: [Error?]
        var sent: [PushRelayClient.LiveActivityState] = []
        var pauses: [Duration] = []
        let defaults: UserDefaults

        init(answers: [Error?], defaults: UserDefaults = LiveActivityRelayUploadTests.defaults()) {
            self.answers = answers
            self.defaults = defaults
        }

        /// A sync as the app builds it at launch; a second call is the app after a relaunch.
        func sync() -> LiveActivityRelaySync {
            LiveActivityRelaySync(
                registrations: { [LiveActivityRelayUploadTests.registration] },
                cards: {
                    [.init(slot: "slot", registrationId: LiveActivityRelayUploadTests.registration.registrationId, permissionId: "p_A")]
                },
                put: { [self] state, _ in
                    sent.append(state)
                    let answer: Error? = answers.isEmpty ? URLError(.cannotConnectToHost) : answers.removeFirst()
                    if let answer { throw answer }
                },
                // Like Task.sleep, a cancelled wait throws.
                sleep: { [self] in
                    try Task.checkCancellation()
                    pauses.append($0)
                },
                defaults: defaults
            )
        }
    }

    @Test func retriesAFailedUploadUntilTheRelayAcceptsIt() async {
        let relay = Relay(answers: [URLError(.notConnectedToInternet), URLError(.timedOut), nil])
        let sync = relay.sync()
        sync.setDismissed(["slot"])
        #expect(!sync.relayHoldsDismissal("slot"))
        await sync.publish().value

        #expect(relay.sent.count == 3)
        #expect(relay.pauses == [Duration.seconds(1)] + LiveActivityRelaySync.retryDelays.prefix(2))
        #expect(relay.sent.allSatisfy { $0.dismissedSlots == ["slot"] && $0.activities.map(\.permissionId) == ["p_A"] })
        #expect(sync.relayHoldsDismissal("slot"))
    }

    @Test func aFreshDismissalIsNotHeldUntilTheRelayAcceptsIt() async {
        let relay = Relay(answers: [nil])
        let sync = relay.sync()
        sync.setDismissed(["slot"])
        await sync.publish().value
        #expect(sync.relayHoldsDismissal("slot"))

        // The card was over; the relay never accepts that state.
        sync.setDismissed([])
        await sync.publish().value
        #expect(!sync.relayHoldsDismissal("slot"))
        // The person dismissed the next card: what the relay accepted last is not this.
        sync.setDismissed(["slot"])
        #expect(!sync.relayHoldsDismissal("slot"), "an upload is in flight")
    }

    @Test func aStateTheRelayNeverAcceptedIsSentAgainAfterARelaunch() async {
        let relay = Relay(answers: [])
        let first = relay.sync()
        first.setDismissed(["slot"])
        await first.publish().value
        #expect(relay.sent.count == LiveActivityRelaySync.retryDelays.count + 1)
        #expect(!first.relayHoldsDismissal("slot"))

        // The app was killed. At launch the same state goes out again, until accepted.
        relay.sent = []
        relay.answers = [nil]
        let relaunched = relay.sync()
        relaunched.setDismissed(["slot"])
        await relaunched.publish().value
        #expect(relay.sent.map(\.dismissedSlots) == [["slot"]])
        #expect(relaunched.relayHoldsDismissal("slot"))

        // Accepted state survives a relaunch too: nothing to send, and the dismissal is held.
        relay.sent = []
        let again = relay.sync()
        again.setDismissed(["slot"])
        await again.publish().value
        #expect(relay.sent.isEmpty)
        #expect(again.relayHoldsDismissal("slot"))
    }

    @Test func stopsRetryingWhenTheRelayForgotTheRegistration() async {
        let relay = Relay(answers: [PushRelayClient.RelayError.gone])
        let sync = relay.sync()
        await sync.publish().value
        #expect(relay.sent.count == 1)
    }
}

@Suite("Live Activity dismissals", .serialized)
@MainActor
struct LiveActivityDismissalTests {
    private typealias Card = LiveActivityManager.ListedCard

    private func defaults() -> UserDefaults {
        let name = "LiveActivityDismissalTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: name)
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aListedCardDismissedWhileItShowedWorkIsADismissal() {
        let working = LiveActivityManager.CardState(running: 1, needsYou: 0)
        let listed = [
            Card(id: "dismissed", slot: "a", state: .dismissed, content: working),
            // Ended, or dismissed while it said All done: the card was ending anyway.
            Card(id: "ended-at-zero", slot: "b", state: .dismissed, content: .init(running: 0, needsYou: 0)),
            Card(id: "all-done", slot: "f", state: .dismissed, content: .init(running: 0, needsYou: 0, finished: 2)),
            // Counted already, before the app was killed.
            Card(id: "counted", slot: "c", state: .dismissed, content: working),
            // A live card for the slot came after the dismissed one.
            Card(id: "old", slot: "d", state: .dismissed, content: working),
            Card(id: "new", slot: "d", state: .active, content: working),
            Card(id: "ended", slot: "e", state: .ended, content: working),
        ]
        #expect(LiveActivityManager.uncountedDismissals(in: listed, counted: ["counted"]).map(\.id) == ["dismissed"])
    }

    @Test func aDismissalSurvivesTheAppBeingKilledUntilTheCardIsOver() async {
        let defaults = defaults()
        LiveActivitySettings.setEnabled(true, serverId: "sha256:srv", defaults: defaults)
        let slot = LiveActivitySettings.slot(serverId: "sha256:srv", defaults: defaults)
        var sent: [PushRelayClient.LiveActivityState] = []
        func launch() -> (LiveActivityManager, LiveActivityRelaySync) {
            let sync = LiveActivityRelaySync(
                registrations: {
                    [PushRelayClient.Registration(
                        relay: "https://relay.example", environment: "sandbox",
                        apnsToken: String(repeating: "a", count: 64), registrationId: "r_A",
                        registrationSecret: "secret", appAttestKeyId: nil
                    )]
                },
                cards: { [.init(slot: slot, registrationId: "r_A", permissionId: "p_A")] },
                put: { state, _ in sent.append(state) },
                sleep: { _ in try Task.checkCancellation() },
                defaults: defaults
            )
            let manager = LiveActivityManager(
                isEnabled: { $0 == "sha256:srv" },
                serverDrivesCard: { _ in true },
                relaySync: sync,
                defaults: defaults
            )
            return (manager, sync)
        }

        let (first, _) = launch()
        first.recordDismissal(slot: slot, activityId: "card-1")

        // Relaunched: the dismissal holds before any card is requested, and the relay hears it.
        let (second, sync) = launch()
        #expect(second.dismissedSlots == [slot])
        await sync.publish().value
        #expect(sent.last?.dismissedSlots == [slot])

        // Nothing on the card: the dismissal is over, and stays over after a relaunch.
        second.sync(connectionId: "sha256:srv", sessions: [])
        let (third, _) = launch()
        #expect(third.dismissedSlots.isEmpty)
    }
}
