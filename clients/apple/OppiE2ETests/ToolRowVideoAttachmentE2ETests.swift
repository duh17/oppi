import Foundation
import XCTest

/// Paired-server proof for a tool result that returns a video in `details.media[]`:
/// the MP4 is materialized as a session attachment, appears in the tool row, and
/// launches the authenticated native video player.
@MainActor
final class ToolRowVideoAttachmentE2ETests: E2ETestCase {
    func testMediaVideoAttachmentPlaysBackFromToolRow() throws {
        let (_, fileName) = try publishVideoToolRow()

        let videoTitle = app.descendants(matching: .any)["toolRow.videoAttachment.title"]
        let videoSubtitle = app.descendants(matching: .any)["toolRow.videoAttachment.subtitle"]
        let videoPlayButton = app.descendants(matching: .any)["toolRow.videoAttachment.play"]
        XCTAssertTrue(videoTitle.waitForExistence(timeout: 10), "Expanded video title did not appear")
        XCTAssertTrue(videoSubtitle.waitForExistence(timeout: 5), "Expanded video subtitle did not appear")
        XCTAssertTrue(videoPlayButton.waitForExistence(timeout: 5), "Expanded video play button did not appear")
        XCTAssertEqual(videoTitle.label, fileName)
        XCTAssertTrue(videoSubtitle.label.contains("video/mp4"), "Video subtitle should describe MP4 media")

        tap(videoPlayButton, named: "tool row video play button", timeout: 5)
        XCTAssertTrue(
            app.otherElements["videoPlayer.native"].waitForExistence(timeout: 15),
            "Native video player did not launch from the tool row"
        )

        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        try saveLabScreenshot(name: "tool-row-video-attachment-playback-e2e")
    }

    /// The tool row's Play pushes the full-screen `.video` reader; its own
    /// Back and the chat's Back must each land once (reader, then list).
    func testFullScreenVideoReaderBackReturnsToChatThenSessionList() throws {
        let (_, fileName) = try publishVideoToolRow()

        let videoPlayButton = app.descendants(matching: .any)["toolRow.videoAttachment.play"]
        XCTAssertTrue(videoPlayButton.waitForExistence(timeout: 10), "Expanded video play button did not appear")
        tap(videoPlayButton, named: "tool row video play button", timeout: 5)

        let readerBack = app.buttons["fullscreen-video.back"]
        XCTAssertTrue(
            readerBack.waitForExistence(timeout: 15),
            "Full-screen video reader did not appear for \(fileName)"
        )
        let player = app.otherElements["videoPlayer.native"]
        XCTAssertTrue(player.waitForExistence(timeout: 15), "Reader video player did not appear")
        try saveLabScreenshot(name: "tool-row-video-attachment-reader")

        readerBack.tap()
        XCTAssertTrue(
            waitForElementToExist(app.textViews["chat.input"], timeout: 10),
            "Reader Back did not return to the chat"
        )

        let chatBack = app.buttons["chat.toolbar.back"]
        XCTAssertTrue(chatBack.waitForExistence(timeout: 10), "Chat Back did not appear after the reader")
        chatBack.tap()
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 15),
            "Chat Back did not reach the session list. chatBack=\(app.buttons["chat.toolbar.back"].exists)"
        )
        XCTAssertTrue(
            waitUntilGone(app.textViews["chat.input"], timeout: 5),
            "Chat stayed on screen after Back to the session list"
        )
    }

    private func publishVideoToolRow() throws -> (toolId: String, fileName: String) {
        createAndEnterSession()
        _ = waitForWebSocketConnected(timeout: 20)
        let sessionId = waitForFocusedSessionId(timeout: 20)
        let toolId = "video-tool-row-e2e-\(UUID().uuidString.prefix(6).lowercased())"
        let (videoData, fileName) = try videoFixture()

        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "extension_ui_notification",
            "method": "setToolsExpanded",
            "toolsExpanded": false,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_start",
            "tool": "video_tool",
            "toolCallId": toolId,
            "args": ["source": "demo-run.mp4"],
        ])

        let summary = [
            "Recording stored as a session attachment.",
            "Source: demo-run.mp4",
            "MP4: stored session attachment",
            "Duration: 9.4s",
        ].joined(separator: "\n")

        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_output",
            "toolCallId": toolId,
            "output": summary,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_end",
            "tool": "video_tool",
            "toolCallId": toolId,
            "details": [
                "expandedText": summary,
                "presentationFormat": "markdown",
                "source": "demo-run.mp4",
                "media": [[
                    "kind": "video",
                    "mimeType": "video/mp4",
                    "fileName": fileName,
                    "sizeBytes": videoData.count,
                    "width": 640,
                    "height": 360,
                    "base64": videoData.base64EncodedString(),
                ]],
            ],
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])

        let toolRow = app.descendants(matching: .any)["chat.timeline.row.\(toolId)"]
        XCTAssertTrue(toolRow.waitForExistence(timeout: 10), "Video tool row did not appear")
        tapToolRowChrome(toolRow)
        return (toolId, fileName)
    }

    /// The bundle's H.264 fixture, so the journey runs in every lane instead of skipping.
    private func videoFixture() throws -> (data: Data, fileName: String) {
        (try E2EFixtures.data("known-good-h264", "mp4"), "known-good-h264.mp4")
    }

    private func tapToolRowChrome(_ row: XCUIElement) {
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Tool row did not exist before tap")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.16)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return !element.exists
    }
}
