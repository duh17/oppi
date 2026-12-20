import Foundation
import XCTest

/// Workspace fixture for paired-server screenshot and layout labs.
///
/// Keep these fixtures small: they run against the real E2E server and should
/// make the product state visible without turning screenshots into endurance
/// tests.
struct E2ELabWorkspaceFixture {
    let name: String
    let activeSessionCount: Int
    let stoppedSessionCount: Int

    init(
        _ name: String,
        activeSessionCount: Int = 0,
        stoppedSessionCount: Int = 0
    ) {
        self.name = name
        self.activeSessionCount = activeSessionCount
        self.stoppedSessionCount = stoppedSessionCount
    }
}

struct E2ELabWorkspaceFileFixture {
    let hostMount: String
    let filePath: String
    let filename: String
}

struct E2ELabGitWorktreeFixture {
    let hostMount: String
    let worktreePath: String
    let branchName: String
}

/// What the shared E2E server holds beyond its baseline: every session, and every workspace but
/// the anchor `e2e-workspace`.
///
/// All cases share one server for the run. A session or workspace an earlier case left behind
/// (including one that died mid-way) stays in every later case's lists and pushes the rows it
/// seeds below the fold, so `E2ETestCase.setUpWithError` resets the server to the baseline
/// before it seeds anything.
struct E2ELabSurplus {
    /// Each session's id and its workspace; a control session has none.
    var sessions: [(id: String, workspaceId: String?)] = []
    var workspaceIds: [String] = []
    /// Rows an earlier reset could not delete, and orphans (a session whose workspace is gone).
    /// They stay out of `sessions` and `workspaceIds`, so the run goes on.
    var undeletable: [String] = []

    var isEmpty: Bool { sessions.isEmpty && workspaceIds.isEmpty }
}

/// The model every model-backed case runs on, from `E2ETestCase.e2eLaneModel()`.
struct E2ELaneModel {
    /// `<provider>/<model>`, as the catalog and the picker rows name it.
    let id: String
    /// The catalog's display name, which the picker row shows.
    let name: String
    /// Thinking levels top to bottom, as the picker lists them: strongest first. A model
    /// that advertises none gets every level, as in the app.
    let thinkingMenu: [String]

    init(id: String, name: String, advertisedThinking: [String]?) {
        self.id = id
        self.name = name
        let all = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
        let advertised = Set(advertisedThinking ?? [])
        thinkingMenu = all.filter { advertised.isEmpty || advertised.contains($0) }.reversed()
    }

    /// Finds the model in the picker's search: the picker matches ids, and the id is stable
    /// where display names get revised.
    var searchText: String {
        String(id.split(separator: "/", maxSplits: 1).last ?? Substring(id))
    }

    /// The strongest thinking level the model offers.
    var strongestThinking: String {
        thinkingMenu.first ?? "off"
    }
}

enum E2ELabBaseline {
    /// Ids of rows the reset failed to delete or found orphaned, for the rest of the run.
    nonisolated(unsafe) static var undeletable: Set<String> = []
    /// The server answered a harness-only route, so wiping it is the E2E server's own baseline.
    nonisolated(unsafe) static var harnessVerified = false
}

extension E2ETestCase {
    /// What the server holds beyond the baseline. The anchor is the first workspace named
    /// `e2e-workspace`; it must exist, since the launch opens it by name.
    func e2eLabSurplus() throws -> E2ELabSurplus {
        try verifyE2EHarnessServer()
        let workspaces = try XCTUnwrap(
            try e2eLabAPIJSON(method: "GET", path: "/workspaces")["workspaces"] as? [[String: Any]],
            "Workspaces response missing workspaces"
        )
        guard let anchor = workspaces.first(where: { $0["name"] as? String == "e2e-workspace" }),
              let anchorId = anchor["id"] as? String
        else {
            throw E2ELabAPIError.missingAnchorWorkspace
        }
        var surplus = E2ELabSurplus()
        let skip = E2ELabBaseline.undeletable
        surplus.workspaceIds = workspaces.compactMap { $0["id"] as? String }.filter { $0 != anchorId }
        let sessions = try XCTUnwrap(
            try e2eLabAPIJSON(method: "GET", path: "/sessions")["sessions"] as? [[String: Any]],
            "Sessions response missing sessions"
        )
        surplus.sessions = sessions.compactMap { session in
            (session["id"] as? String).map { ($0, session["workspaceId"] as? String) }
        }
        surplus.undeletable = surplus.workspaceIds.filter(skip.contains) + surplus.sessions.map(\.id).filter(skip.contains)
        surplus.workspaceIds.removeAll(where: skip.contains)
        surplus.sessions.removeAll { skip.contains($0.id) }
        return surplus
    }

    /// Wiping a server is only the baseline of the E2E server, which alone answers `/e2e/ui/...`
    /// (the routes exist only with `OPPI_E2E_UI_HARNESS=1`). Anything else must not be wiped.
    private func verifyE2EHarnessServer() throws {
        guard !E2ELabBaseline.harnessVerified else { return }
        do {
            _ = try e2eLabAPIJSON(method: "GET", path: "/e2e/ui/sessions/baseline-check/subscribers")
        } catch {
            throw E2ELabAPIError.notHarnessServer("\(error)")
        }
        E2ELabBaseline.harnessVerified = true
    }

    /// Deletes the surplus: sessions first (the workspace delete route removes only the
    /// workspace file), then the workspaces. Every delete is tried. A 404 is a row that is
    /// already gone. A session whose workspace is gone is an orphan no route can delete; the
    /// session lists cover only existing workspaces, so it cannot hide a row of any case, and it
    /// is remembered and skipped (the `E2E-RESET` line names it), not failed. Any other failure is
    /// collected, remembered so later resets skip the row, and thrown once at the end, so the case
    /// that hit it fails and the cases after it still run.
    func removeE2ELabSurplus(_ surplus: E2ELabSurplus) throws {
        var failures: [(id: String, reason: String)] = []
        var orphans: [String] = []
        for session in surplus.sessions {
            // A workspace-less session has no delete route: an orphan, as one whose workspace is gone.
            guard let workspaceId = session.workspaceId else {
                E2ELabBaseline.undeletable.insert(session.id)
                orphans.append(session.id)
                continue
            }
            let path = "/workspaces/\(workspaceId)/sessions/\(session.id)"
            do {
                _ = try e2eLabAPIJSON(method: "DELETE", path: path)
            } catch E2ELabAPIError.httpStatus(404, let body) where !body.contains("Workspace not found") {
                continue
            } catch E2ELabAPIError.httpStatus(404, _) {
                E2ELabBaseline.undeletable.insert(session.id)
                orphans.append(session.id)
            } catch {
                failures.append((session.id, "\(error)"))
            }
        }
        for id in surplus.workspaceIds {
            do {
                _ = try e2eLabAPIJSON(method: "DELETE", path: "/workspaces/\(id)")
            } catch E2ELabAPIError.httpStatus(404, _) {
                continue
            } catch {
                failures.append((id, "\(error)"))
            }
        }
        if !orphans.isEmpty {
            print("E2E-RESET orphaned sessions (workspace gone, no route deletes them), skipped from now on: \(orphans.joined(separator: ", "))")
        }
        guard failures.isEmpty else {
            E2ELabBaseline.undeletable.formUnion(failures.map(\.id))
            throw E2ELabAPIError.baselineResetFailed(failures.map { "\($0.id): \($0.reason)" })
        }
    }

    /// Waits for `element` and asserts it appeared. On a miss it attaches the app's element tree and a
    /// screenshot, so a failure under load can be told apart from a missing control after the fact.
    func assertExists(
        _ element: XCUIElement,
        within timeout: TimeInterval,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let found = element.waitForExistence(timeout: timeout)
        if !found {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "app-hierarchy-at-failure"
            tree.lifetime = .keepAlways
            add(tree)
            let screenshot = XCTAttachment(uprightScreenshot: app.screenshot())
            screenshot.name = "screen-at-failure"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        XCTAssertTrue(found, message, file: file, line: line)
    }

    /// Seeds a set of real server workspaces and optional active/stopped sessions.
    func seedLabWorkspaces(_ fixtures: [E2ELabWorkspaceFixture]) throws {
        for fixture in fixtures {
            let workspaceId = try createLabWorkspace(named: fixture.name)
            try createLabSessions(count: fixture.activeSessionCount, workspaceId: workspaceId, stopAfterCreate: false)
            try createLabSessions(count: fixture.stoppedSessionCount, workspaceId: workspaceId, stopAfterCreate: true)
        }
    }

    /// Returns the E2E workspace id for the named workspace created by the harness.
    func e2eWorkspaceId(named name: String = "e2e-workspace") throws -> String {
        let response = try e2eLabAPIJSON(method: "GET", path: "/workspaces")
        let workspaces = try XCTUnwrap(response["workspaces"] as? [[String: Any]], "Workspaces response missing workspaces")
        let workspace = try XCTUnwrap(
            workspaces.first { $0["name"] as? String == name },
            "Workspace \(name) not found"
        )
        return try XCTUnwrap(workspace["id"] as? String, "Workspace \(name) missing id")
    }

    /// The run's model lane as the E2E server's catalog lists it. Fails on the faux lane,
    /// which has none.
    nonisolated func e2eLaneModel() throws -> E2ELaneModel {
        let ref = try XCTUnwrap(
            E2ELabServerContext.laneModel,
            "No model lane: run e2e.sh without --faux-model"
        )
        let models = try XCTUnwrap(
            e2eLabAPIJSON(method: "GET", path: "/models")["models"] as? [[String: Any]],
            "Models response missing models"
        )
        let entry = try XCTUnwrap(
            models.first { $0["id"] as? String == ref },
            "The isolated E2E server does not list the lane model \(ref)"
        )
        return E2ELaneModel(
            id: ref,
            name: try XCTUnwrap(entry["name"] as? String, "Lane model \(ref) has no name"),
            advertisedThinking: entry["thinkingLevels"] as? [String]
        )
    }

    /// Returns a session snapshot from the E2E server.
    nonisolated func e2eSession(sessionId: String) throws -> [String: Any] {
        let response = try e2eLabAPIJSON(method: "GET", path: "/sessions/\(sessionId)")
        return try XCTUnwrap(response["session"] as? [String: Any], "Session response missing session")
    }

    /// Creates a local Pi JSONL session fixture in the E2E server's isolated Pi sessions root.
    func createLocalPiSessionFixture(
        directoryName: String,
        cwd: String,
        name: String,
        firstMessage: String,
        userEntryId: String? = nil
    ) throws -> (path: String, piSessionId: String) {
        var body: [String: Any] = [
            "directoryName": directoryName,
            "cwd": cwd,
            "name": name,
            "firstMessage": firstMessage,
        ]
        if let userEntryId {
            body["userEntryId"] = userEntryId
        }
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/local-pi-session",
            body: body
        )
        return (
            path: try XCTUnwrap(response["path"] as? String, "Local Pi fixture response missing path"),
            piSessionId: try XCTUnwrap(response["piSessionId"] as? String, "Local Pi fixture response missing piSessionId")
        )
    }

    /// Creates a file fixture on the E2E server and returns a host mount path
    /// that can be attached to a workspace.
    /// `sizeBytes` pads the decoded bytes with zeros to that size, for a file
    /// larger than a request body should carry.
    func createLabWorkspaceFileFixture(
        directoryName: String,
        filename: String,
        base64: String,
        sizeBytes: Int? = nil
    ) throws -> E2ELabWorkspaceFileFixture {
        var body: [String: Any] = [
            "directoryName": directoryName,
            "filename": filename,
            "base64": base64,
        ]
        if let sizeBytes { body["sizeBytes"] = sizeBytes }
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/workspace-file",
            body: body
        )
        return E2ELabWorkspaceFileFixture(
            hostMount: try XCTUnwrap(response["hostMount"] as? String, "Fixture response missing hostMount"),
            filePath: try XCTUnwrap(response["filePath"] as? String, "Fixture response missing filePath"),
            filename: try XCTUnwrap(response["filename"] as? String, "Fixture response missing filename")
        )
    }

    /// Creates a git repository fixture with a real linked worktree on the E2E server.
    /// `withChanges` gives the worktree two commits and uncommitted edits.
    func createLabGitWorktreeFixture(
        directoryName: String,
        branchName: String,
        withChanges: Bool = false
    ) throws -> E2ELabGitWorktreeFixture {
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/git-worktree",
            body: [
                "directoryName": directoryName,
                "branchName": branchName,
                "withChanges": withChanges,
            ]
        )
        return E2ELabGitWorktreeFixture(
            hostMount: try XCTUnwrap(response["hostMount"] as? String, "Fixture response missing hostMount"),
            worktreePath: try XCTUnwrap(response["worktreePath"] as? String, "Fixture response missing worktreePath"),
            branchName: try XCTUnwrap(response["branchName"] as? String, "Fixture response missing branchName")
        )
    }

    /// Creates a workspace through the paired E2E server API.
    @discardableResult
    func createLabWorkspace(
        named name: String,
        hostMount: String? = nil
    ) throws -> String {
        var body: [String: Any] = [
            "name": name,
        ]
        if let hostMount {
            body["hostMount"] = hostMount
        }

        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/workspaces",
            body: body
        )
        let workspace = try XCTUnwrap(response["workspace"] as? [String: Any], "Workspace create response missing workspace")
        return try XCTUnwrap(workspace["id"] as? String, "Workspace create response missing id")
    }

    /// Creates sessions in a workspace, optionally stopping them immediately.
    @discardableResult
    func createLabSessions(count: Int, workspaceId: String, stopAfterCreate: Bool) throws -> [String] {
        guard count > 0 else { return [] }

        var sessionIds: [String] = []
        for index in 0..<count {
            var body: [String: Any] = ["name": "Screenshot Lab Session \(index + 1)"]
            if E2ELabServerContext.durableSessions {
                body["engine"] = "durable"
            }
            let response = try e2eLabAPIJSON(
                method: "POST",
                path: "/workspaces/\(workspaceId)/sessions",
                body: body
            )
            let session = try XCTUnwrap(response["session"] as? [String: Any], "Session create response missing session")
            let sessionId = try XCTUnwrap(session["id"] as? String, "Session create response missing id")
            sessionIds.append(sessionId)

            if stopAfterCreate {
                _ = try e2eLabAPIJSON(
                    method: "POST",
                    path: "/workspaces/\(workspaceId)/sessions/\(sessionId)/stop",
                    body: [:]
                )
            }
        }
        return sessionIds
    }

    /// Creates stopped session metadata without starting agent runtimes.
    ///
    /// Dense list/navigation tests use this E2E-only route to reproduce high-volume
    /// history with deterministic calendar-day placement.
    @discardableResult
    func createStoppedSessionFixtures(
        count: Int,
        workspaceId: String,
        lastActivity: Date,
        namePrefix: String
    ) throws -> [String] {
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/stopped-sessions",
            body: [
                "workspaceId": workspaceId,
                "count": count,
                "lastActivityMs": Int(lastActivity.timeIntervalSince1970 * 1_000),
                "namePrefix": namePrefix,
            ]
        )
        return try XCTUnwrap(
            response["sessionIds"] as? [String],
            "Stopped-session fixture response missing sessionIds"
        )
    }

    /// The stored session whose messages contain `marker`, from the lab server's search:
    /// the fixture lanes' way to learn the id of the chat the app is showing, without
    /// reading the diagnostics overlay's focused-session value.
    func waitForSessionIdContaining(_ marker: String, timeout: TimeInterval = 20) throws -> String {
        let encoded = marker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? marker
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let response = try e2eLabAPIJSON(method: "GET", path: "/sessions/search?q=\(encoded)")
            if let results = response["results"] as? [[String: Any]],
               let sessionId = results.first?["sessionId"] as? String {
                return sessionId
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("No stored session contained \(marker) within \(Int(timeout))s")
        return "missing-session-for-\(marker)"
    }

    /// Sends a synthetic session message through the paired E2E UI harness.
    @discardableResult
    func sendE2EHarnessMessage(sessionId: String, _ message: [String: Any]) throws -> [String: Any] {
        try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/sessions/\(sessionId)/message",
            body: message
        )
    }

    func clearE2EHarnessResponses(sessionId: String) throws {
        _ = try e2eLabAPIJSON(
            method: "DELETE",
            path: "/e2e/ui/sessions/\(sessionId)/responses"
        )
    }

    func e2eHarnessResponses(sessionId: String) throws -> [[String: Any]] {
        let response = try e2eLabAPIJSON(
            method: "GET",
            path: "/e2e/ui/sessions/\(sessionId)/responses"
        )
        return response["responses"] as? [[String: Any]] ?? []
    }

    func waitForE2EHarnessResponse(
        sessionId: String,
        requestId: String,
        timeout: TimeInterval = 10
    ) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?

        while Date() < deadline {
            do {
                if let response = try e2eHarnessResponses(sessionId: sessionId)
                    .first(where: { $0["id"] as? String == requestId }) {
                    return response
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        if let lastError {
            throw lastError
        }
        XCTFail("No E2E harness response recorded for \(requestId)")
        return [:]
    }

    func settleE2EUIRequest(sessionId: String, requestId: String) throws {
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "extension_ui_settled",
            "id": requestId,
        ])
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    /// Closes the session's focused sockets on the server, as a dropped connection would.
    /// Returns how many it closed.
    @discardableResult
    func dropE2EHarnessSessionStreams(sessionId: String) throws -> Int {
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/sessions/\(sessionId)/disconnect"
        )
        return try XCTUnwrap(response["closed"] as? Int, "Disconnect response missing count")
    }

    func e2eHarnessSubscriberCount(sessionId: String) throws -> Int {
        let response = try e2eLabAPIJSON(
            method: "GET",
            path: "/e2e/ui/sessions/\(sessionId)/subscribers"
        )
        return try XCTUnwrap(response["subscriberCount"] as? Int, "Subscriber count response missing count")
    }

    func waitForE2EHarnessSubscriberCount(
        sessionId: String,
        _ expectedCount: Int,
        timeout: TimeInterval = 5
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var latest = -1
        while Date() < deadline {
            latest = try e2eHarnessSubscriberCount(sessionId: sessionId)
            if latest == expectedCount {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(latest, expectedCount, "Unexpected E2E subscriber count for \(sessionId)")
    }

    /// Calls the paired E2E server API using the harness token.
    nonisolated func e2eLabAPIJSON(method: String, path: String, body: [String: Any] = [:]) throws -> [String: Any] {
        let response = try e2eLabAPIData(method: method, path: path, body: body)
        guard (200..<300).contains(response.statusCode) else {
            throw E2ELabAPIError.httpStatus(response.statusCode, response.bodyText)
        }
        guard !response.body.isEmpty else { return [:] }

        let object = try JSONSerialization.jsonObject(with: response.body)
        return object as? [String: Any] ?? [:]
    }

    /// Calls the paired E2E server API for binary endpoints using the harness token.
    /// Pass `bearerToken` to call as another device instead of the harness lab device.
    nonisolated func e2eLabAPIBytes(
        method: String,
        path: String,
        body: [String: Any] = [:],
        bearerToken: String? = nil
    ) throws -> (statusCode: Int, body: Data) {
        let response = try e2eLabAPIData(method: method, path: path, body: body, bearerToken: bearerToken)
        return (response.statusCode, response.body)
    }

    /// A chat view's drawer above the composer: `composer` (`chat.input`) where it was before the
    /// drawer opened, at its height, inside the window, with `drawer` above it.
    func assertComposer(
        _ composer: XCUIElement, keepsItsPlace atRest: CGRect, under drawer: XCUIElement, _ when: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // Squeezed off the screen, it has no element at all.
        guard composer.exists else {
            return XCTFail("\(when), the composer is gone from the screen (it was at \(atRest))", file: file, line: line)
        }
        let frame = composer.frame
        XCTAssertEqual(frame.minY, atRest.minY, accuracy: 1, "\(when), the composer moved from \(atRest) to \(frame)", file: file, line: line)
        XCTAssertEqual(frame.height, atRest.height, accuracy: 1, "\(when), the composer changed height: \(frame)", file: file, line: line)
        XCTAssertLessThanOrEqual(
            frame.maxY, app.windows.firstMatch.frame.maxY, "\(when), the composer runs off the screen: \(frame)", file: file, line: line
        )
        XCTAssertLessThanOrEqual(drawer.frame.maxY, frame.minY + 1, "\(when), the drawer covers the composer", file: file, line: line)
    }

    /// The keyboard raised from `composer`: the composer rides on it, and `drawer` keeps to the room
    /// above the composer, under its `pill`, which stays clear of the bar. Saves `screenshot` with
    /// the keyboard up. A simulator with a hardware keyboard shows none, and checks nothing.
    func assertDrawerKeepsAboveTheRaisedComposer(
        _ composer: XCUIElement, drawer: XCUIElement, pill: XCUIElement, screenshot: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        focusChatInput()
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 5) else { return }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        try saveLabScreenshot(name: screenshot)
        XCTAssertLessThanOrEqual(composer.frame.maxY, keyboard.frame.minY + 1, "The keyboard covers the composer", file: file, line: line)
        XCTAssertLessThanOrEqual(drawer.frame.maxY, composer.frame.minY + 1, "The drawer covers the composer", file: file, line: line)
        XCTAssertTrue(pill.isHittable, "The strip went under the bar: pill \(pill.frame), drawer \(drawer.frame)", file: file, line: line)
    }

    /// Saves a full-device screenshot to `/tmp/oppi-screenshots` and attaches it
    /// to the XCTest result bundle.
    @discardableResult
    func saveLabScreenshot(name: String) throws -> URL {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent("\(name).png")
        try screenshot.uprightPNG.write(to: outputURL, options: .atomic)
        return outputURL
    }

    nonisolated private func e2eLabAPIData(
        method: String,
        path: String,
        body: [String: Any] = [:],
        bearerToken: String? = nil
    ) throws -> E2ELabHTTPResponse {
        var lastError: Error?
        for scheme in e2eLabSchemes() {
            do {
                return try e2eLabAPIData(method: method, path: path, body: body, bearerToken: bearerToken, scheme: scheme)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? E2ELabAPIError.missingHTTPResponse
    }

    nonisolated private func e2eLabAPIData(
        method: String,
        path: String,
        body: [String: Any],
        bearerToken: String?,
        scheme: String
    ) throws -> E2ELabHTTPResponse {
        let url = try e2eLabURL(path: path, scheme: scheme)
        let token = try bearerToken ?? e2eLabDeviceToken()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method != "GET" || !body.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = E2ELabHTTPResultBox()
        let session: URLSession
        if scheme == "https" {
            session = URLSession(configuration: .ephemeral, delegate: E2ELabHTTPSDelegate(), delegateQueue: nil)
        } else {
            session = .shared
        }
        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }

            if let error {
                resultBox.set(.failure(error))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                resultBox.set(.failure(E2ELabAPIError.missingHTTPResponse))
                return
            }

            resultBox.set(.success(E2ELabHTTPResponse(statusCode: httpResponse.statusCode, body: data ?? Data())))
        }.resume()

        guard semaphore.wait(timeout: .now() + 30) == .success else {
            if scheme == "https" { session.invalidateAndCancel() }
            throw E2ELabAPIError.timeout(path)
        }
        if scheme == "https" { session.finishTasksAndInvalidate() }
        return try XCTUnwrap(resultBox.result, "API request did not complete").get()
    }

    nonisolated private func e2eLabSchemes() -> [String] {
        if let baseURL = try? E2ELabServerContext.baseURL(),
           let scheme = baseURL.scheme?.lowercased() {
            return scheme == "https" ? ["https", "http"] : ["http", "https"]
        }
        let preferred = E2ELabServerContext.environmentValue(for: ["E2E_SCHEME", "SIMCTL_CHILD_E2E_SCHEME"])?
            .lowercased()
        if preferred == "http" { return ["http", "https"] }
        if preferred == "https" { return ["https", "http"] }
        return ["http", "https"]
    }

    nonisolated private func e2eLabURL(path: String, scheme: String) throws -> URL {
        let baseURL = try? E2ELabServerContext.baseURL()
        let port = baseURL?.port
            ?? Int(E2ELabServerContext.environmentValue(for: ["E2E_PORT", "SIMCTL_CHILD_E2E_PORT"]) ?? "17760")
            ?? 17760
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        var components = URLComponents()
        components.scheme = scheme
        components.host = "127.0.0.1"
        components.port = port
        if let queryStart = normalizedPath.firstIndex(of: "?") {
            components.path = String(normalizedPath[..<queryStart])
            components.percentEncodedQuery = String(normalizedPath[normalizedPath.index(after: queryStart)...])
        } else {
            components.path = normalizedPath
        }
        return try XCTUnwrap(components.url, "Invalid E2E URL for \(path)")
    }

    nonisolated private func e2eLabDeviceToken() throws -> String {
        if let token = E2ELabServerContext.runDirectoryFile("device-token.txt") {
            return token
        }
        let path = "/tmp/oppi-e2e-device-token.txt"
        if FileManager.default.fileExists(atPath: path) {
            let token = try String(contentsOfFile: path, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                return token
            }
        }

        if let token = E2ELabServerContext.environmentValue(for: [
            "OPPI_E2E_DEVICE_TOKEN",
            "SIMCTL_CHILD_OPPI_E2E_DEVICE_TOKEN",
        ]) {
            return token
        }

        throw E2ELabAPIError.missingDeviceToken
    }
}

enum E2ELabServerContext {
    static let inviteFilePath = "/tmp/oppi-e2e-invite.txt"

    static func baseURL() throws -> URL {
        try baseURL(inviteURLString: inviteURLString())
    }

    /// Harness file wins over process environment. The Xcode UI test runner does
    /// not reliably inherit the host `PI_E2E_INVITE_URL`, and a leftover runner
    /// value pins a previous self-signed leaf against the current server.
    static func resolveInviteURL(
        environment: [String: String],
        fileContents: String?
    ) -> (url: String, source: String)? {
        let trimmedFile = fileContents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedFile.isEmpty {
            return (trimmedFile, "file")
        }
        for key in ["PI_E2E_INVITE_URL", "SIMCTL_CHILD_PI_E2E_INVITE_URL"] {
            if let url = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !url.isEmpty {
                return (url, "env:\(key)")
            }
        }
        return nil
    }

    /// Per-run directory from `TEST_RUNNER_OPPI_E2E_RUN_DIR`. Concurrent E2E
    /// servers must not share `/tmp/oppi-e2e-invite.txt`.
    static func runDirectoryFile(_ name: String) -> String? {
        guard let directory = ProcessInfo.processInfo.environment["OPPI_E2E_RUN_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !directory.isEmpty else {
            return nil
        }
        let contents = try? String(contentsOfFile: "\(directory)/\(name)", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let contents, !contents.isEmpty else { return nil }
        return contents
    }

    /// Host folder of `e2e-workspace`, from `TEST_RUNNER_OPPI_E2E_WORKSPACE`:
    /// e2e.sh makes an empty one per run. Fixtures the server must read go here.
    static func workspaceDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["OPPI_E2E_WORKSPACE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            throw E2ELabAPIError.missingWorkspaceDirectory
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func readInviteURLWithSource() throws -> (url: String, source: String) {
        if let invite = runDirectoryFile("invite.txt") {
            return (invite, "run-dir")
        }
        let fileContents = try? String(contentsOfFile: inviteFilePath, encoding: .utf8)
        guard let resolved = resolveInviteURL(
            environment: ProcessInfo.processInfo.environment,
            fileContents: fileContents
        ) else {
            throw E2ELabAPIError.invalidInvite
        }
        return resolved
    }

    static func baseURL(inviteURLString: String) throws -> URL {
        let payload = try signedInvitePayload(inviteURLString)
        guard let scheme = payload["scheme"] as? String,
              let host = payload["host"] as? String,
              let port = payload["port"] as? Int else {
            throw E2ELabAPIError.invalidInvite
        }

        var baseComponents = URLComponents()
        baseComponents.scheme = scheme
        baseComponents.host = host
        baseComponents.port = port
        guard let baseURL = baseComponents.url else {
            throw E2ELabAPIError.invalidInvite
        }
        return baseURL
    }

    /// The server's identity key fingerprint, which the app keys per-server state by.
    static func serverFingerprint() throws -> String {
        guard let fingerprint = try signedInvitePayload(inviteURLString())["fingerprint"] as? String,
              !fingerprint.isEmpty else {
            throw E2ELabAPIError.invalidInvite
        }
        return fingerprint
    }

    private static func signedInvitePayload(_ inviteURLString: String) throws -> [String: Any] {
        guard let url = URL(string: inviteURLString),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let inviteValue = components.queryItems?.first(where: { $0.name == "invite" })?.value,
              let envelopeData = Data(e2eBase64URLEncoded: inviteValue),
              let envelope = try JSONSerialization.jsonObject(with: envelopeData) as? [String: Any],
              let signedPayloadValue = envelope["signedPayload"] as? String,
              let payloadData = Data(e2eBase64URLEncoded: signedPayloadValue),
              let payload = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw E2ELabAPIError.invalidInvite
        }
        return payload
    }

    /// `e2e.sh --durable` (`TEST_RUNNER_OPPI_E2E_SESSION_ENGINE=durable`): sessions this
    /// harness creates ask for the durable engine. Otherwise they stay classic.
    static var durableSessions: Bool {
        environmentValue(for: ["OPPI_E2E_SESSION_ENGINE"]) == "durable"
    }

    /// `e2e.sh`'s model lane (`TEST_RUNNER_OPPI_E2E_MODEL`): the `<provider>/<model>`
    /// server/e2e/model-lane.ts resolved from `E2E_MODEL`. Nil on the faux lane.
    static var laneModel: String? {
        environmentValue(for: ["OPPI_E2E_MODEL"])
    }

    /// `e2e.sh --no-provider`: the server starts with no model provider signed in, as a new
    /// install does, until a test saves a key for the faux provider.
    static var noProvider: Bool {
        environmentValue(for: ["OPPI_E2E_FAUX_PROVIDER"]) == "needs-key"
    }

    static func environmentValue(for keys: [String]) -> String? {
        for key in keys {
            if let value = ProcessInfo.processInfo.environment[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func inviteURLString() throws -> String {
        try readInviteURLWithSource().url
    }
}

/// The second server of a two-server journey. `server/scripts/e2e-two-server.ts` owns that server and
/// writes one fixture file per run, named in `TEST_RUNNER_OPPI_TWO_SERVER_FIXTURE`, so concurrent runs
/// never share state. Run these suites through that script (or the batch gate), not plain `e2e.sh`.
struct TwoServerFixture {
    struct Unavailable: Error, CustomStringConvertible {
        let description: String
    }

    private let inviteURL: URL
    /// POST here to stop the second server; the reply comes after it exited.
    let stopURL: URL
    /// POST here with `?seconds=N` to hold the second server asleep: connections
    /// reach it, and nothing answers until it wakes N seconds later.
    private let sleepURL: URL?
    /// The second server's own API and the token its bootstrap device was
    /// issued, for a session only that server has.
    private let api: (baseURL: URL, token: String)?

    static func load() throws -> TwoServerFixture {
        guard let path = E2ELabServerContext.environmentValue(for: ["OPPI_TWO_SERVER_FIXTURE"]) else {
            throw Unavailable(description: "OPPI_TWO_SERVER_FIXTURE is not set: run through server/scripts/e2e-two-server.ts")
        }
        guard let data = FileManager.default.contents(atPath: path),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let invite = fields["inviteURL"].flatMap(URL.init(string:)),
              let stop = fields["stopURL"].flatMap(URL.init(string:)) else {
            throw Unavailable(description: "Two-server fixture \(path) is missing or malformed")
        }
        let api = fields["baseURL"].flatMap(URL.init(string:))
            .flatMap { url in fields["token"].map { (baseURL: url, token: $0) } }
        let sleep = fields["sleepURL"].flatMap(URL.init(string:))
        return Self(inviteURL: invite, stopURL: stop, sleepURL: sleep, api: api)
    }

    /// A session on the second server's one workspace, made over its own API:
    /// the app lists it once that server's list is on screen, as any session.
    func createSession(named name: String) async throws -> String {
        guard let api else {
            throw Unavailable(description: "the fixture names no second-server API")
        }
        let workspaces = try Self.request(api, method: "GET", path: "/workspaces")
        guard let list = workspaces["workspaces"] as? [[String: Any]],
              let workspaceId = list.first?["id"] as? String else {
            throw Unavailable(description: "the second server listed no workspace")
        }
        let created = try Self.request(
            api, method: "POST", path: "/workspaces/\(workspaceId)/sessions", body: ["name": name]
        )
        guard let session = created["session"] as? [String: Any], let id = session["id"] as? String else {
            throw Unavailable(description: "the second server did not answer with the session it made")
        }
        return id
    }

    /// One call on the second server, which serves a self-signed certificate of
    /// its own and asks for the token it was paired with.
    nonisolated private static func request(
        _ api: (baseURL: URL, token: String),
        method: String,
        path: String,
        body: [String: Any] = [:]
    ) throws -> [String: Any] {
        guard let url = URL(string: path, relativeTo: api.baseURL) else {
            throw Unavailable(description: "\(api.baseURL) does not take \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        if !body.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = E2ELabHTTPResultBox()
        let session = URLSession(configuration: .ephemeral, delegate: E2ELabHTTPSDelegate(), delegateQueue: nil)
        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                resultBox.set(.failure(error))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                resultBox.set(.failure(Unavailable(description: "no HTTP response from \(path)")))
                return
            }
            resultBox.set(.success(E2ELabHTTPResponse(statusCode: httpResponse.statusCode, body: data ?? Data())))
        }.resume()
        guard semaphore.wait(timeout: .now() + 60) == .success else {
            session.invalidateAndCancel()
            throw Unavailable(description: "\(method) \(path) timed out")
        }
        session.finishTasksAndInvalidate()
        let answer = try XCTUnwrap(resultBox.result, "\(method) \(path) did not complete").get()
        guard (200..<300).contains(answer.statusCode),
              let object = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any] else {
            throw Unavailable(description: "\(method) \(path) answered \(answer.statusCode): \(answer.bodyText.prefix(200))")
        }
        return object
    }

    /// The first server's invite, which `e2e.sh` wrote for this run, after checking it is this run's:
    /// an invite file from another run would pair the app with someone else's server.
    static func firstServerLaunchInvite() throws -> String {
        let invite = try E2ELabServerContext.readInviteURLWithSource().url
        let port = try E2ELabServerContext.baseURL(inviteURLString: invite).port
        guard let expected = E2ELabServerContext.environmentValue(for: ["E2E_PORT"]).flatMap(Int.init), port == expected else {
            throw Unavailable(description: "UI runner received a stale first-server invite file")
        }
        return invite
    }

    /// A fresh invite for the second server, minted now. One minted when the harness started would
    /// expire during a long build-slot wait, and each invite pairs one device only.
    func mintInvite() async throws -> URL {
        var request = URLRequest(url: inviteURL)
        request.httpMethod = "POST"
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              let invite = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Unavailable(description: "The harness did not mint a second-server invite")
        }
        return invite
    }

    /// Holds the second server asleep for `seconds`; the reply comes at once.
    func holdSecondServerAsleep(seconds: Int) async throws {
        guard let sleepURL, var components = URLComponents(url: sleepURL, resolvingAgainstBaseURL: false) else {
            throw Unavailable(description: "the fixture names no sleep control")
        }
        components.queryItems = [URLQueryItem(name: "seconds", value: String(seconds))]
        guard let url = components.url else { throw Unavailable(description: "bad sleep control URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Unavailable(description: "The harness did not hold the second server asleep")
        }
    }

    func stopSecondServer() async throws {
        var request = URLRequest(url: stopURL)
        request.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Unavailable(description: "The harness did not make the paired second server unreachable")
        }
    }
}

final class E2EInviteURLResolutionTests: XCTestCase {
    func testHarnessFileWinsOverStaleProcessEnvironment() {
        let resolved = E2ELabServerContext.resolveInviteURL(
            environment: [
                "PI_E2E_INVITE_URL": "oppi://connect?v=3&invite=stale-runner",
                "SIMCTL_CHILD_PI_E2E_INVITE_URL": "oppi://connect?v=3&invite=stale-simctl",
            ],
            fileContents: "oppi://connect?v=3&invite=fresh-harness"
        )
        XCTAssertEqual(resolved?.source, "file")
        XCTAssertEqual(resolved?.url, "oppi://connect?v=3&invite=fresh-harness")
    }

    func testFallsBackToProcessEnvironmentWhenHarnessFileMissing() {
        let resolved = E2ELabServerContext.resolveInviteURL(
            environment: ["PI_E2E_INVITE_URL": "oppi://connect?v=3&invite=env-only"],
            fileContents: "  "
        )
        XCTAssertEqual(resolved?.source, "env:PI_E2E_INVITE_URL")
        XCTAssertEqual(resolved?.url, "oppi://connect?v=3&invite=env-only")
    }
}

private final class E2ELabHTTPSDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

private struct E2ELabHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data

    var bodyText: String {
        String(data: body, encoding: .utf8) ?? ""
    }
}

private final class E2ELabHTTPResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedResult: Result<E2ELabHTTPResponse, Error>?

    var result: Result<E2ELabHTTPResponse, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return storedResult
    }

    func set(_ result: Result<E2ELabHTTPResponse, Error>) {
        lock.lock()
        defer { lock.unlock() }
        storedResult = result
    }
}

private enum E2ELabAPIError: Error, CustomStringConvertible {
    case invalidInvite
    case missingDeviceToken
    case missingWorkspaceDirectory
    case missingHTTPResponse
    case httpStatus(Int, String)
    case timeout(String)
    case missingAnchorWorkspace
    case notHarnessServer(String)
    case baselineResetFailed([String])

    var description: String {
        switch self {
        case .invalidInvite:
            return "E2E invite URL did not contain a valid signed payload"
        case .missingDeviceToken:
            return "E2E device token file is empty"
        case .missingWorkspaceDirectory:
            return "OPPI_E2E_WORKSPACE is not set; run the suite through clients/apple/scripts/e2e.sh"
        case .missingHTTPResponse:
            return "Missing HTTP response"
        case .httpStatus(let status, let body):
            return "HTTP \(status): \(body)"
        case .timeout(let path):
            return "Timed out waiting for \(path)"
        case .missingAnchorWorkspace:
            return "The E2E server has no workspace named e2e-workspace to keep as the baseline"
        case .notHarnessServer(let reason):
            return "The server does not answer the E2E harness routes, so it is not wiped to a baseline: \(reason)"
        case .baselineResetFailed(let failures):
            return "The baseline reset could not delete \(failures.count) row(s); later cases skip them:\n"
                + failures.joined(separator: "\n")
        }
    }
}

private extension Data {
    init?(e2eBase64URLEncoded value: String) {
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.count % 4) % 4
        if padding > 0 {
            base64.append(String(repeating: "=", count: padding))
        }
        self.init(base64Encoded: base64)
    }
}
