import Foundation
import Testing
import UIKit
@testable import Oppi

/// `RenderPreviewController`: what this app declares to each server, which requests it refuses
/// and why, and the draw it starts at once for any other.
@Suite("Render preview controller")
@MainActor
struct RenderPreviewControllerTests {
    // MARK: Offer

    @Test func onlyAServerThatOffersRenderPreviewIsSentTheFrame() async throws {
        let harness = Harness()
        let old = FakeRenderServer(request: Harness.request("rr1"))
        old.offersRenderPreview = false
        harness.servers["old"] = old
        harness.controller.streamConnected(serverId: "s1")
        harness.controller.streamConnected(serverId: "old")
        harness.controller.scenePhaseChanged(.active)

        #expect(await waitForMainActorCondition { harness.server.frames.count == 2 })
        #expect(old.frames.isEmpty, "A server without capabilities.renderPreview v1 is sent nothing")
    }

    @Test func theFrameSaysThePhaseLockAndSwitchAsTheServerReadsThem() async throws {
        let harness = Harness()
        harness.controller.scenePhaseChanged(.active)
        harness.locked = true
        harness.controller.scenePhaseChanged(.background)
        #expect(await waitForMainActorCondition { harness.server.frames.count == 2 })

        var sent: [NSDictionary] = []
        for frame in harness.server.frames {
            sent.append(try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(frame)) as? NSDictionary))
        }
        #expect(sent.last == [
            "type": "render_provider", "v": 1, "available": true, "phase": "background", "locked": true,
            "idiom": "phone", "window": [393, 852], "build": "1.2.0 (62)",
        ] as NSDictionary)
        #expect(sent.first?["phase"] as? String == "active")
        #expect(sent.first?["locked"] as? Bool == false)

        // Draw Previews for Agents switched off: every server hears it at once.
        harness.enabled = false
        harness.controller.announce()
        #expect(await waitForMainActorCondition { harness.server.frames.count == 3 })
        #expect(harness.server.frames.last?.available == false)
    }

    // MARK: Refusals

    @Test func aSubjectKindThisBuildDoesNotKnowIsRefusedAsUnsupported() async throws {
        let harness = Harness(active: true)
        harness.server.request.subject = .unsupported(kind: "view")
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states == ["refused:unsupported_subject"] })
        #expect(harness.drawings.isEmpty)
    }

    @Test func anAppSwitchedOffSinceItDeclaredRefusesAsSwitchedOff() async throws {
        let harness = Harness(active: true)
        harness.enabled = false
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states == ["refused:switched_off"] })
        #expect(harness.drawings.isEmpty)
    }

    @Test func aLockedAppRefusesAsLocked() async throws {
        let harness = Harness(active: true)
        harness.locked = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states == ["refused:locked"] })
        #expect(harness.drawings.isEmpty)
    }

    @Test func anIOSAppNotInFrontRefusesAsNotActive() async throws {
        let harness = Harness()
        harness.controller.scenePhaseChanged(.inactive)
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states == ["refused:not_active"] })
        #expect(harness.drawings.isEmpty)
    }

    @Test func oneRequestAtATimeAcrossServers() async throws {
        let harness = Harness(active: true)
        let other = FakeRenderServer(request: Harness.request("rr2"))
        harness.servers["s2"] = other
        harness.holdsDraw = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.drawings.count == 1 })

        harness.controller.requested(serverId: "s2", requestId: "rr2")
        #expect(await waitForMainActorCondition { other.states == ["refused:busy"] })
        harness.holdsDraw = false
        #expect(await waitForMainActorCondition { harness.server.states == ["drawing", "done"] })
    }

    // MARK: Drawing

    @Test func aRequestDrawsAtOnceAtTheSurfaceWidthAndUploadsEveryPageBeforeDone() async throws {
        let harness = Harness(active: true)
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states.last == "done" })
        #expect(harness.server.states == ["drawing", "done"])
        #expect(harness.server.pages.map(\.n) == [1, 2])
        let drawing = try #require(harness.drawings.first)
        #expect(drawing.page.contentWidth == 345, "Transcript chat at 393: the row column less the reply's padding")
        #expect(drawing.page.width == 393, "The page is the window's width")
        #expect(drawing.page.verticalPadding == RenderPreviewController.pageMargin)
        #expect(drawing.idiom == .phone && drawing.window == 393)
        #expect(drawing.access.identity.liveData == .loaded(defaults: [:], refreshes: false),
                "Data sources load without the Load live data tap")

        // Done: the next request draws, not refused as busy. A wide window centres the capped
        // column across the page, and keeps the same small margin above and below.
        harness.server.request = Harness.request("rr3", window: 1440)
        harness.controller.requested(serverId: "s1", requestId: "rr3")
        #expect(await waitForMainActorCondition { harness.drawings.count == 2 })
        let wide = harness.drawings[1].page
        #expect(wide.contentWidth == 744 && wide.horizontalPadding == 348 && wide.width == 1440)
        #expect(wide.verticalPadding == RenderPreviewController.pageMargin)
    }

    @Test func aDrawStillUnderWayWhenTheBackgroundWindowClosesIsAbandoned() async throws {
        let harness = Harness(active: true)
        harness.holdsDraw = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.drawings.count == 1 })
        // Leaving the foreground lets the draw go on inside the borrowed window.
        harness.controller.scenePhaseChanged(.background)
        #expect(harness.server.states == ["drawing"])

        harness.controller.backgroundWindowClosing()
        harness.holdsDraw = false
        #expect(await waitForMainActorCondition { harness.server.states.last == "refused:not_active" })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            harness.server.states == ["drawing", "refused:not_active"] && harness.server.pages.isEmpty
        })

        // Back in front: the next request draws, not refused as busy.
        harness.controller.scenePhaseChanged(.active)
        harness.server.request = Harness.request("rr2")
        harness.controller.requested(serverId: "s1", requestId: "rr2")
        #expect(await waitForMainActorCondition { harness.server.states.last == "done" })
    }

    @Test func settledStopsADraw() async throws {
        let harness = Harness(active: true)
        harness.holdsDraw = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.drawings.count == 1 })
        harness.controller.settled(serverId: "s1", requestId: "rr1")
        harness.holdsDraw = false
        // A draw the server ended uploads nothing more and posts nothing.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            harness.server.states == ["drawing"] && harness.server.pages.isEmpty
        })
    }

    @Test func aSettledDrawHoldsTheAppUntilItsExportReturns() async throws {
        let harness = Harness(active: true)
        harness.holdsDraw = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.drawings.count == 1 })
        // The server timed it out and sends the next queued request at once.
        harness.controller.settled(serverId: "s1", requestId: "rr1")
        harness.server.request = Harness.request("rr2")
        harness.controller.requested(serverId: "s1", requestId: "rr2")
        #expect(await waitForMainActorCondition { harness.server.states == ["drawing", "refused:busy"] })
        #expect(harness.drawings.count == 1, "No second export starts beside the first")

        // The first export returns: it posts nothing, and the app is free again.
        harness.holdsDraw = false
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            harness.server.states == ["drawing", "refused:busy"] && harness.server.pages.isEmpty
        })
        harness.server.request = Harness.request("rr3")
        harness.controller.requested(serverId: "s1", requestId: "rr3")
        #expect(await waitForMainActorCondition { harness.server.states.last == "done" })
        #expect(harness.server.states == ["drawing", "refused:busy", "drawing", "done"])
    }

    @Test func switchingOffOrLockingMidDrawAbandonsItWithThatReason() async throws {
        let harness = Harness(active: true)
        harness.holdsDraw = true
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.drawings.count == 1 })
        harness.enabled = false
        harness.controller.announce()
        #expect(await waitForMainActorCondition { harness.server.states == ["drawing", "refused:switched_off"] })
        harness.holdsDraw = false
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            harness.server.states == ["drawing", "refused:switched_off"] && harness.server.pages.isEmpty
        })

        harness.enabled = true
        harness.holdsDraw = true
        harness.server.request = Harness.request("rr2")
        harness.controller.requested(serverId: "s1", requestId: "rr2")
        #expect(await waitForMainActorCondition { harness.drawings.count == 2 })
        harness.locked = true
        harness.controller.announce()
        #expect(await waitForMainActorCondition { harness.server.states.last == "refused:locked" })
        harness.holdsDraw = false
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            harness.server.states == ["drawing", "refused:switched_off", "drawing", "refused:locked"]
                && harness.server.pages.isEmpty
        })
    }

    @Test func theMacDrawsWhileNotInFront() async throws {
        let harness = Harness(worksInBackground: true)
        harness.controller.scenePhaseChanged(.background)
        harness.controller.requested(serverId: "s1", requestId: "rr1")
        #expect(await waitForMainActorCondition { harness.server.states == ["drawing", "done"] })
        // Its background window never closes a draw.
        harness.controller.backgroundWindowClosing()
        #expect(harness.server.states == ["drawing", "done"])
    }

    // MARK: Width

    @Test func contentWidthIsTheWindowLessTheSurfacesInsets() {
        func width(_ window: Double, _ surface: RenderPreviewDeviceReport.Surface, _ style: ChatTimelineChromeStyle) -> Double {
            RenderPreviewWidth.contentWidth(window: window, surface: surface, chatStyle: style)
        }
        // Appendix B: min(window, 792) − 32, less 10 + 6 in the transcript style.
        #expect(width(393, .chat, .conversation) == 361)
        #expect(width(393, .chat, .standard) == 345)
        #expect(width(744, .chat, .conversation) == 712)
        #expect(width(744, .chat, .standard) == 696)
        #expect(width(1024, .chat, .conversation) == 760)
        #expect(width(1024, .chat, .standard) == 744)
        // A plugin page: an inset-grouped list capped at 760, 16 pt margins compact, 20 regular.
        #expect(width(393, .page, .standard) == 361)
        #expect(width(744, .page, .standard) == 704)
        #expect(width(1024, .page, .conversation) == 720)
    }
}

// MARK: - Doubles

@MainActor
private final class Harness {
    var servers: [String: any RenderPreviewServer] = [:]
    let server: FakeRenderServer
    var enabled = true
    var locked = false
    var drawings: [RenderPreviewController.Drawing] = []
    /// While true, a draw waits.
    var holdsDraw = false
    private(set) var controller: RenderPreviewController!

    init(active: Bool = false, worksInBackground: Bool = false) {
        server = FakeRenderServer(request: Self.request("rr1"))
        servers["s1"] = server
        controller = RenderPreviewController(environment: RenderPreviewController.Environment(
            idiom: .phone,
            worksInBackground: worksInBackground,
            isEnabled: { [weak self] in self?.enabled ?? true },
            isLocked: { [weak self] in self?.locked ?? false },
            window: { [393, 852] },
            build: "1.2.0 (62)",
            chatStyle: { .standard },
            draw: { [weak self] drawing in
                self?.drawings.append(drawing)
                while self?.holdsDraw == true { try? await Task.sleep(for: .milliseconds(10)) }
                return FileShareService.MarkdownExportPages(
                    pngs: [Data([0x89, 0x50, 0x4E, 0x47, 1]), Data([0x89, 0x50, 0x4E, 0x47, 2])],
                    neededPages: 2,
                    report: RenderPreviewDeviceReport(
                        renderer: .init(
                            idiom: drawing.idiom, surface: drawing.surface, window: drawing.window,
                            contentWidth: Double(drawing.page.contentWidth), scale: 2, theme: "dark",
                            textSize: "L", build: "1.2.0 (62)"
                        ),
                        pages: [.init(n: 1, width: 393, height: 750), .init(n: 2, width: 393, height: 120)],
                        blocks: []
                    ),
                    mainThreadMs: 40
                )
            }
        ))
        controller.attach { [weak self] in self?.servers ?? [:] }
        if active { controller.scenePhaseChanged(.active) }
    }

    static func request(_ id: String, window: Double = 393) -> RenderPreviewRequest {
        RenderPreviewRequest(
            v: 1,
            id: id,
            caller: .init(
                kind: .session, sessionId: "sess-1", sessionName: "Training page", agentId: "agent-coach",
                agentName: "Coach", workspaceId: "ws-kypu", workspaceName: "kypu"
            ),
            subject: .document(.init(
                markdown: "# Training\n\nWeekly distance.\n", sourceFilePath: "notes/training.md",
                workspaceId: "ws-kypu", surface: .chat
            )),
            page: .init(window: window, scale: 2, pageHeight: 750, maxPages: 4)
        )
    }
}

@MainActor
private final class FakeRenderServer: RenderPreviewServer {
    var offersRenderPreview = true
    var request: RenderPreviewRequest
    var frames: [RenderProviderFrame] = []
    /// Each state posted: `state`, or `state:reason` for a refusal.
    var states: [String] = []
    var pages: [(n: Int, png: Data)] = []

    init(request: RenderPreviewRequest) {
        self.request = request
    }

    func sendRenderProviderFrame(_ frame: RenderProviderFrame) async -> Bool {
        frames.append(frame)
        return true
    }

    func fetchRenderRequest(id: String) async throws -> RenderPreviewRequest { request }

    func postRenderState(id: String, _ state: RenderPreviewStatePost) async throws {
        let json = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any]) ?? [:]
        let name = json["state"] as? String ?? "?"
        states.append((json["reason"] as? String).map { "\(name):\($0)" } ?? name)
    }

    func putRenderPage(id: String, n: Int, png: Data) async throws {
        pages.append((n, png))
    }

    func renderResourceAccess(
        caller: RenderPreviewRequest.Caller,
        document: RenderPreviewRequest.Subject.Document
    ) -> MarkdownResourceAccess { .empty }
}
