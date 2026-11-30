import Foundation
import Testing
@testable import Oppi

/// `protocol/render-preview.json`'s device side, as the server's broker reads
/// and writes it (`server/tests/render-preview-fixtures.ts`): the frame an app
/// offers to draw with, the events, the request it reads, and each state it
/// posts.
@Suite("Render preview wire contract")
struct RenderPreviewWireTests {
    private static func fixture() throws -> [String: Any] {
        try #require(
            JSONSerialization.jsonObject(with: ProtocolFixtures.data("render-preview.json")) as? [String: Any]
        )
    }

    /// One section's bytes, integers kept whole.
    private static func section(_ path: String...) throws -> Data {
        var value: Any = try fixture()
        for key in path {
            value = try #require((value as? [String: Any])?[key], "no \(path.joined(separator: "."))")
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private static func json(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    @Test func providerFrameIsTheOneTheServerReads() throws {
        let frame = RenderProviderFrame(
            available: true,
            phase: .active,
            locked: false,
            idiom: .phone,
            window: [393, 852],
            build: "1.2.0 (62)"
        )
        let encoded = try JSONEncoder().encode(frame)
        #expect(try Self.json(encoded) == Self.json(Self.section("provider")))
        #expect(try JSONDecoder().decode(RenderProviderFrame.self, from: Self.section("provider")) == frame)
        // The stream parses no client frame over 1,024 bytes.
        #expect(encoded.count <= 1_024)
    }

    @Test func eventsDecodeAsAppEvents() throws {
        let requested = try JSONDecoder().decode(
            AppEventMessage.self,
            from: Self.section("events", "render_requested")
        )
        #expect(requested == .renderRequested(
            requestId: "rr_8f2cK1x0aQ9b",
            expiresAt: 1_764_400_120_000,
            emittedAt: 1_764_400_000_000
        ))
        let settled = try JSONDecoder().decode(AppEventMessage.self, from: Self.section("events", "render_settled"))
        #expect(settled == .renderSettled(
            requestId: "rr_8f2cK1x0aQ9b",
            outcome: .cancelled,
            emittedAt: 1_764_400_009_000
        ))
    }

    @Test func requestDecodes() throws {
        let request = try JSONDecoder().decode(RenderPreviewRequest.self, from: Self.section("request"))
        #expect(request == RenderPreviewRequest(
            v: 1,
            id: "rr_8f2cK1x0aQ9b",
            expiresAt: 1_764_400_120_000,
            caller: .init(
                kind: .session,
                sessionId: "9b1c5e2a-0d4f-4c7e-9a51-3f0e6b2d8c10",
                sessionName: "Training page",
                agentId: "agent-coach",
                agentName: "Coach",
                workspaceId: "ws-kypu",
                workspaceName: "kypu"
            ),
            subject: .document(.init(
                markdown: "# Training\n\nWeekly distance and the long runs.\n",
                sourceFilePath: "notes/training.md",
                workspaceId: "ws-kypu",
                surface: .chat
            )),
            page: .init(window: 393, scale: 2, pageHeight: 750, maxPages: 4)
        ))
    }

    @Test func aSubjectKindThisBuildDoesNotKnowIsUnsupported() throws {
        let subject = try JSONDecoder().decode(
            RenderPreviewRequest.Subject.self,
            from: Data(#"{"kind":"view","viewId":"oppi.mcp"}"#.utf8)
        )
        #expect(subject == .unsupported(kind: "view"))
    }

    @Test func everyStatePostEncodesAsTheFixtureSaysTheServerReadsIt() throws {
        let states = try #require(try Self.json(Self.section("state")).objectValue)
        let report = try JSONDecoder().decode(
            RenderPreviewDeviceReport.self,
            from: Self.section("state", "done", "report")
        )
        let posts: [String: RenderPreviewStatePost] = [
            "awaiting_approval": .awaitingApproval,
            "drawing": .drawing(scope: "session"),
            "done": .done(report: report),
            "denied": .denied,
            "refused": .refused(.notActive),
            "failed": .failed(message: "The chart's data did not load in time."),
        ]
        #expect(Set(posts.keys) == Set(states.keys))
        for (state, post) in posts {
            #expect(try Self.json(JSONEncoder().encode(post)) == states[state], "\(state)")
        }
    }
}
