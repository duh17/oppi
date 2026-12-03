import Foundation
import Synchronization
import Testing
@testable import Oppi

/// Replies and events a Rex 0.1.0-preview.25 server sent at API revision 24,
/// recorded and sanitized in `Fixtures/rex-api-24.json` (`dev/rex.md` says how
/// to record them again for a newer Rex).
private struct RexRecording {
    let responses: [String: Any]
    let events: [String: Any]

    init() throws {
        let data = try Data(contentsOf: TestFixtures.url("rex-api-24.json"))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        responses = try #require(root["responses"] as? [String: Any])
        events = try #require(root["events"] as? [String: Any])
    }

    func response(_ name: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: try #require(responses[name], "no \(name) reply recorded"))
    }

    func event(_ name: String) throws -> RexEvent? {
        RexEvent(frame: try #require(events[name] as? [String: Any], "no \(name) event recorded"))
    }

    func frame(_ name: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: try #require(events[name])), as: UTF8.self)
    }
}

@Suite("Rex API revision 24")
struct RexAPIRevisionTests {
    /// A session with one window of one pane, and two terminals detached from
    /// every window (`rex block detach`, `session.new_block`): the strip shows
    /// the window's pane, then the detached ones as a group of their own, which
    /// has no minimap. A block of another creator (a `rex cp` file block) and a
    /// placement newer than this build follow Rex's rules: the first is no
    /// pane, the second counts as detached.
    @Test func detachedTerminalsJoinTheStripAfterTheWindows() throws {
        let recording = try RexRecording()
        struct Attached: Decodable { let view: RexView }
        let view = try JSONDecoder().decode(Attached.self, from: recording.response("session.attach")).view
        let listed = try JSONDecoder().decode(RexBlockList.self, from: recording.response("session.list_blocks"))
        let blocks = try #require(listed.blocks)
        let placed = blocks.filter { $0.placement == "placed" }.compactMap(\.blockID)
        let detached = listed.detachedTerminals.compactMap(\.blockID)
        #expect(placed.count == 1 && detached.count == 2, "the recording's session: one placed pane, two detached")

        let extra = try JSONDecoder().decode(RexBlockList.self, from: Data(#"""
        {"blocks":[{"block_id":"block:f","label":"fs","creator_name":"com.superlogical.fs","placement":"detached"},
                   {"block_id":"block:g","label":"later","creator_name":"com.superlogical.terminal","placement":"parked"}]}
        """#.utf8))
        let layout = RexSessionLayout(view: view, detached: listed.detachedTerminals + extra.detachedTerminals)
        #expect(layout.panes.map(\.blockID) == placed + detached + ["block:g"])
        #expect(layout.panes.dropFirst().allSatisfy { $0.windowID == RexBlockList.detachedID && $0.windowName == "Detached" })
        #expect(layout.isDetached(detached[0]) && !layout.isDetached(placed[0]))
        #expect(layout.lastPlaced == placed[0], "a new pane beside a detached one goes beside the last placed pane")
        #expect(layout.minimap(around: detached[0]).isEmpty)

        // A block a view lists is placed, whatever a list read a moment apart said.
        let raced = RexSessionLayout(view: view, detached: [.init(blockID: placed[0], label: "shell", creatorName: RexEvent.terminalCreator, placement: "detached")])
        #expect(raced.panes.map(\.blockID) == placed)
    }

    /// `process` names what runs in front of the pane's shell. On macOS Rex's
    /// terminal program is `login`, which runs the shell: an idle shell's
    /// foreground is that shell, under `login`, and names nothing. The
    /// `process_changed` event, which leaves `child` out, reads the same way.
    @Test func theForegroundProgramIsNilForAnIdleLoginShellAndNamedOtherwise() throws {
        let recording = try RexRecording()
        func program(_ name: String) throws -> String? {
            try JSONDecoder().decode(RexPaneProcess.self, from: recording.response(name)).foregroundProgram()
        }
        #expect(try program("com.superlogical.terminal.process idle") == nil)
        #expect(try program("com.superlogical.terminal.process running") == "sleep")

        guard case .process(_, _, let running)? = try recording.event("process_changed running"),
              case .process(_, _, let idle)? = try recording.event("process_changed idle") else {
            Issue.record("process_changed did not parse")
            return
        }
        #expect(running == RexPaneForeground(command: "sleep", harness: nil, cwd: "/Users/alex/work/app"))
        #expect(idle == RexPaneForeground(command: nil, harness: nil, cwd: "/Users/alex/work/app"))
        // At its start a terminal's foreground is its own program, with no ancestors.
        let starting = RexEvent(frame: try #require(JSONSerialization.jsonObject(with: Data(
            #"{"type":"event","seq":1,"payload":{"type":"session_event","payload":{"session_id":"s","event":{"type":"block_event","payload":{"block_id":"b","creator_name":"com.superlogical.terminal","name":"process_changed","payload":{"generation":2,"foreground":{"pid":7,"user_id":0,"name":"login"}}}}}}}"#.utf8
        )) as? [String: Any]))
        #expect(starting == .process(session: "s", block: "b", RexPaneForeground()))
    }

    /// Program status as revision 24 sends it: the method's records, and the
    /// change and removal events, with the record's id at the top.
    @Test func programStatusRepliesAndEventsDecode() throws {
        let recording = try RexRecording()
        struct Status: Decodable { let records: [SSHTerminalPaneRecord] }
        let records = try JSONDecoder().decode(Status.self, from: recording.response("com.superlogical.terminal.program_status")).records
        #expect(records.map(\.state) == [.working] && records.first?.app == "probe" && records.first?.updatedAt != nil)
        guard case .status(_, _, let record)? = try recording.event("program_status_changed") else {
            Issue.record("program_status_changed did not parse")
            return
        }
        #expect(record.id.isEmpty && record.state == .working)
        guard case .statusRemoved(_, _, let ids)? = try recording.event("program_status_removed") else {
            Issue.record("program_status_removed did not parse")
            return
        }
        #expect(ids == [""])
    }

    /// An event too large to send arrives as `event_dropped`: the session it
    /// was about is read again, and with no session, the whole server.
    @Test func aDroppedEventNamesWhatToReadAgain() throws {
        let recording = try RexRecording()
        #expect(try recording.event("event_dropped") == .dropped(session: "session:01a1dd86-d847-7937-a561-52e623b1b15b"))
        let serverWide = RexEvent(frame: try #require(JSONSerialization.jsonObject(with: Data(
            #"{"type":"event","seq":3,"payload":{"type":"event_dropped","payload":{"event_type":"client_changed","size":2000000}}}"#.utf8
        )) as? [String: Any]))
        #expect(serverWide == .dropped(session: nil))

        var mirror = RexMirror()
        mirror.reset(listed: [("s", "work")])
        mirror.beginView("s")
        mirror.apply(view: try JSONDecoder().decode(RexView.self, from: Data(#"{"revision":3,"session_id":"s","windows":[]}"#.utf8)), to: "s")
        #expect(!mirror.needsView("s"))
        mirror.apply(.dropped(session: "s"))
        #expect(mirror.needsView("s"), "the session is read again")
    }

    /// The overview lists a session's terminals, detached ones last, and leaves
    /// out a block of another creator, which has no screen to open. A pane's
    /// program follows `process_changed`; a read that answers after the event
    /// does not undo it.
    @Test func theOverviewListsDetachedTerminalsAndFollowsTheForegroundProgram() throws {
        var mirror = RexMirror()
        mirror.reset(listed: [("s", "work")])
        mirror.beginView("s")
        let view = #"{"revision":3,"session_id":"s","windows":[{"window_id":"w","layers":[{"kind":"tiled","blocks":[{"block_id":"a","creator_name":"com.superlogical.terminal"},{"block_id":"tour","creator_name":"com.superlogical.onboarding"}]}]}]}"#
        let detached = [RexBlockList.Block(blockID: "d", label: "logs", creatorName: RexEvent.terminalCreator, placement: "detached")]
        mirror.apply(view: try JSONDecoder().decode(RexView.self, from: Data(view.utf8)), detached: detached, to: "s")
        #expect(mirror.blocksNeedingDetails("s") == ["a", "d"], "the walkthrough has no terminal calls")
        mirror.beginDetails("s", blocks: ["a", "d"])
        mirror.apply(.process(session: "s", block: "d", RexPaneForeground(command: "tail")))
        mirror.apply(details: RexBlockDetails(foreground: RexPaneForeground()), block: "d", in: "s")
        mirror.apply(details: RexBlockDetails(foreground: RexPaneForeground(command: "vim")), block: "a", in: "s")

        let session = try #require(mirror.snapshot().sessions.first)
        #expect(session.windows.map { $0.panes.map(\.blockID) } == [["a"]])
        #expect(session.detached.map(\.blockID) == ["d"])
        #expect(session.listedWindows.map(\.windowID) == ["w", RexBlockList.detachedID])
        #expect(session.allPanes.map(\.command) == ["vim", "tail"], "the event is newer than the read")
        #expect(session.openingPane?.blockID == "a")

        // A view read without a block list (Rex did not answer) keeps the detached panes.
        mirror.apply(view: try JSONDecoder().decode(RexView.self, from: Data(view.replacingOccurrences(of: ":3", with: ":4").utf8)), to: "s")
        #expect(mirror.snapshot().sessions.first?.detached.map(\.blockID) == ["d"])
        mirror.apply(.blockClosed(session: "s", block: "d"))
        #expect(mirror.snapshot().sessions.first?.detached.isEmpty == true)
    }

    /// Which Rex a terminal talks to, as its error copy names it: the version
    /// `server.version` reports and the revision the welcome chose, with the
    /// server's newest when it is newer.
    @Test func theRexIdentityNamesVersionAndRevision() throws {
        let recording = try RexRecording()
        struct Version: Decodable { let rex_version: String; let api_revision: Int }
        let version = try JSONDecoder().decode(Version.self, from: recording.response("server.version"))
        let identity = RexServerIdentity(version: version.rex_version, revision: version.api_revision, serverRevision: version.api_revision)
        let label = try #require(identity.label)
        #expect(label.contains(version.rex_version) && label.contains("\(version.api_revision)"))
        #expect(!label.contains(" of "), "a server no newer than the connection adds no newest revision")
        #expect(RexServerIdentity(revision: 24, serverRevision: 20).label?.contains(" of ") == false)

        let annotated = RexServerIdentity(version: "0.2.0", revision: 24, serverRevision: 27).annotate("Rex refused.")
        let which = annotated.hasPrefix("Rex refused.") ? String(annotated.dropFirst("Rex refused.".count)) : ""
        #expect(which.contains("0.2.0") && which.contains("24") && which.contains(" of 27"), "the reason, then which Rex: \(annotated)")
        #expect(RexServerIdentity(revision: 24).label?.contains("24") == true, "a revision without a version still names the Rex")
        #expect(RexServerIdentity().annotate("Lost.") == "Lost.", "an unknown Rex leaves the reason as it is")
    }
}

/// A message-level socket that records what `RexControl` sends.
private final class SentMessages: RexSocket {
    private let sent = Mutex<[String]>([])
    var texts: [String] { sent.withLock { $0 } }
    func send(_ message: RexSocketMessage) async throws {
        if case .text(let text) = message { sent.withLock { $0.append(text) } }
    }
    func close() {}
}

@Suite("Rex control connection at revision 24")
struct RexControlRevisionTests {
    private func welcomed(_ welcome: String) async throws -> (RexControl, SentMessages) {
        let socket = SentMessages()
        let control = RexControl()
        control.attach(socket)
        let opening = Task { try await control.open() }
        for _ in 0..<200 where socket.texts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        control.receive(.message(.text(welcome)))
        try await opening.value
        return (control, socket)
    }

    /// Rex asks every app at revision 17 or later to show a script's question.
    /// Oppi shows none, and says so at once with `client.reply`, so the asker
    /// is not left waiting; the request never reaches the event handler.
    @Test func aPromptRexAsksForIsDeclinedAtOnce() async throws {
        let (control, socket) = try await welcomed(#"{"type":"welcome","protocol":"rex.control.v1","api_revision":24,"api_server_revision":24}"#)
        #expect(control.negotiatedRevision == 24 && control.serverRevision == 24)
        let heard = Mutex(0)
        control.onEvent { _ in heard.withLock { $0 += 1 } }
        control.receive(.message(.text(try RexRecording().frame("client_prompt_requested"))))
        for _ in 0..<200 where socket.texts.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let last = try #require(socket.texts.last)
        let reply = try #require(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        let payload = try #require(reply["payload"] as? [String: Any])
        #expect(reply["method"] as? String == "client.reply" && payload["call_id"] as? String == "7")
        #expect((payload["error"] as? [String: Any])?["code"] as? String == "not_supported")
        #expect(heard.withLock { $0 } == 0)
    }

    /// A Rex that shares no revision with this build closes the hello with
    /// 1008; its reason reaches the person with the revisions Oppi works with.
    @Test func noCommonRevisionSaysWhichRevisionsOppiWorksWith() async throws {
        let socket = SentMessages()
        let control = RexControl()
        control.attach(socket)
        let opening = Task { try await control.open() }
        for _ in 0..<200 where socket.texts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let reason = "no common API revision: server speaks 30 to 40, client speaks 7 to 24; update the client"
        control.receive(.message(.close(code: 1008, reason: reason)))
        await #expect(throws: RexClientError.incompatible(reason)) { try await opening.value }
        let copy = RexClientError.incompatible(reason).errorDescription ?? ""
        #expect(copy.contains(reason))
        let ours = copy.replacingOccurrences(of: reason, with: "")
        #expect(ours.contains("\(RexControl.minimumRevision)") && ours.contains("\(RexControl.apiRevision)"), "Oppi's own revisions: \(copy)")
    }
}
