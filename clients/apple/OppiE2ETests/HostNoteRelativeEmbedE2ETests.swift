import Foundation
import XCTest

/// Paired-server proof that a note which is in no workspace — a plain host file,
/// opened from a wiki link in chat — draws the table a relative embed beside it
/// names. The note and `laps.csv` sit in one folder that no workspace mounts, so
/// the embed reads from the note's own folder: a host note has no workspace root.
///
/// The oracle is the drawn table grid. Before the note's folder was the base, the
/// block showed its "Can't read the table's file" card instead.
@MainActor
final class HostNoteRelativeEmbedE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var notePath = ""

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }

    override var e2eAutoOpenWorkspaceName: String { workspaceName }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
        application.launchEnvironment["OPPI_E2E_DIAGNOSTICS"] = "1"
    }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "host-note-embed-\(suffix)"
        let workspaceFixture = try createLabWorkspaceFileFixture(
            directoryName: workspaceName,
            filename: "README.md",
            base64: Data("# Host note embed\n".utf8).base64EncodedString()
        )
        _ = try createLabWorkspace(named: workspaceName, hostMount: workspaceFixture.hostMount)

        // One folder that no workspace mounts: the note and its table are plain host files.
        let hostDirectory = "host-note-files-\(suffix)"
        let note = try createLabWorkspaceFileFixture(
            directoryName: hostDirectory,
            filename: Self.noteName,
            base64: Data(Self.note.utf8).base64EncodedString()
        )
        notePath = note.filePath
        for (name, text) in [("laps.csv", Self.lapsCSV), ("run.csv", Self.runCSV)] {
            _ = try createLabWorkspaceFileFixture(
                directoryName: hostDirectory,
                filename: name,
                base64: Data(text.utf8).base64EncodedString()
            )
        }
    }

    func testAHostNoteDrawsTheTableItsRelativeEmbedNames() throws {
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)

        let message = "Open the note: [[\(notePath)|Open the host note]]"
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

        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", "Open the host note")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20), "The host note link did not appear: \(app.debugDescription)")
        tap(link, named: "host note link")

        // The embed's file is beside the note, not at a workspace root: the grid is the proof,
        // and a note that could not read it would show the chart card instead.
        let table = app.descendants(matching: .any)["delimited-table.grid"].firstMatch
        XCTAssertTrue(
            table.waitForExistence(timeout: 25),
            "A host note's relative embed did not draw a table: \(app.debugDescription)"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["vegaLite.card"].firstMatch.exists,
            "The embedded table shows a card instead of its file: \(app.debugDescription)"
        )
        try saveScreenshot("host-note-relative-embed")
    }

    // MARK: Fixtures

    nonisolated private static let noteName = "release.md"

    nonisolated private static let note = """
    # Release preflight

    The table below is a file beside this note.

    ![[laps.csv]]

    ## Runs

    ![[run.csv]]
    """

    nonisolated private static let lapsCSV = """
    lap,pace,hr
    1,4:32,148
    2,4:28,152
    3,4:35,150
    """

    nonisolated private static let runCSV = """
    run,sport,miles
    Mon,Run,5.2
    Tue,Ride,18.4
    """

    // MARK: Screenshots

    /// The whole screen, upright, attached and in `/tmp/oppi-screenshots/`.
    private func saveScreenshot(_ name: String) throws {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screenshot.pngRepresentation.write(to: directory.appendingPathComponent("\(name).png"))
    }
}
