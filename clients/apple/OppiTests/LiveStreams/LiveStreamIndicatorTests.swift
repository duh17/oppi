import Foundation
import Testing
@testable import Oppi

/// The server switcher's live indicator: which streams count as live, in what order, and who it
/// says started each.
@Suite("Live stream indicator")
struct LiveStreamIndicatorTests {
    private func stream(
        _ name: String,
        live: Bool = true,
        paused: Bool = false,
        origin: LiveStreamOrigin? = nil,
        publisher: LiveStreamOrigin? = nil
    ) -> LiveStreamSummary {
        LiveStreamSummary(name: name, live: live, paused: paused, viewers: 0, origin: origin, publisher: publisher)
    }

    @Test func onlyStreamsWithAPublishNowAreLiveAndTheyListByName() {
        let indicator = LiveStreamIndicator(streams: [
            stream("sim"),
            stream("desk", live: false),
            stream("stopped", live: false, paused: true),
            stream("browser"),
        ])
        #expect(indicator.isLive)
        #expect(indicator.live.map(\.name) == ["browser", "sim"])
        #expect(indicator.accessibilityValue == "Live: browser, sim")

        let quiet = LiveStreamIndicator(streams: [stream("desk", live: false), stream("old", live: false, paused: true)])
        #expect(!quiet.isLive)
        #expect(quiet.live.isEmpty)
        #expect(quiet.accessibilityValue == nil)
        #expect(LiveStreamIndicator.none == quiet)
    }

    @Test func whoStartedThePublishWinsOverWhoAddedTheStream() {
        let indicator = LiveStreamIndicator(streams: [
            stream(
                "desk",
                origin: LiveStreamOrigin(kind: .owner),
                publisher: LiveStreamOrigin(kind: .session, sessionId: "s1", sessionName: "Simulator QA")
            ),
            stream("sim", origin: LiveStreamOrigin(kind: .owner)),
            stream("old"),
        ])
        // desk, old, sim
        #expect(indicator.live.map(\.startedBy) == [
            "Started by Simulator QA",
            nil,
            "Started by you",
        ])
    }

    @Test func itNamesASessionByItsAgentAndNameAndAPluginByItsSession() {
        func startedBy(_ origin: LiveStreamOrigin) -> String? { LiveStreamIndicator.startedBy(origin) }

        #expect(startedBy(LiveStreamOrigin(kind: .owner)) == "Started by you")
        #expect(startedBy(LiveStreamOrigin(kind: .session, sessionId: "s1", sessionName: "Fix flaky test", agentName: "Coder"))
            == "Started by Coder · Fix flaky test")
        #expect(startedBy(LiveStreamOrigin(kind: .session, sessionId: "s1", agentName: "Coder")) == "Started by Coder")
        // A session without a name, or one that is gone, is still a session, never the owner.
        #expect(startedBy(LiveStreamOrigin(kind: .session, sessionId: "s1", sessionName: "  ")) == "Started by a session")
        #expect(startedBy(LiveStreamOrigin(kind: .plugin, sessionId: "s2", sessionName: "Research"))
            == "Started by a plugin in Research")
        #expect(startedBy(LiveStreamOrigin(kind: .plugin)) == "Started by a plugin")
        // A kind a newer server names says nothing it cannot say truly.
        #expect(startedBy(LiveStreamOrigin(kind: .unknown, sessionId: "s3", sessionName: "Later")) == nil)
    }

    @Test func anOriginOfAKindThisBuildDoesNotKnowDecodesAsUnknown() throws {
        let json = #"{"name":"sim","live":true,"paused":false,"viewers":1,"publisher":{"kind":"schedule","sessionId":"s9"}}"#
        let summary = try JSONDecoder().decode(LiveStreamSummary.self, from: Data(json.utf8))
        #expect(summary.publisher == LiveStreamOrigin(kind: .unknown, sessionId: "s9"))
        #expect(summary.origin == nil)
    }
}
