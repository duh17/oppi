import Foundation
import XCTest

/// Paired-server proof that an inline markdown audio card labels the clip
/// before playback from the server's read of its headers: the length instead
/// of `0:00 / --:--`, and the title and artist its tags state.
@MainActor
final class InlineAudioDurationE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var audioPath = ""
    nonisolated(unsafe) private var taggedAudioPath = ""

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }

    override var e2eAutoOpenWorkspaceName: String { workspaceName }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
    }

    override func seedE2EFixtures() throws {
        workspaceName = "inline-audio-\(UUID().uuidString.prefix(8).lowercased())"
        let fixture = try createLabWorkspaceFileFixture(
            directoryName: workspaceName,
            filename: "take-4bit-overlap.wav",
            base64: Self.silentWAVBase64(durationSeconds: 3.5)
        )
        audioPath = fixture.filePath
        taggedAudioPath = try createLabWorkspaceFileFixture(
            directoryName: workspaceName,
            filename: "harbor-lights.mp3",
            base64: Self.taggedMP3Base64(
                title: "Harbor Lights",
                artist: "Mara Ellison",
                album: "Low Tide Sessions",
                durationSeconds: 4
            )
        ).filePath
        _ = try createLabWorkspace(named: workspaceName, hostMount: fixture.hostMount)
    }

    func testInlineAudioShowsLengthBeforePlayback() throws {
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)

        let message = """
        Latest take:

        ![[\(audioPath)]]

        Done.
        """
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end",
            "role": "assistant",
            "content": message,
            "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])

        let play = app.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", ".audio.play")).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20), "Inline audio card did not appear")
        let time = app.staticTexts.matching(NSPredicate(format: "identifier ENDSWITH %@", ".audio.time")).firstMatch
        let labeled = NSPredicate(format: "label == %@", "0:03")
        let result = XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: labeled, object: time)],
            timeout: 15
        )
        try saveLabScreenshot(name: "inline-audio-duration-idle")
        XCTAssertEqual(result, .completed, "Idle card should show the clip length; got '\(time.label)'")
        XCTAssertEqual(play.label, "Play audio")
    }

    /// A tagged file is named by its title, artist and album, in its card and
    /// in the full player, which also states the format; a file without tags
    /// keeps its file name.
    func testInlineAudioNamesTheClipFromItsTags() throws {
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)

        let message = """
        The mastered track and the rough take:

        ![[\(taggedAudioPath)]]

        ![[\(audioPath)]]
        """
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end",
            "role": "assistant",
            "content": message,
            "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])

        let taggedTitle = cardText("title", of: taggedAudioPath)
        XCTAssertTrue(
            waitForLabel("Harbor Lights", of: taggedTitle, timeout: 20),
            "The tagged card should show its title tag; got '\(taggedTitle.label)'"
        )
        XCTAssertEqual(cardText("subtitle", of: taggedAudioPath).label, "Mara Ellison — Low Tide Sessions")
        XCTAssertTrue(
            waitForLabel("0:03", of: cardText("time", of: audioPath), timeout: 15),
            "The untagged card did not finish reading its headers"
        )
        XCTAssertEqual(cardText("title", of: audioPath).label, "take-4bit-overlap.wav")
        XCTAssertFalse(cardText("subtitle", of: audioPath).exists, "A file without tags has no artist line")
        try saveLabScreenshot(name: "inline-audio-tags-cards")

        let playerTitle = app.staticTexts["audioLyrics.title"]
        let playerSubtitle = app.staticTexts["audioLyrics.subtitle"]
        let playerDetails = app.staticTexts["audioLyrics.details"]
        tap(cardButton("expand", of: audioPath), named: "untagged card expand")
        XCTAssertTrue(
            waitForLabel("take-4bit-overlap.wav", of: playerTitle, timeout: 10),
            "The player should fall back to the file name; got '\(playerTitle.label)'"
        )
        XCTAssertFalse(playerSubtitle.exists, "A file without tags has no artist line")
        XCTAssertEqual(playerDetails.label, "PCM · 128 kbps")
        try saveLabScreenshot(name: "inline-audio-untagged-player")
        tap(app.buttons["fullscreen-audio.back"], named: "player back")

        tap(cardButton("expand", of: taggedAudioPath), named: "tagged card expand")
        XCTAssertTrue(
            waitForLabel("Harbor Lights", of: playerTitle, timeout: 10),
            "The player should show the title tag; got '\(playerTitle.label)'"
        )
        XCTAssertEqual(playerSubtitle.label, "Mara Ellison — Low Tide Sessions")
        XCTAssertEqual(playerDetails.label, "MP3 · 128 kbps")
        try saveLabScreenshot(name: "inline-audio-tags-player")

        // The file viewer reads the headers itself: its bar names the file, and
        // the player under it the track.
        tap(app.buttons["audioLyrics.openFile"], named: "player open file")
        let viewerBar = app.navigationBars.matching(NSPredicate(format: "identifier ENDSWITH %@", "/harbor-lights.mp3")).firstMatch
        XCTAssertTrue(viewerBar.waitForExistence(timeout: 15), "The file viewer did not open the tagged file")
        XCTAssertTrue(
            waitForLabel("Harbor Lights", of: playerTitle, timeout: 10),
            "The file viewer's player should show the title tag; got '\(playerTitle.label)'"
        )
        XCTAssertEqual(playerSubtitle.label, "Mara Ellison — Low Tide Sessions")
        XCTAssertEqual(playerDetails.label, "MP3 · 128 kbps")
        try saveLabScreenshot(name: "inline-audio-tags-file-viewer")
    }

    /// The chat's now-playing pill is the converted surface: while the clip's
    /// own card is on screen the pill stays away, and once the card scrolls
    /// off, tapping the pill's title opens the drawer above the composer.
    func testNowPlayingPillTitleOpensTheDrawer() throws {
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)

        let take = """
        Latest take:

        ![[\(audioPath)]]
        """
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": take])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end",
            "role": "assistant",
            "content": take,
            "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])

        let play = app.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", ".audio.play")).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20), "Inline audio card did not appear")
        tap(play, named: "inline audio play")
        // A paused clip keeps the pill up while the card scrolls away; the
        // simulated clip is only a few seconds long.
        let playing = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Pause audio"),
            object: play
        )
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 15), .completed, "The clip did not start")
        tap(play, named: "inline audio pause")

        let longAnswer = (1...40)
            .map { "Line \($0) of the follow-up answer." }
            .joined(separator: "\n\n")
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": longAnswer])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end",
            "role": "assistant",
            "content": longAnswer,
            "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
        XCTAssertTrue(
            waitForTimelineTextContaining("Line 40 of the follow-up answer.", timeout: 20),
            "The follow-up answer did not push the audio card off screen"
        )

        let pill = app.descendants(matching: .any)["chat.nowPlaying.pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "The now-playing pill did not appear")
        let title = app.buttons["chat.nowPlaying.pill.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), "The pill has no title control")
        tap(title, named: "now playing pill title")
        XCTAssertTrue(
            app.descendants(matching: .any)["chat.nowPlaying.drawer"].waitForExistence(timeout: 5),
            "Activating the pill's title must expand the drawer"
        )
        try saveLabScreenshot(name: "now-playing-pill-drawer")
    }

    /// One card's label in the timeline: `title`, `subtitle`, or `time`.
    private func cardText(_ part: String, of path: String) -> XCUIElement {
        app.staticTexts.matching(cardPart(part, of: path)).firstMatch
    }

    private func cardButton(_ part: String, of path: String) -> XCUIElement {
        app.buttons.matching(cardPart(part, of: path)).firstMatch
    }

    /// A card's playback item ID ends with its file path.
    private func cardPart(_ part: String, of path: String) -> NSPredicate {
        NSPredicate(format: "identifier ENDSWITH %@", "\(path).audio.\(part)")
    }

    private func waitForLabel(_ label: String, of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", label),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// A constant-bitrate MP3 (MPEG-1 Layer III, 128 kbit/s, 44.1 kHz, mono) of
    /// silent frames behind an ID3v2.3 tag with these text frames.
    nonisolated private static func taggedMP3Base64(
        title: String,
        artist: String,
        album: String,
        durationSeconds: Double
    ) -> String {
        func textFrame(_ id: String, _ text: String) -> Data {
            // Encoding byte 0: ISO-8859-1, which these ASCII values are.
            let payload = Data([0]) + Data(text.utf8)
            var frame = Data(id.utf8)
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
            frame.append(contentsOf: [0, 0])
            return frame + payload
        }
        let frames = textFrame("TIT2", title) + textFrame("TPE1", artist) + textFrame("TALB", album)
        // The tag size is synchsafe: seven bits per byte.
        let size = frames.count
        var data = Data("ID3".utf8) + Data([3, 0, 0])
        data.append(contentsOf: [3, 2, 1, 0].map { UInt8((size >> ($0 * 7)) & 0x7f) })
        data.append(frames)
        // 144 * 128000 / 44100 = 417 bytes a frame; all-zero side info decodes to silence.
        let frameLength = 417
        let frameCount = Int((durationSeconds * 128_000 / 8 / Double(frameLength)).rounded())
        var frame = Data([0xFF, 0xFB, 0x90, 0xC4])
        frame.append(Data(count: frameLength - 4))
        for _ in 0..<frameCount { data.append(frame) }
        return data.base64EncodedString()
    }

    /// 16-bit mono PCM silence; the server reads the length from this header.
    nonisolated private static func silentWAVBase64(sampleRate: UInt32 = 8_000, durationSeconds: Double) -> String {
        let dataByteCount = UInt32(Double(sampleRate) * durationSeconds) * 2
        var data = Data()
        func appendUInt16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8)
        appendUInt32(36 + dataByteCount)
        data.append(contentsOf: "WAVEfmt ".utf8)
        appendUInt32(16)
        appendUInt16(1)
        appendUInt16(1)
        appendUInt32(sampleRate)
        appendUInt32(sampleRate * 2)
        appendUInt16(2)
        appendUInt16(16)
        data.append(contentsOf: "data".utf8)
        appendUInt32(dataByteCount)
        data.append(Data(count: Int(dataByteCount)))
        return data.base64EncodedString()
    }
}
