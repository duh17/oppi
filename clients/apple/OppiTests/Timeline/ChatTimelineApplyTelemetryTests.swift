import Foundation
import Testing
@testable import Oppi

/// `app.timeline_apply` says which row kind's work dominated a slow apply and
/// how much of it was Auto Layout measuring, so a slow apply can be traced to
/// the rows UIKit configured and sized inside it.
@MainActor
@Suite("Chat timeline apply telemetry")
struct ChatTimelineApplyTelemetryTests {
    @Test("an apply names the row kind with the most configure and sizing time, and its sizing time")
    func applyCarriesDominantRowKindAndSelfSizingTime() throws {
        let capture = TelemetryCapture()
        capture.runSync {
            let token = ChatTimelinePerf.beginCollectionApply(itemCount: 12, changedCount: 3)
            let now = ChatTimelinePerf.timestampNs()
            // A tool row has the single longest configure (4 ms), but the
            // assistant row's configure and measuring together (2 + 6 ms) win.
            ChatTimelinePerf.recordRowConfigure(kind: .tool, startNs: now - 4_000_000)
            ChatTimelinePerf.recordRowConfigure(kind: .assistant, startNs: now - 2_000_000)
            ChatTimelinePerf.recordRowMeasure(kind: .assistant, startNs: now - 6_000_000)
            ChatTimelinePerf.recordRowMeasure(kind: .user, startNs: now - 1_000_000)
            // Over the 4 ms emit floor.
            Thread.sleep(forTimeInterval: 0.005)
            ChatTimelinePerf.endCollectionApply(token)
        }

        let apply = try #require(capture.events(named: "app.timeline_apply").only)
        #expect(apply.tags?["row_kind"] == "assistant")
        let selfSizingMs = try #require(apply.fields["self_sizing_ms"])
        #expect(selfSizingMs >= 7, "both measures count, whatever their kind")
        #expect(selfSizingMs < 7 + 4, "configure time is not self-sizing time")
        // The apply's own timing and counts are unchanged.
        let durationMs = try #require(apply.fields["duration_ms"])
        #expect(durationMs >= 5)
        #expect(apply.fields["items"] == 12)
        #expect(apply.fields["changed"] == 3)
    }

    @Test("row work outside an apply does not carry into the next one")
    func rowWorkOutsideAnApplyIsNotAttributed() throws {
        let capture = TelemetryCapture()
        capture.runSync {
            let now = ChatTimelinePerf.timestampNs()
            ChatTimelinePerf.recordRowConfigure(kind: .tool, startNs: now - 9_000_000)
            ChatTimelinePerf.recordRowMeasure(kind: .tool, startNs: now - 9_000_000)

            let token = ChatTimelinePerf.beginCollectionApply(itemCount: 4, changedCount: 0)
            Thread.sleep(forTimeInterval: 0.005)
            ChatTimelinePerf.endCollectionApply(token)

            // After the apply closed: still not attributed to anything.
            ChatTimelinePerf.recordRowMeasure(kind: .assistant, startNs: now - 9_000_000)
        }

        let apply = try #require(capture.events(named: "app.timeline_apply").only)
        #expect(apply.tags?["row_kind"] == nil, "no row was configured or measured inside the apply")
        #expect(apply.fields["self_sizing_ms"] == 0)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
