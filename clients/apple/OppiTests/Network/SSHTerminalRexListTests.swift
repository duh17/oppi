import Foundation
import LocalAuthentication
import Synchronization
import Testing
import UIKit
@testable import Oppi

/// Saved hosts and passwords for a test: its own defaults suite and an
/// in-memory keychain, so nothing reaches the app's real store.
private struct IsolatedHosts {
    private let suite = "SSHTerminalRexListTests.\(UUID().uuidString)"
    private let keychain = MemoryKeychain()

    /// The same defaults, for the device settings the page reads (its mode).
    var defaults: UserDefaults { testDefaults(suite: suite) }

    var store: @Sendable () -> SSHTerminalProfileStore {
        { [suite, keychain] in SSHTerminalProfileStore(defaults: testDefaults(suite: suite), keychain: keychain) }
    }

    func save(_ profiles: [SSHTerminalProfile]) throws {
        for profile in profiles { try store().save(profile) }
    }
}

private final class QuietConnection: SSHTerminalConnection {
    func close() {}
    func send(_ bytes: Data) async throws {}
    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {}
    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream { throw SSHConnectionError.notConnected }
    func run(_ command: String, input: Data) async throws -> SSHExecResult { throw SSHConnectionError.commandRequestRejected }
    func checkAlive() async throws {}
    func cancel() async {}
}

/// The rule every Rex session list shares: what an unnamed session is called,
/// and which pane a tap on a session opens.
@Suite("Rex session row rule")
struct RexSessionRowRuleTests {
    private func session(
        label: String? = nil, active: String?, focused: [String?], panes: [[String]]
    ) -> RexSnapshot.Session {
        RexSnapshot.Session(
            sessionID: "s", label: label, activeWindowID: active,
            windows: panes.enumerated().map { index, blocks in
                RexSnapshot.Window(
                    windowID: "w\(index)", label: nil, focusedBlockID: focused[index],
                    panes: blocks.map { RexSnapshot.Pane(blockID: $0, label: nil, title: nil, pwd: nil, records: []) }
                )
            }
        )
    }

    @Test func anUnnamedOrBlankSessionIsCalledSession() {
        #expect(session(label: nil, active: nil, focused: [], panes: []).displayName == "Session")
        #expect(session(label: "", active: nil, focused: [], panes: []).displayName == "Session")
        #expect(session(label: " \t\n", active: nil, focused: [], panes: []).displayName == "Session")
        #expect(session(label: " oppi ", active: nil, focused: [], panes: []).displayName == " oppi ", "a name is shown as Rex keeps it")
    }

    @Test func aTapOpensTheActiveWindowsFocusedPane() {
        let s = session(active: "w1", focused: ["a", "d"], panes: [["a", "b"], ["c", "d"]])
        #expect(s.openingPane?.blockID == "d")
    }

    @Test func withoutAnActiveWindowATapOpensTheFirstWindowsFocusedPane() {
        let none = session(active: nil, focused: ["b", "d"], panes: [["a", "b"], ["c", "d"]])
        #expect(none.openingPane?.blockID == "b")
        // An active window Rex no longer lists counts as none.
        let gone = session(active: "w9", focused: ["b", "d"], panes: [["a", "b"], ["c", "d"]])
        #expect(gone.openingPane?.blockID == "b")
        // An active window with no focused pane falls through to the first window's.
        let unfocused = session(active: "w1", focused: ["b", nil], panes: [["a", "b"], ["c", "d"]])
        #expect(unfocused.openingPane?.blockID == "b")
    }

    @Test func withNoFocusedPaneATapOpensTheFirstPane() {
        let s = session(active: "w1", focused: [nil, nil], panes: [["a", "b"], ["c"]])
        #expect(s.openingPane?.blockID == "a")
        // A focus naming a pane that is gone is no focus.
        let stale = session(active: "w0", focused: ["x"], panes: [["a", "b"]])
        #expect(stale.openingPane?.blockID == "a")
    }

    @Test func aSessionWithNoPanesOpensNothing() {
        #expect(session(active: "w0", focused: [nil], panes: [[]]).openingPane == nil)
        #expect(session(active: nil, focused: [], panes: []).openingPane == nil)
    }
}

/// What the Terminal tab's Rex section draws for a host, from the rows a
/// host's state produces.
@Suite("Terminal tab Rex rows")
struct SSHTerminalRexListRowTests {
    private func pane(_ block: String, _ records: [SSHTerminalPaneRecord] = []) -> RexSnapshot.Pane {
        RexSnapshot.Pane(blockID: block, label: "shell", title: nil, pwd: nil, records: records)
    }

    private let working = SSHTerminalPaneRecord(id: "", state: .working, app: "pi")
    private let blocked = SSHTerminalPaneRecord(id: "bash", state: .blocked, kind: .permission, message: "Run it?")

    private func session(_ id: String, _ label: String?, _ windows: [[RexSnapshot.Pane]], focused: String? = nil) -> RexSnapshot.Session {
        RexSnapshot.Session(
            sessionID: id, label: label, activeWindowID: "w0",
            windows: windows.enumerated().map { index, panes in
                RexSnapshot.Window(windowID: "w\(index)", label: nil, focusedBlockID: index == 0 ? focused : nil, panes: panes)
            }
        )
    }

    private func rows(_ state: SSHTerminalRexListState) -> [SSHTerminalRexListRow] {
        SSHTerminalRexListRow.rows(hostName: "alex@studio", state: state)
    }

    @Test func aSessionShowsItsNamePaneCountAndWhoWaitsOnYou() throws {
        let snapshot = RexSnapshot(sessions: [
            session("s:oppi", "oppi", [[pane("a", [working]), pane("b", [blocked])], [pane("c")]]),
            session("s:dots", nil, [[pane("d", [SSHTerminalPaneRecord(id: "", state: .idle, app: "codex")])]]),
            session("s:plain", "plain", [[pane("e")]]),
        ])
        let listed = rows(.init(snapshot: snapshot, needsYou: snapshot.needsAttention, collapsed: ["s:oppi", "s:dots", "s:plain"]))

        #expect(listed.first?.kind == .header(name: "alex@studio", needsYou: 1))
        let sessions: [SSHTerminalRexListSession] = listed.compactMap {
            if case .session(let session) = $0.kind { session } else { nil }
        }
        #expect(sessions.map(\.title) == ["oppi", "Session", "plain"])
        #expect(sessions.map(\.paneCount) == [3, 1, 1])
        #expect(sessions.map(\.needsYou) == [1, 0, 0])
        // A blocked pane leads a working one; a pane that never reported has no status.
        #expect(sessions.map(\.status) == [.known(.needsApproval), .known(.idle), .none])
        #expect(sessions[0].summary == "2 windows \u{00B7} 3 panes \u{00B7} 1 needs you")
        #expect(sessions[1].summary == "1 pane")
        #expect(sessions[0].accessibilityLabel == "oppi, 2 windows \u{00B7} 3 panes \u{00B7} 1 needs you")
        #expect(listed.map(\.id) == ["header", "session|s:oppi", "session|s:dots", "session|s:plain"])
    }

    // MARK: Panes under a session

    private func expandedRows(_ sessions: [RexSnapshot.Session], expanding ids: Set<String>) -> [SSHTerminalRexListRow] {
        let all = Set(sessions.map(\.sessionID))
        return rows(.init(snapshot: RexSnapshot(sessions: sessions), collapsed: all.subtracting(ids)))
    }

    /// A pane whose harness is known leads with its mark and drops the
    /// program's own mark from its title; any other pane's icon is the bar's
    /// pane switcher's, by its one rule: a monogram of the title's first
    /// character while the pane's program reports status, else of the app its
    /// status names, else of Rex's label; the terminal glyph for a shell that
    /// never reported.
    @Test func expandedPanesDrawTheBarsIconsAndNameTheirFolder() throws {
        let agents = [
            RexSnapshot.Pane(blockID: "pi", label: "shell", title: "\u{03C0} - oppi", pwd: "file://studio/Users/alex/workspace/oppi", records: [working]),
            RexSnapshot.Pane(blockID: "claude", label: "shell", title: "\u{2733} Fixing", pwd: "/Users/alex/server/", records: [blocked]),
            RexSnapshot.Pane(blockID: "bare", label: "shell", title: nil, pwd: nil, records: [working]),
            RexSnapshot.Pane(blockID: "sh", label: "shell", title: "zsh", pwd: "file://studio/", records: []),
        ]
        let listed = expandedRows([session("s", "s", [agents], focused: "claude")], expanding: ["s"])
        let panes: [SSHTerminalRexListPane] = listed.compactMap { if case .pane(let pane) = $0.kind { pane } else { nil } }
        #expect(listed.map(\.id) == ["header", "session|s", "pane|s|pi", "pane|s|claude", "pane|s|bare", "pane|s|sh"], "one window: no window rows")
        #expect(panes.map(\.icon) == [.monogram("\u{03C0}"), .monogram("\u{2733}"), .monogram("P"), .terminal])
        // The same icon the bar draws for the same pane.
        for (pane, source) in zip(panes, agents) {
            #expect(pane.icon == SSHTerminalPaneIcon(program: RexSessionState.program(title: source.title, records: source.records, label: source.label)))
        }
        // The record's app names pi; the blocked record names no app.
        #expect(panes.map(\.harness) == [.pi, nil, .pi, nil])
        // The title, without the mark the tile draws; else the harness; the folder whole, home as `~`.
        #expect(panes.map(\.headline) == ["oppi", "\u{2733} Fixing", "pi", "zsh"])
        #expect(panes.map(\.folder) == ["~/workspace/oppi", "~/server", nil, "/"])
        #expect(panes.map(\.isFocused) == [false, true, false, false])
        #expect(panes.map(\.needsYou) == [false, true, false, false])
        #expect(panes[1].accessibilityLabel == "\u{2733} Fixing, ~/server, needs you")
    }

    @Test func aSessionWithSeveralWindowsGroupsItsPanesUnderEachWindow() {
        let two = RexSnapshot.Session(
            sessionID: "s", label: "s", activeWindowID: "w0",
            windows: [
                RexSnapshot.Window(windowID: "w0", label: "agents", focusedBlockID: "a", panes: [pane("a"), pane("b")]),
                RexSnapshot.Window(windowID: "w1", label: nil, focusedBlockID: nil, panes: [pane("c")]),
            ]
        )
        let listed = expandedRows([two], expanding: ["s"])
        #expect(listed.map(\.id) == ["header", "session|s", "window|s|w0", "pane|s|a", "pane|s|b", "window|s|w1", "pane|s|c"])
        #expect(listed.filter { if case .window = $0.kind { true } else { false } }.map(\.kind) == [.window(id: "w0", name: "agents"), .window(id: "w1", name: "Window 2")])
        let named: [String?] = listed.compactMap { if case .pane(let pane) = $0.kind { pane.windowName } else { nil } }
        #expect(named == ["agents", "agents", "Window 2"])
    }

    /// Every session shows its panes until it is folded; a folded one is its
    /// heading alone, and an empty one says it has no panes.
    @Test func aFoldedSessionListsNoPanesAndTheOthersDo() {
        let sessions = [session("a", "a", [[pane("a1")]]), session("b", "b", [[pane("b1")]])]
        #expect(rows(.init(snapshot: RexSnapshot(sessions: sessions))).map(\.id) == ["header", "session|a", "pane|a|a1", "session|b", "pane|b|b1"])
        let listed = expandedRows(sessions, expanding: ["b"])
        #expect(listed.map(\.id) == ["header", "session|a", "session|b", "pane|b|b1"])
        let flags: [Bool] = listed.compactMap { if case .session(let session) = $0.kind { session.isExpanded } else { nil } }
        #expect(flags == [false, true])
        // An empty session is its heading alone, which says so.
        let empty = expandedRows([session("e", "e", [])], expanding: ["e"])
        #expect(empty.map(\.id) == ["header", "session|e"])
        let heading: SSHTerminalRexListSession? = empty.compactMap { if case .session(let session) = $0.kind { session } else { nil } }.first
        #expect(heading?.isEmpty == true && heading?.summary == "No panes")
        #expect(heading?.accessibilityLabel == "e, No panes")
    }

    /// The screen lays a Rex out as its heading, a card of what it says about its
    /// connection, and each session's heading over the card of its panes.
    @Test func aRexIsItsHeadingThenEachSessionsHeadingOverItsPanesCard() {
        // An empty session between two others is its heading alone, with no card.
        let sessions = [
            session("a", "a", [[pane("a1"), pane("a2")]]), session("e", "e", [[]]), session("b", "b", [[pane("b1")]]),
        ]
        let groups = SSHTerminalRexListRow.groups(
            hostName: "studio", state: .init(snapshot: RexSnapshot(sessions: sessions), collapsed: ["b"], manageFailure: "Could not rename.")
        )
        #expect(groups.map(\.id) == ["heading", "status", "session|a", "panes|a", "session|e", "session|b"])
        #expect(groups.map(\.style) == [.heading, .card, .heading, .card, .heading, .heading])
        #expect(groups[3].rows.map(\.id) == ["pane|a|a1", "pane|a|a2"])
    }

    /// A heading titles a host by its machine name, with the account under it;
    /// an address is a machine's whole name, never its first octet.
    @Test func aHeadingNamesTheMachineAndTheAccountApart() {
        let tailnet = SSHTerminalRexListHostName("alex@mac-studio.tail4f2c9a.ts.net")
        #expect(tailnet.machine == "mac-studio" && tailnet.account == "alex")
        #expect(SSHTerminalRexListHostName("dev@192.168.1.20").machine == "192.168.1.20")
        #expect(SSHTerminalRexListHostName("fd7a:115c:a1e0::1").machine == "fd7a:115c:a1e0::1")
        #expect(SSHTerminalRexListHostName("studio") == SSHTerminalRexListHostName("studio."))
        #expect(SSHTerminalRexListHostName("studio").account == nil)
    }

    @Test func aSessionNamesTheFolderItsFocusedPaneIsIn() {
        let snapshot = session("s", "s", [[
            RexSnapshot.Pane(blockID: "a", label: nil, title: nil, pwd: "file://studio/Users/alex/dotfiles", records: []),
            RexSnapshot.Pane(blockID: "b", label: nil, title: nil, pwd: "file://studio/Users/alex/oppi", records: []),
        ]], focused: "b")
        let row = SSHTerminalRexListSession(snapshot)
        #expect(row.folder == "oppi")
        #expect(row.accessibilityLabel == "s, in oppi, 2 panes")
    }

    @Test func aHostNotReadYetShowsLoadingAndAnEmptyRexSaysSo() {
        #expect(rows(.init()).map(\.kind) == [.header(name: "alex@studio", needsYou: 0), .placeholder("Loading\u{2026}")])
        let empty = rows(.init(snapshot: RexSnapshot(sessions: [])))
        #expect(empty.last?.kind == .placeholder("No Rex sessions."))
    }

    @Test func connectingAndOpeningReadAsWhatIsHappening() {
        #expect(rows(.init(connecting: true)).map(\.kind).last == .placeholder("Connecting\u{2026}"))
        #expect(rows(.init(connecting: true, opening: true)).map(\.kind).last == .placeholder("Opening\u{2026}"))
        // Opening a pane keeps the sessions on screen under it.
        let snapshot = RexSnapshot(sessions: [session("s", "s", [[pane("a")]])])
        let listed = rows(.init(connecting: true, opening: true, snapshot: snapshot, collapsed: ["s"]))
        #expect(listed.map(\.id) == ["header", "connecting", "session|s"])
    }

    @Test func aHostThatWouldAskShowsTapToConnectNotLoading() {
        let listed = rows(.init(needsTap: true))
        #expect(listed.map(\.kind) == [.header(name: "alex@studio", needsYou: 0), .tapToConnect])
        let failed = rows(.init(connectFailure: "Connection refused", needsTap: true))
        #expect(failed.map(\.kind) == [.header(name: "alex@studio", needsYou: 0), .failure("Connection refused"), .tapToConnect])
    }

    @Test func rexThatCannotBeReadShowsItsAdviceAndStopsThere() {
        let noNc = rows(.init(snapshot: RexSnapshot(sessions: [session("s", "s", [[pane("a")]])]), absence: .noNc))
        // A host that gave up lists nothing, says why, and offers to ask again.
        #expect(noNc.map(\.id) == ["header", "reason", "retry"])
        #expect(noNc[1].kind == .failure(RexAbsence.noNc.advice))
        #expect(noNc[2].kind == .retry("Retry"))
        // No Rex on the host is not a failure: the page lists every saved host, so it
        // keeps one muted line and nothing to open.
        let notInstalled = rows(.init(snapshot: RexSnapshot(sessions: [session("s", "s", [[pane("a")]])]), absence: .notInstalled))
        #expect(notInstalled.map(\.id) == ["header", "reason", "retry"])
        #expect(notInstalled[1].kind == .placeholder("No Rex on this host."))
        #expect(notInstalled[2].kind == .retry("Retry"), "the muted line comes with the way to ask again")
        // Not running may be started, but only by the person: the advice and Start Rex.
        let notRunning = rows(.init(absence: .notRunning))
        #expect(notRunning.map(\.id) == ["header", "reason", "start"])
        #expect(notRunning[1].kind == .failure(RexAbsence.notRunning.advice))
        #expect(notRunning[2].kind == .startRex)
    }

    @Test func aFailedStreamKeepsTheLastSessionsUnderTheReason() {
        let snapshot = RexSnapshot(sessions: [session("s", "s", [[pane("a")]])])
        let listed = rows(.init(snapshot: snapshot, failure: "The connection to Rex closed.", collapsed: ["s"]))
        #expect(listed.map(\.id) == ["header", "reason", "retry", "session|s"])
        #expect(listed[1].kind == .failure("The connection to Rex closed."))
        #expect(listed[2].kind == .retry("Retry"), "the reason comes with the way to ask again")
    }
}

/// A host whose Rex is stopped until a bridge that may start it runs: a read
/// that only asks exits 4, the starting bridge reaches the fake Rex.
@MainActor
private final class StoppedRexStreamHost: RexStreamHost {
    let world: RexFakeWorld
    private(set) var commands: [String] = []
    private var started = false
    var isConnected: Bool { true }

    init(world: RexFakeWorld) { self.world = world }

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        commands.append(command)
        if command == RexBridge.command { started = true }
        guard started else {
            let host = RexFakeHost { _ in .hold }
            let stream = host.open(sink: sink)
            host.end(status: 4)
            return stream
        }
        return world.host().open(sink: sink)
    }

    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        throw SSHConnectionError.commandRequestRejected
    }
}

/// A host whose Rex bridge command exits with `status` as soon as it opens: 4,
/// Rex is installed and not running; 5, not installed; 126, no usable `nc`.
@MainActor
private final class ExitingStreamHost: RexStreamHost {
    let status: Int
    private(set) var opened = 0
    /// The bridge command of each stream, in order.
    private(set) var commands: [String] = []
    var isConnected: Bool { true }

    init(status: Int) { self.status = status }

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        opened += 1
        commands.append(command)
        let host = RexFakeHost { _ in .hold }
        let stream = host.open(sink: sink)
        // A bridge with no Rex there exits without answering anything on the
        // stream (the shell never gets to `exec nc`): its status and close
        // reach the sink here, before the socket can write its upgrade, so
        // `RexPipeSocket.open` reports the absence. Ending it from a Task,
        // after the stream was returned, left that order to the scheduler: an
        // upgrade that answered first was then read as a stream that dropped,
        // which the monitor asks again over a second stream.
        host.end(status: status)
        return stream
    }

    /// No Rex CLI to ask either (`RexBridge.statusCommand`).
    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        throw SSHConnectionError.commandRequestRejected
    }
}

/// Which hosts Rex was seen on: what is remembered, for whom, and what a
/// monitor's findings change.
@Suite("Rex host memory", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SSHTerminalRexHostMemoryTests {
    private let hosts = IsolatedHosts()
    private let studio = SSHTerminalProfile(host: "mac-studio", port: 22, username: "alex", authentication: .deviceKey)

    /// A mark is for the account it was seen as: a host edited to another
    /// machine, port, or user is not one Rex was seen on, and deleting the host
    /// removes its mark.
    @Test func aMarkNamesTheAccountAndGoesWithTheHost() throws {
        try hosts.save([studio])
        let seen = hosts.store().rexHosts
        #expect(!seen.hasSeenRex(on: studio))
        seen.markSeen(studio)
        #expect(seen.hasSeenRex(on: studio))
        #expect(hosts.store().rexHosts.hasSeenRex(on: studio), "it is kept, not held in memory")

        var respelled = studio
        respelled.host = " Mac-Studio. "
        #expect(seen.hasSeenRex(on: respelled), "the same endpoint in another spelling")
        var moved = studio
        moved.host = "mac-mini"
        var otherPort = studio
        otherPort.port = 2222
        var otherUser = studio
        otherUser.username = "root"
        #expect([moved, otherPort, otherUser].allSatisfy { !seen.hasSeenRex(on: $0) })

        try hosts.store().delete(id: studio.id)
        #expect(!hosts.store().rexHosts.hasSeenRex(on: studio), "deleted with the host")
    }

    @Test func aFindingRemembersForgetsOrKeeps() {
        let seen = hosts.store().rexHosts
        seen.record(.reached, on: studio)
        #expect(seen.hasSeenRex(on: studio))
        seen.record(.absent(.notRunning), on: studio)
        seen.record(.absent(.noNc), on: studio)
        #expect(seen.hasSeenRex(on: studio), "not running, or no nc, says nothing about Rex being on the host")
        seen.record(.absent(.notInstalled), on: studio)
        #expect(!seen.hasSeenRex(on: studio), "no rex on the host: forgotten")
    }

    /// A terminal's monitor remembers what it finds on a saved host; a Rex
    /// reached over Tailscale alone is no saved host and leaves no mark.
    @Test func aTerminalsMonitorRemembersOnlyForASavedHost() {
        let seen = hosts.store().rexHosts
        RexMonitor.forTerminal(of: studio, hosts: seen).onFinding?(.reached)
        #expect(seen.hasSeenRex(on: studio))

        var tailnetOnly = SSHTerminalProfile(host: "rex-box", port: 22, username: "alex", authentication: .deviceKey)
        tailnetOnly.rexTailnet = URL(string: "https://rex-box.tail1234.ts.net")
        RexMonitor.forTerminal(of: tailnetOnly, hosts: seen).onFinding?(.reached)
        #expect(!seen.hasSeenRex(on: tailnetOnly))
    }

    /// What the monitor tells whoever remembers: Rex read once, or why it could not be.
    @Test func aMonitorReportsReachingRexAndWhyItCouldNot() async throws {
        let monitor = RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .seconds(30) })
        var found: [RexMonitor.Finding] = []
        monitor.onFinding = { found.append($0) }
        let task = Task { await monitor.run(over: RexPreviewStreamHost()) }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !found.isEmpty })
        task.cancel()
        await task.value
        #expect(found == [.reached])

        for (status, absence) in [(126, RexAbsence.noNc), (5, .notInstalled), (4, .notRunning)] {
            let monitor = RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .seconds(30) })
            var found: [RexMonitor.Finding] = []
            monitor.onFinding = { found.append($0) }
            let task = Task { await monitor.run(over: ExitingStreamHost(status: status)) }
            try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !found.isEmpty }, "exit \(status)")
            task.cancel()
            await task.value
            #expect(found == [.absent(absence)], "exit \(status) is \(absence)")
        }
    }
}

/// The Rex follower and the Terminal tab built on it.
@Suite("Terminal tab Rex section", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SSHTerminalRexSectionTests {
    private let hosts = IsolatedHosts()
    private let rexHost = SSHTerminalProfile(host: "mac-studio", username: "alex", authentication: .deviceKey, opensRexSessions: true)
    private let plainHost = SSHTerminalProfile(host: "devbox", username: "dev", startupCommand: "herdr")

    /// The session ids and blocks `RexFakeHost.preview()` serves.
    private let oppiSession = "session:01a18a26-6620-76be-b529-4d9ad2b36c63"
    private let claudeBlock = "block:01a18a26-6620-78ba-80d4-4e8caa018b37"

    private func makeFollower(
        _ profile: SSHTerminalProfile, stream: RexPreviewStreamHost = RexPreviewStreamHost(), registry: SSHTerminalRegistry = SSHTerminalRegistry()
    ) -> SSHTerminalRexFollower {
        SSHTerminalRexFollower(
            profile: profile, promptsAutomatically: false,
            session: SSHTerminalConnectSession(registry: registry, profileStore: hosts.store),
            monitor: RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .milliseconds(10) }),
            standIn: stream
        )
    }

    private func sessions(of follower: SSHTerminalRexFollower) -> [SSHTerminalRexListSession] {
        SSHTerminalRexListRow.rows(hostName: "h", state: follower.listState).compactMap {
            if case .session(let session) = $0.kind { session } else { nil }
        }
    }

    // MARK: The follower

    /// The monitor reads Rex only while the screen is active, one stream per
    /// host, and stops with it: nothing polls while the tab is covered, and a
    /// return reads Rex again over a new stream.
    @Test func theMonitorFollowsRexWhileActiveAndStopsWhenCovered() async throws {
        let stream = RexPreviewStreamHost()
        let follower = makeFollower(rexHost, stream: stream)
        defer { follower.close() }

        follower.sync(active: false)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) { stream.hosts.isEmpty }, "an inactive screen opens no stream")

        follower.sync(active: true)
        follower.sync(active: true)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.monitor.available })
        #expect(stream.hosts.count == 1, "one stream per host, however often the screen syncs")
        #expect(sessions(of: follower).map(\.title) == ["oppi", "dotfiles"])
        #expect(sessions(of: follower).map(\.paneCount) == [3, 1])
        #expect(sessions(of: follower).map(\.needsYou) == [1, 0])
        #expect(follower.monitor.needsAttention == 1)

        follower.stopReading()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.first?.isClosed == true }, "covering the tab closes the stream")

        follower.sync(active: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.count == 2 }, "coming back reads Rex over a new stream")
    }

    @Test func backgroundingStopsTheStreamAndTheScreenReadsAgainOnReturn() async throws {
        let stream = RexPreviewStreamHost()
        let follower = makeFollower(rexHost, stream: stream)
        defer { follower.close() }
        follower.sync(active: true)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.monitor.available })

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.first?.isClosed == true })

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(follower.needsListConnection, "it signs in again once the screen shows")
        follower.sync(active: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.count == 2 })
    }

    /// A tap opens the session on its focused pane, and a terminal the
    /// registry already holds for that session is shown instead of a second
    /// connection.
    @Test func aTappedSessionShowsTheTerminalAlreadyOpenForIt() async throws {
        let registry = SSHTerminalRegistry(backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        defer { registry.closeAll(reason: "done") }
        let follower = makeFollower(rexHost, registry: registry)
        defer { follower.close() }
        follower.session.connectedProfile = rexHost
        let open = try SSHTerminalChannel(answersTerminalQueries: false)
        open.opened(QuietConnection())
        let pane = RexPaneTarget(sessionID: oppiSession, blockID: "block:01a18a7e-911a-721b-a50b-14dfc0cc62ca", label: "pi")
        registry.adopt(open, profile: rexHost, rexPane: pane, queue: SSHTerminalEventQueue())

        #expect(!follower.open(session: oppiSession), "nothing is listed before Rex is read")
        follower.sync(active: true)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.monitor.available })

        var opened: [RexPaneTarget] = []
        let openPane = follower.monitor.openPane
        follower.monitor.openPane = { opened.append($0); openPane?($0) }
        #expect(follower.open(session: oppiSession))
        #expect(opened.map(\.blockID) == [claudeBlock], "on the session's focused pane")
        #expect(follower.session.channel === open && follower.session.showsTerminal, "the open terminal is shown")
        #expect(registry.openTerminals().count == 1 && !follower.session.connecting, "no second connection")
        #expect(!follower.open(session: "session:gone"), "a session Rex no longer lists does nothing")
    }

    // MARK: Never prompting on its own

    @Test func aHostThatWouldAskNeedsATapAndOneApprovedAndTrustedDoesNot() throws {
        let key = SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZbA0Hd5UkWHXHAQsrp7ZCdVjLOZsb9eJwvcdU6UT5q")
        let keychain = SSHKeychain(service: "SSHTerminalRexListTests.\(UUID().uuidString)")
        let known = SSHKnownHosts(keychain: keychain)
        let now = Mutex(0.0)
        let approvals = SSHApprovalCache(window: 300, now: { now.withLock { $0 } })
        func connects(_ profile: SSHTerminalProfile, locked: Bool = false) -> Bool {
            profile.connectsWithoutPrompt(approvals: approvals, knownHosts: known, store: hosts.store(), appLockRequiresUnlock: locked)
        }
        defer {
            approvals.invalidateAll()
            try? known.forget(host: rexHost.host, port: rexHost.port)
        }

        // An unknown host key asks for trust first, whatever the sign-in.
        #expect(!connects(rexHost))
        try known.trust(key, host: rexHost.host, port: rexHost.port)
        // A device key needs its approval (Face ID); within the reuse window it needs none.
        #expect(!connects(rexHost))
        approvals.store(LAContext(), for: .deviceKeySigning)
        #expect(connects(rexHost))
        #expect(!connects(rexHost, locked: true), "a lock that is due ends every approval, so the connect would ask")
        now.withLock { $0 = 301 }
        #expect(!connects(rexHost), "an approval older than the window is a prompt again")

        // A password that is not saved is typed: it needs the person.
        var password = SSHTerminalProfile(host: rexHost.host, username: "alex", opensRexSessions: true)
        #expect(!connects(password))
        password.savesPassword = true
        try hosts.store().save(password, password: "secret")
        #expect(!connects(password), "a saved password is behind Face ID until it is approved")
        approvals.store(LAContext(), for: .savedPassword(account: SSHTerminalProfileStore.passwordAccount(for: password.id)))
        #expect(connects(password))
    }

    @Test func aTabFollowerDoesNotSignInOnItsOwnAndSaysTapToConnect() {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let follower = SSHTerminalRexFollower(
            profile: host, promptsAutomatically: false,
            session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store),
            signsInSilently: { _ in false }
        )
        defer { follower.close() }
        #expect(follower.needsTap)
        follower.sync(active: true)
        #expect(!follower.session.connecting && !follower.session.passwordPrompt && follower.session.hostFailure == nil)
        #expect(follower.needsListConnection, "it waits for the tap")
        #expect(SSHTerminalRexListRow.rows(hostName: "h", state: follower.listState).map(\.kind).last == .tapToConnect)

        // The tap is the go-ahead: it signs in over the normal chrome.
        follower.connect()
        #expect(follower.session.connecting || follower.session.passwordPrompt)
        follower.session.cancel()
    }

    // MARK: The tab

    /// What the tab's follower factory made, by host.
    private final class Built {
        var followers: [UUID: SSHTerminalRexFollower] = [:]
        var streams: [UUID: RexPreviewStreamHost] = [:]
    }

    @MainActor private struct Rig {
        let list: RexListViewController
        let window: UIWindow
        let navigation: UINavigationController
        let built: Built
        /// The window's pane host, when the tab was mounted in the iPad's window.
        var panes: PaneHostController?
        var scenePanes: ScenePanes?
        var tailnetRex: RexTailnetSection?

        func tearDown() {
            built.followers.values.forEach { $0.close() }
            tailnetRex?.listedFollowers.forEach { $0.close() }
            tailnetRex?.stop()
            hideTestWindow(window)
            window.rootViewController = nil
        }
    }

    /// A tab whose hosts follow a fake Rex (`RexPreviewStreamHost`): nothing signs in.
    /// `standIn` makes a host's Rex when it is not the preview's.
    private func mountTab(
        _ profiles: [SSHTerminalProfile], registry: SSHTerminalRegistry = SSHTerminalRegistry(),
        standIn: (@MainActor (SSHTerminalProfile) -> any RexStreamHost)? = nil, inPanes: Bool = false
    ) throws -> Rig {
        let built = Built()
        let store = hosts.store
        return try mount(profiles, built: built, inPanes: inPanes) { profile in
            let stream = RexPreviewStreamHost()
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: registry, profileStore: store),
                monitor: RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .milliseconds(10) }),
                standIn: standIn?(profile) ?? stream
            )
            built.followers[profile.id] = follower
            built.streams[profile.id] = stream
            return follower
        }
    }

    /// Whether a sign-in would ask for nothing, for a tab whose followers sign
    /// in for real (to a loopback port nothing listens on).
    @MainActor private final class Silent {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    /// A tab whose hosts sign in on their own whenever `silent` says nothing would ask.
    private func mountDialingTab(_ profiles: [SSHTerminalProfile], silent: Silent) throws -> Rig {
        let built = Built()
        let store = hosts.store
        return try mount(profiles, built: built) { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: store),
                // One quiet sign-in per host: once a try has been made, nothing is quiet.
                signsInSilently: { _ in silent.value && (built.followers[profile.id]?.session.attemptedPort ?? 22) == 22 }
            )
            built.followers[profile.id] = follower
            return follower
        }
    }

    private func mount(
        _ profiles: [SSHTerminalProfile], built: Built,
        tailnetStore: RexDirectStore? = nil, tailnetRex customTailnet: RexTailnetSection? = nil,
        inPanes: Bool = false,
        makeFollower: @escaping @MainActor (SSHTerminalProfile) -> SSHTerminalRexFollower
    ) throws -> Rig {
        try hosts.save(profiles)
        // Off the tailnet whatever machine runs the test, with nothing saved:
        // these tests are about the saved hosts' Rex sections alone.
        let tailnetRex = try customTailnet ?? RexTailnetSection(
            // A suite of its own, never the app's: another test reads that.
            store: tailnetStore ?? RexDirectStore(
                defaults: #require(UserDefaults(suiteName: "rex-list-tests-tailnet-\(UUID().uuidString)"))
            ),
            discovery: RexTailnetDiscovery { _ in .unreachable },
            reach: { .none }
        )
        let list = RexListViewController(
            profileStore: hosts.store, makeFollower: makeFollower, tailnetRex: tailnetRex, startsTailnet: {}
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let navigation = RouterNavigationController(rootViewController: list)
        var panes: PaneHostController?
        var scenePanes: ScenePanes?
        if inPanes {
            // The iPad mini in landscape, where a pane sits beside the tab.
            window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
            window.traitOverrides.horizontalSizeClass = .regular
            window.traitOverrides.verticalSizeClass = .regular
            let state = ScenePanes()
            state.preferences = try #require(UserDefaults(suiteName: "SSHTerminalRexListTests-panes-\(UUID().uuidString)"))
            panes = PaneHostController(primary: navigation, panes: state)
            scenePanes = state
        } else {
            // Tall enough that every unfolded session's panes are on screen (a row off
            // screen is not dequeued).
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 2400)
        }
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = panes ?? navigation
        window.makeKeyAndVisible()
        list.view.layoutIfNeeded()
        window.layoutIfNeeded()
        return Rig(
            list: list, window: window, navigation: navigation, built: built,
            panes: panes, scenePanes: scenePanes, tailnetRex: tailnetRex
        )
    }

    private func actionCells(in rig: Rig) -> [SSHTerminalRexListActionCell] {
        rig.list.view.layoutIfNeeded()
        return collectionCells(rig.list).compactMap { $0 as? SSHTerminalRexListActionCell }
    }

    /// A session row is a container of two elements: the row, then its disclosure.
    private func sessionCells(in rig: Rig) -> [SSHTerminalRexListSessionCell] {
        rig.list.view.layoutIfNeeded()
        let cells = collectionCells(rig.list).compactMap { $0 as? SSHTerminalRexListSessionCell }
        return cells.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func rowElement(_ cell: SSHTerminalRexListSessionCell) -> UIView? { cell.rowElement }
    private func disclosure(_ cell: SSHTerminalRexListSessionCell) -> UIView? { cell.disclosureElement }

    private func collectionView(_ list: UIViewController) -> UICollectionView? {
        func find(_ view: UIView) -> UICollectionView? {
            if let collection = view as? UICollectionView { return collection }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(list.view)
    }

    private func collectionCells(_ list: UIViewController) -> [UICollectionViewCell] {
        collectionView(list)?.visibleCells ?? []
    }

    /// A touch on the row: the collection view selects it.
    private func tap(_ cell: UICollectionViewCell, in rig: Rig) throws {
        let collection = try #require(collectionView(rig.list))
        let indexPath = try #require(collection.indexPath(for: cell))
        rig.list.collectionView(collection, didSelectItemAt: indexPath)
    }

    /// The headings on screen, in the page's order: the rows top to bottom, which is
    /// the saved hosts' order (`profiles`), not an identifier sort.
    private func headers(in rig: Rig) -> [String] {
        collectionCells(rig.list)
            .sorted { $0.frame.minY < $1.frame.minY }
            .compactMap(\.accessibilityIdentifier)
            .filter { $0.hasSuffix(".header") }
    }

    // MARK: Hosts Rex was seen on

    private let seenHost = SSHTerminalProfile(host: "mac-studio", username: "alex", authentication: .deviceKey)

    /// A host saved with no Multiplexer that Oppi has seen Rex on leads with the
    /// section too; one it has never seen Rex on gets no follower, so nothing
    /// dials it from the tab.
    @Test func rexModeListsEverySavedHost() async throws {
        let seen = seenHost
        try hosts.save([seen, plainHost])
        hosts.store().rexHosts.markSeen(seen)

        let rig = try mountTab([seen, plainHost])
        defer { rig.tearDown() }
        // Rex mode is every saved host, not only the ones Rex was seen on: the page is
        // the panes, and a host with none says so in one muted line.
        #expect(Set(rig.built.followers.keys) == Set([seen.id, plainHost.id]))
        // The headings follow the saved order, as Shell mode's rows do.
        #expect(headers(in: rig) == [
            "sshTerminal.rexList.\(seen.id.uuidString).header",
            "sshTerminal.rexList.\(plainHost.id.uuidString).header",
        ])
        // Both hosts' sections, not just the first read to land: the page makes one
        // follower per host and they answer independently.
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { self.sessionCells(in: rig).count == 4 })
        #expect(sessionCells(in: rig).compactMap { self.rowElement($0)?.accessibilityLabel } == [
            "oppi, in oppi, 2 windows \u{00B7} 3 panes \u{00B7} 1 needs you", "dotfiles, in dotfiles, 1 pane",
            "oppi, in oppi, 2 windows \u{00B7} 3 panes \u{00B7} 1 needs you", "dotfiles, in dotfiles, 1 pane",
        ], "both hosts' sections are read, and each lists its own sessions")
    }

    private var connectingCount: (Rig) -> Int {
        { rig in rig.built.followers.values.filter { $0.session.connecting }.count }
    }

    /// The page signs in to every saved host, two at a time: a blackholed host stays
    /// `connecting`, and no settling pass starts a third.
    @Test func thePageDialsTwoHostsAtOnceAndNoMore() async throws {
        // A dial to a blackholed address never answers, so a started sign-in stays
        // `connecting` for the length of the test.
        let hosts = (0..<4).map {
            SSHTerminalProfile(host: "10.255.255.1", port: UInt16(22 + $0), username: "alex", authentication: .deviceKey)
        }
        let rig = try mountDialingTab(hosts, silent: Silent(true))
        defer { rig.tearDown() }
        // A running maximum over the whole window, not a sample at one moment: a page
        // that started four at once and settled at two would pass a single reading.
        var most = 0
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            most = max(most, connectingCount(rig))
            if most > SSHTerminalConnectBudget.inFlight { break }
            await Task.yield()
        }
        #expect(most > 0, "the page dials the hosts it lists")
        #expect(most == SSHTerminalConnectBudget.inFlight, "two start at once, and no pass grants more: \(most)")
    }

    /// A host that cannot sign in without a tap does not take a grant from one that can:
    /// two password hosts ahead of a key host, and the key host still signs in.
    @Test func aHostWaitingForATapDoesNotBlockAKeyHost() async throws {
        let passwords = (0..<2).map {
            SSHTerminalProfile(host: "10.255.255.2", port: UInt16(30 + $0), username: "alex", authentication: .password)
        }
        let key = SSHTerminalProfile(host: "10.255.255.3", port: 40, username: "alex", authentication: .deviceKey)
        let built = Built()
        let store = hosts.store
        let rig = try mount(passwords + [key], built: built) { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: store),
                // Only the key host would ask nothing; the password hosts wait for a tap.
                signsInSilently: { $0.authentication == .deviceKey }
            )
            built.followers[profile.id] = follower
            return follower
        }
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(10)) {
            built.followers[key.id]?.session.connecting == true
        })
        #expect(built.followers[passwords[0].id]?.session.connecting == false, "a password host waits for its tap")
        #expect(built.followers[passwords[1].id]?.session.connecting == false)
    }

    /// What a seen host does not get is a prompt: the tab dials it only when
    /// nothing would ask, and otherwise says Tap to connect.
    @Test func aHostRexWasSeenOnIsNeverSignedInWhenItWouldAsk() async throws {
        let seen = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey)
        try hosts.save([seen])
        hosts.store().rexHosts.markSeen(seen)
        let rig = try mountDialingTab([seen], silent: Silent(false))
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.actionCells(in: rig).isEmpty })
        #expect(actionCells(in: rig).first?.accessibilityIdentifier == "sshTerminal.rexList.\(seen.id.uuidString).connect")
        let session = try #require(rig.built.followers[seen.id]).session
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            !session.connecting && !session.passwordPrompt && session.hostFailure == nil
        })
    }

    /// A tab follower that reads Rex on a host saved with Multiplexer: Rex
    /// remembers it too, so the memory survives the form's choice changing.
    @Test func readingRexOnAHostRemembersIt() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[rexHost.id])
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.monitor.available })
        #expect(hosts.store().rexHosts.hasSeenRex(on: rexHost))
    }

    /// Rex reported not installed (exit 5) on a host: the memory of where Rex is is
    /// replaced by where it is not, and the host keeps its heading with one muted line,
    /// because the page lists every saved host. The host stays saved either way.
    @Test func rexNotInstalledOnASeenHostIsRememberedAndKeepsOneMutedLine() async throws {
        let seen = seenHost
        try hosts.save([seen])
        hosts.store().rexHosts.markSeen(seen)
        let exiting = ExitingStreamHost(status: 5)
        let rig = try mountTab([seen], standIn: { _ in exiting })
        defer { rig.tearDown() }

        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.hosts.store().rexHosts.hasSeenRex(on: seen) })
        #expect(self.hosts.store().rexHosts.hasNoRex(on: seen), "and the tab remembers there is none")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.list.view.layoutIfNeeded()
            return self.collectionCells(rig.list).contains {
                $0.accessibilityIdentifier == "sshTerminal.rexList.\(seen.id.uuidString).noRex"
            }
        }, "the heading says there is no Rex on it")
        #expect(headers(in: rig) == ["sshTerminal.rexList.\(seen.id.uuidString).header"], "the host keeps its heading")
        #expect(hosts.store().load().map(\.id) == [seen.id], "the host is still saved")
        #expect(exiting.opened == 1, "and asked once, not again")
    }

    /// The bar's ＋, which names the hosts it would start a session on.
    private func plusItem(_ rig: Rig) -> UIBarButtonItem? {
        rig.list.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "rex.newSession" }
    }

    /// ＋ offers a host menu the moment the hosts it can start a session on change, and a
    /// Rex added by its Tailscale name is one of them: that is found in the pass, after the
    /// page appeared, so the comparison has to run there too.
    @Test func plusOffersAHostMenuWhenATailnetRexIsAdded() async throws {
        let saved = SSHTerminalProfile(host: "mac-studio", username: "alex", authentication: .deviceKey)
        let tailnetStore = RexDirectStore(
            defaults: try #require(UserDefaults(suiteName: "rex-plus-tests-\(UUID().uuidString)"))
        )
        let rig = try mount([saved], built: Built(), tailnetStore: tailnetStore) { profile in
            SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store),
                standIn: RexPreviewStreamHost()
            )
        }
        defer { rig.tearDown() }
        // One saved host and no node: ＋ starts a session on it, with nothing to choose.
        #expect(plusItem(rig)?.menu == nil, "one host: a tap starts its session")

        // A Rex by its Tailscale name, added while the page is up.
        let node = try #require(RexTailnetHost(address: "rex.tail1234.ts.net", name: "studio"))
        tailnetStore.saveTailnetHost(node)
        rig.list.updateProperties()

        let menu = try #require(plusItem(rig)?.menu, "two hosts to choose from: ＋ asks which")
        #expect(menu.children.count == 2, "the saved host and the node")
        #expect(menu.children.map(\.title).contains(node.address), "the node is one of the choices")
    }

    /// A pull asks the hosts whose last read found no Rex, and it asks them the way any
    /// other pass does: two sign-ins at once, the rest as those answer.
    @Test func aPullAsksRememberedHostsTwoAtATime() async throws {
        let four = (0..<4).map {
            SSHTerminalProfile(host: "127.0.0.1", port: UInt16(1 + $0), username: "alex", authentication: .deviceKey)
        }
        // Remembered as having no Rex: the page makes no follower for any of them, so only
        // the pull can start one.
        let store = hosts.store()
        for profile in four { store.rexHosts.markNoRex(profile) }
        let rig = try mountDialingTab(four, silent: Silent(true))
        defer { rig.tearDown() }
        #expect(rig.built.followers.isEmpty, "a remembered host is not dialled by a visit")
        let control = try #require(collectionView(rig.list)?.refreshControl, "a page of remembered hosts still offers the pull")

        control.sendActions(for: .valueChanged)

        // A running maximum over the window: the pull remakes all four followers, and the
        // pass behind it must still start only two sign-ins at a time.
        var most = 0
        var asked: Set<UUID> = []
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let followers = rig.built.followers
            most = max(most, followers.values.filter { $0.session.connecting }.count)
            asked = Set(four.filter { profile in
                followers[profile.id]?.session.attemptedPort == profile.port
            }.map(\.id))
            if asked.count == four.count { break }
            await Task.yield()
        }
        #expect(!asked.isEmpty, "the pull asks the hosts it remembered")
        #expect(most <= SSHTerminalConnectBudget.inFlight, "two at once, not four: \(most)")
        #expect(asked.count == four.count, "and every one of them is asked: \(asked.count)")
    }

    /// A tab whose one host reads Rex through `outgoing`, which answers "no Rex here"
    /// and counts how many times it was asked, so a test can see a dial.
    private func mountNoRexTab(_ profiles: [SSHTerminalProfile], outgoing: ExitingStreamHost) throws -> Rig {
        let built = Built()
        let store = hosts.store
        return try mount(profiles, built: built) { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: store),
                monitor: RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .milliseconds(10) }),
                standIn: outgoing,
                // Nothing would ask: what the page decides to do with the host is the
                // subject, not the sign-in.
                signsInSilently: { _ in true }
            )
            built.followers[profile.id] = follower
            return follower
        }
    }

    private func showsNoRexLine(_ rig: Rig, _ id: UUID) -> Bool {
        rig.list.view.layoutIfNeeded()
        let cells = collectionCells(rig.list)
        return cells.contains { $0.accessibilityIdentifier == "sshTerminal.rexList.\(id.uuidString).noRex" || $0.accessibilityIdentifier == "sshTerminal.rexList.\(id.uuidString).retry" }
    }

    /// A host the page found no Rex on is remembered: its idle sign-in is dropped
    /// without owing another, the next page draws the muted line from the store and
    /// dials nobody, and only Retry (the same owner as a pull) asks once more.
    @Test func aHostWithNoRexIsNotDialledAgainUntilSomeoneAsks() async throws {
        let seen = seenHost
        let outgoing = ExitingStreamHost(status: 5)
        let rig = try mountNoRexTab([seen], outgoing: outgoing)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.hosts.store().rexHosts.hasNoRex(on: seen)
        })
        let follower = try #require(rig.built.followers[seen.id])
        #expect(outgoing.opened == 1, "the host was read once")
        #expect(follower.session.rexSessions == nil, "no Rex to read: the idle connection goes")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { !follower.needsListConnection },
                "and the page does not owe it another sign-in")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.showsNoRexLine(rig, seen.id) },
                "the section keeps the muted line and the way to ask again")
        rig.tearDown()

        // A new page reads the store: nothing dials, and there is no follower at all.
        let again = ExitingStreamHost(status: 5)
        let second = try mountNoRexTab([seen], outgoing: again)
        defer { second.tearDown() }
        #expect(second.built.followers[seen.id] == nil, "a remembered host has no follower")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.showsNoRexLine(second, seen.id) },
                "the muted line comes from the store, not from a read")
        #expect(collectionView(second.list)?.refreshControl != nil, "a page of remembered hosts still offers the pull")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { again.opened == 0 },
                "and nothing was read")

        // Retry: the memory is dropped, a follower is made again, and this host is asked
        // once — which is the whole observable of the drop, since the answer it gets is
        // the same "no Rex" and is remembered again straight away.
        let retry = try #require(collectionCells(second.list).first { $0.accessibilityIdentifier == "sshTerminal.rexList.\(seen.id.uuidString).retry" })
        try tap(retry, in: second)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { again.opened == 1 })
        #expect(second.built.followers[seen.id] != nil, "asking again gave the host a follower back")
        #expect(self.hosts.store().rexHosts.hasNoRex(on: seen), "the same answer is remembered again")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { again.opened == 1 },
                "one ask, not a burst")
    }

    /// Not installed on a host saved with Multiplexer: Rex keeps its section,
    /// with the advice, since the person chose Rex for it.
    @Test func rexNotInstalledOnAHostSavedWithRexKeepsItsSectionAndSaysSo() async throws {
        let rig = try mountTab([rexHost], standIn: { _ in ExitingStreamHost(status: 5) })
        defer { rig.tearDown() }
        let reason = "sshTerminal.rexList.\(rexHost.id.uuidString).noRex"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.list.view.layoutIfNeeded()
            return self.collectionCells(rig.list).contains { $0.accessibilityIdentifier == reason }
        })
        #expect(headers(in: rig) == ["sshTerminal.rexList.\(rexHost.id.uuidString).header"])
    }

    /// Rex installed and not running (exit 4): the host keeps its section and
    /// its memory, and the section says Rex is not running; it fills in when
    /// Rex starts.
    @Test func rexNotRunningOnASeenHostKeepsItAndShowsThatState() async throws {
        let seen = seenHost
        try hosts.save([seen])
        hosts.store().rexHosts.markSeen(seen)
        let stream = ExitingStreamHost(status: 4)
        let rig = try mountTab([seen], standIn: { _ in stream })
        defer { rig.tearDown() }
        let reason = "sshTerminal.rexList.\(seen.id.uuidString).reason"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.list.view.layoutIfNeeded()
            return self.collectionCells(rig.list).contains { $0.accessibilityIdentifier == reason }
        })
        #expect(rig.built.followers[seen.id]?.monitor.absence == .notRunning)
        #expect(hosts.store().rexHosts.hasSeenRex(on: seen))
        #expect(headers(in: rig) == ["sshTerminal.rexList.\(seen.id.uuidString).header"])
        // Opening the list, and every read after it, only asks: none may start Rex.
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { stream.commands.count >= 2 })
        #expect(stream.commands.allSatisfy { $0 == RexBridge.commandWithoutAutostart })

        // Start Rex is the person's ask on this host: one stream starts it, and the
        // reads after it go back to asking only.
        let start = "sshTerminal.rexList.\(seen.id.uuidString).startRex"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.actionCells(in: rig).contains { $0.accessibilityIdentifier == start }
        })
        let asked = stream.commands.count
        try tap(try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == start }), in: rig)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { stream.commands.count >= asked + 2 })
        #expect(stream.commands[asked] == RexBridge.command)
        #expect(stream.commands.dropFirst(asked + 1).allSatisfy { $0 == RexBridge.commandWithoutAutostart })
    }

    /// Every saved host has a section in Rex mode: the page is the panes, and a host
    /// with none is still a host someone saved.
    @Test func everySavedHostHasASectionInRexMode() async throws {
        let plainOnly = try mountTab([plainHost])
        defer { plainOnly.tearDown() }
        #expect(headers(in: plainOnly) == ["sshTerminal.rexList.\(plainHost.id.uuidString).header"])
        #expect(Array(plainOnly.built.followers.keys) == [plainHost.id], "every saved host is read")

        let two = try mountTab([plainHost, rexHost])
        defer { two.tearDown() }
        // The follower dictionary has no order; the headings below are the order that
        // shows.
        #expect(Set(two.built.followers.keys) == Set([plainHost.id, rexHost.id]))
        #expect(headers(in: two) == [
            "sshTerminal.rexList.\(plainHost.id.uuidString).header",
            "sshTerminal.rexList.\(rexHost.id.uuidString).header",
        ], "saved order, as Shell mode lists them")
    }

    /// The rows follow a fake Rex: an element per session carrying a stable
    /// identifier, a label with the session, its panes, and who waits, and the
    /// status as its value; Rex changing redraws them.
    @Test func theRowsFollowRexAndAreElementsWithStableIdentifiers() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.list.view.layoutIfNeeded()
            return !self.sessionCells(in: rig).isEmpty
        })
        // Nothing is read until the tab is on screen and active: a window shows it, so it is.
        let prefix = "sshTerminal.rexList.\(rexHost.id.uuidString)."
        let found = sessionCells(in: rig).compactMap { rowElement($0) }
        #expect(found.map(\.accessibilityIdentifier) == [prefix + oppiSession, prefix + "session:01a18a26-6620-76be-b529-4d9ad2b36c64"])
        #expect(found.map(\.accessibilityLabel) == [
            "oppi, in oppi, 2 windows \u{00B7} 3 panes \u{00B7} 1 needs you", "dotfiles, in dotfiles, 1 pane",
        ])
        #expect(found.map { $0.accessibilityValue } == ["Needs approval", "Idle"])
        #expect(found.allSatisfy { $0 is UIButton }, "real buttons: the UI test finds them as buttons")

    }

    /// A touch and VoiceOver's activation open the session the same way, on the
    /// tab's follower, so it shows the terminal already open for it.
    @Test func tappingASessionOpensItsTerminalAndActivationDoesTheSame() async throws {
        let registry = SSHTerminalRegistry(backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        defer { registry.closeAll(reason: "done") }
        let rig = try mountTab([rexHost], registry: registry)
        defer { rig.tearDown() }
        let open = try SSHTerminalChannel(answersTerminalQueries: false)
        open.opened(QuietConnection())
        registry.adopt(
            open, profile: rexHost,
            rexPane: RexPaneTarget(sessionID: oppiSession, blockID: "block:01a18a7e-911a-721b-a50b-14dfc0cc62ca", label: "pi"),
            queue: SSHTerminalEventQueue()
        )
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.sessionCells(in: rig).isEmpty })
        let follower = try #require(rig.built.followers[rexHost.id])
        follower.session.connectedProfile = rexHost

        var opened: [RexPaneTarget] = []
        let openPane = follower.monitor.openPane
        follower.monitor.openPane = { opened.append($0); openPane?($0) }
        let cell = try #require(sessionCells(in: rig).first { self.rowElement($0)?.accessibilityIdentifier?.hasSuffix(oppiSession) == true })
        // The row's button and a touch on the cell run the same owner action.
        try #require(rowElement(cell) as? UIButton).sendActions(for: .touchUpInside)
        try tap(cell, in: rig)
        #expect(opened.map(\.blockID) == [claudeBlock, claudeBlock], "activation and a touch run the same action")
        #expect(follower.session.channel === open && follower.session.showsTerminal)
        #expect(registry.openTerminals().count == 1, "no second connection")
        // The chrome pushes the terminal over the tab, which then stops reading.
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.navigation.viewControllers.count == 2 })
        rig.navigation.popViewController(animated: false)
        follower.session.showsTerminal = false
    }

    /// The cell's ids, in the order the collection shows them.
    private func rexIDs(in rig: Rig, prefix: String) -> [String] {
        rig.list.view.layoutIfNeeded()
        return collectionCells(rig.list)
            .sorted { $0.frame.minY < $1.frame.minY }
            .compactMap { cell -> String? in
                let id = (cell as? SSHTerminalRexListSessionCell).flatMap { self.rowElement($0)?.accessibilityIdentifier } ?? cell.accessibilityIdentifier
                guard let id, id.hasPrefix(prefix) else { return nil }
                return String(id.dropFirst(prefix.count))
            }
    }

    private func pass(_ rig: Rig) {
        rig.list.setNeedsUpdateProperties()
        rig.list.updatePropertiesIfNeeded()
        rig.list.view.layoutIfNeeded()
    }

    private let piBlock = "block:01a18a7e-911a-721b-a50b-14dfc0cc62ca"
    private let logsBlock = "block:01a18a7e-911a-721b-a50b-14dfc0cc62cb"
    private let codexBlock = "block:01a18a7e-911a-721b-a50b-14dfc0cc62cc"
    private let dotfilesSession = "session:01a18a26-6620-76be-b529-4d9ad2b36c64"

    /// Every session shows its panes, grouped by window when it has more than
    /// one, until its chevron folds them; only that session changes, and the
    /// choice outlasts a screen pushed over the screen.
    @Test func theDisclosureFoldsAndUnfoldsASessionsPanes() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        let prefix = "sshTerminal.rexList.\(rexHost.id.uuidString)."
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { self.sessionCells(in: rig).count == 2 })
        let dotfilesPanes = try #require(rig.built.followers[rexHost.id]?.monitor.snapshot?.sessions
            .first { $0.sessionID == self.dotfilesSession }?.windows.flatMap(\.panes).map(\.blockID))
        // Two windows: each is named over its panes. No New Session row beside
        // sessions: the heading's ⋯ and the page's ＋ make one.
        let unfolded = ["header", oppiSession, "window:01a18a26-6645-713c-97f1-2f1058c8c82f", claudeBlock, piBlock,
                        "window:01a18a26-6645-713c-97f1-2f1058c8c830", logsBlock, dotfilesSession] + dotfilesPanes
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.rexIDs(in: rig, prefix: prefix) == unfolded
        }, "unfolded at first: \(rexIDs(in: rig, prefix: prefix))")

        let first = try #require(sessionCells(in: rig).first)
        let button = try #require(disclosure(first) as? UIButton)
        #expect(button.accessibilityIdentifier == prefix + oppiSession + ".disclosure")
        #expect(button.accessibilityValue == "Expanded")
        let actions = try #require(rowElement(first)?.accessibilityCustomActions)
        #expect(actions.map(\.name) == ["Rename", "Close Session", "New Pane", "Hide Panes"], "VoiceOver reaches the disclosure through the row too")

        // A pane row reads as what its program is doing, with its window, folder,
        // and who waits; its value is its status and when its program last moved.
        // The time is relative to now, so only its shape is fixed. This fake Rex says
        // a bare shell runs in the pane, so its record's app names no harness.
        let pane = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == prefix + claudeBlock })
        #expect(pane.accessibilityLabel == "Fixing the build, in window agents, ~/workspace/oppi, needs you")
        let value = try #require(pane.accessibilityValue)
        #expect(value.hasPrefix("Needs approval"), "the value is \(value)")
        #expect(value.contains("ago"), "the record's own time rides in the value: \(value)")

        // Fold it: only that session's panes go.
        button.sendActions(for: .touchUpInside)
        let folded = ["header", oppiSession, dotfilesSession] + dotfilesPanes
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.rexIDs(in: rig, prefix: prefix) == folded
        })
        let foldedCell = try #require(sessionCells(in: rig).first)
        #expect((disclosure(foldedCell) as? UIButton)?.accessibilityValue == "Collapsed")

        // It outlasts a screen over the screen.
        rig.navigation.pushViewController(UIViewController(), animated: false)
        rig.navigation.popViewController(animated: false)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            self.pass(rig)
            return self.rexIDs(in: rig, prefix: prefix) == folded
        })

        // Unfold it again.
        let foldedAgain = try #require(sessionCells(in: rig).first)
        let again = try #require(disclosure(foldedAgain) as? UIButton)
        again.sendActions(for: .touchUpInside)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.rexIDs(in: rig, prefix: prefix) == unfolded
        })
    }

    /// A tap on a pane opens its session on that pane, a tap on the session
    /// row opens it on the focused one as before, and VoiceOver's activation
    /// of a pane does what its touch does.
    @Test func tappingAPaneOpensItsSessionOnThatPane() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        let prefix = "sshTerminal.rexList.\(rexHost.id.uuidString)."
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.sessionCells(in: rig).isEmpty })
        let follower = try #require(rig.built.followers[rexHost.id])
        follower.session.connectedProfile = rexHost
        var opened: [RexPaneTarget] = []
        follower.monitor.openPane = { opened.append($0) }

        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.actionCells(in: rig).contains { $0.accessibilityIdentifier == prefix + self.piBlock }
        })
        let pi = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == prefix + piBlock })
        try tap(pi, in: rig)
        #expect(opened == [RexPaneTarget(sessionID: oppiSession, blockID: piBlock, label: "pi")], "the tapped pane, not the focused one")
        #expect(pi.accessibilityActivate())
        #expect(opened.count == 2 && opened[1].blockID == piBlock)

        // The session row still opens the focused pane.
        let row = try #require(sessionCells(in: rig).first)
        try tap(row, in: rig)
        #expect(opened.last?.blockID == claudeBlock)
    }

    /// A fake Rex over Tailscale (both session list and terminal attach), for
    /// tests that open a Rex pane beside the list with no SSH sign-in.
    private func makeTailscaleRexRig(
        host: SSHTerminalProfile,
        rexURL: URL,
        registry: SSHTerminalRegistry
    ) throws -> (rig: Rig, world: RexFakeWorld, fake: RexFakeSession) {
        let world = RexFakeWorld(sessions: [.init(id: "session:1", label: "work", serverLabel: "work", windows: [
            .init(id: "window:1", label: "Window 1", panes: [
                .init(block: "b1", title: "zsh"),
                .init(block: "b2", title: "pi"),
            ]),
        ])])
        let fake = RexFakeSession(sessionID: "session:1", panes: [
            .init(block: "b1", label: "shell", title: "zsh", screen: "first pane"),
            .init(block: "b2", label: "shell", title: "pi", screen: "second pane"),
        ])
        world.setStatus(url: rexURL, hostID: "host-1")
        fake.setStatus(url: rexURL, hostID: "host-1")
        try hosts.save([host])
        hosts.store().rexDirect.apply(.available(url: rexURL, hostID: "host-1"), for: RexDirectHost(profile: host))
        let store = hosts.store
        let plan = RexRoutePlan(
            host: RexDirectHost(profile: host), store: store().rexDirect, tailnet: .fixed(true), isCurrent: { true },
            openDirect: { _, _, _, sink in world.host().open(sink: sink) }
        )
        let built = Built()
        let rig = try mount([host], built: built, inPanes: true) { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(
                    registry: registry, profileStore: store, openRexDirect: fake.openDirect(), rexTailnet: .fixed(true)
                ),
                monitor: RexMonitor(
                    directHost: RexDirectHost(profile: profile), publishDelay: .milliseconds(20),
                    retryDelay: { _, _ in .seconds(30) }
                ),
                signsInSilently: { _ in false },
                tailnetPlan: { _ in plan }
            )
            built.followers[profile.id] = follower
            return follower
        }
        return (rig, world, fake)
    }

    /// A saved host whose Rex serves on Tailscale opens its pane in a new pane
    /// straight over Tailscale: no password prompt, no Rex list re-read, and no
    /// `SSHTerminalRexSessionsViewController` under the terminal. VoiceOver gets
    /// the same choices as custom actions, and Back closes the split pane.
    @Test func aSavedHostWithTailscaleOpensRexPaneInNewPaneWithoutPasswordPrompt() async throws {
        let rexURL = try #require(URL(string: "https://rex.tail0000.ts.net"))
        let registry = SSHTerminalRegistry(
            backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { registry.closeAll(reason: "done") }
        // Password auth with no saved password, unreachable SSH host, and
        // opensRexSessions off: only a direct Tailscale pane open succeeds.
        let host = SSHTerminalProfile(
            host: "no-such-host.invalid", username: "alex", authentication: .password, opensRexSessions: false
        )
        let (rig, world, fake) = try makeTailscaleRexRig(host: host, rexURL: rexURL, registry: registry)
        defer { rig.tearDown() }
        let panes = try #require(rig.panes)
        let row = RexListViewController.Item.rexRow(host: host.id, id: "pane|session:1|b2")
        let cellID = "sshTerminal.rexList.\(host.id.uuidString).b2"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return rig.list.indexPath(for: row) != nil
                && self.actionCells(in: rig).contains { $0.accessibilityIdentifier == cellID }
        }, "the saved host's Rex pane row did not appear")
        let indexPath = try #require(rig.list.indexPath(for: row))
        let collection = try #require(collectionView(rig.list))
        let cell = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == cellID })
        let follower = try #require(rig.built.followers[host.id])

        #expect(rig.list.collectionView(collection, contextMenuConfigurationForItemsAt: [indexPath], point: .zero) != nil)
        let items = rig.list.rexPaneMenuItems(near: collection, for: row)
        #expect(items.map(\.title) == ["Open in New Pane to the Right", "Open in New Pane Below"])
        #expect(items.map(\.identifier) == ["pane.open.newPane.right", "pane.open.newPane.below"])
        #expect(cell.accessibilityCustomActions?.map(\.name) == ["Open in New Pane to the Right", "Open in New Pane Below", "Close Pane"])

        let listReadsBefore = world.requests("session.list").count
        items[0].run()

        var terminal: SSHTerminalViewController?
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            guard panes.panes.tree.leaves.count == 2, let opened = rig.scenePanes?.splitLeaves.first else { return false }
            terminal = panes.frontScreen(ofCell: opened.id) as? SSHTerminalViewController
            return terminal?.channel.connected == true
        }, "the Right item did not open the Rex pane's terminal")
        let shown = try #require(terminal)
        let target = RexPaneTarget(sessionID: "session:1", blockID: "b2", label: "pi")
        #expect(shown.channel.rex?.route == .tailscale(rexURL))
        #expect(shown.channel.rex?.shownTarget.blockID == "b2")
        #expect(registry.terminal(for: host.id, folder: nil, rexPane: target)?.channel === shown.channel)
        #expect(fake.requests("session.attach").count == 1)
        #expect(world.requests("session.list").count == listReadsBefore, "no Rex list re-read")
        #expect(!follower.session.passwordPrompt && !follower.session.showsTerminal)
        #expect(rig.list.presentedViewController == nil && panes.presentedViewController == nil, "no password prompt")
        #expect(shown.navigationController?.viewControllers.first is SSHTerminalRexPaneViewController)
        #expect(!(shown.navigationController?.viewControllers.contains { $0 is SSHTerminalRexSessionsViewController } ?? false))

        // Leaving the terminal closes its pane and ends its client channel.
        _ = shown.accessibilityPerformEscape()
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.scenePanes?.splitLeaves.isEmpty == true
        }, "Back did not close the split pane")
        #expect(!registry.holds(shown.channel))
    }

    /// A tailnet-only Rex — including a saved SSH host deduplicated into it —
    /// offers the new-pane items and accessibility actions and opens the pane's
    /// terminal over Tailscale in a new pane.
    @Test func aTailnetOnlyRexRowOffersNewPaneItemsAndOpens() async throws {
        let tailnetHost = try #require(RexTailnetHost(address: "rex.tail0000.ts.net", name: "Studio Rex"))
        let registry = SSHTerminalRegistry(
            backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { registry.closeAll(reason: "done") }
        let world = RexFakeWorld(sessions: [.init(id: "session:1", label: "work", serverLabel: "work", windows: [
            .init(id: "window:1", label: "Window 1", panes: [
                .init(block: "b1", title: "zsh"),
                .init(block: "b2", title: "pi"),
            ]),
        ])])
        let fake = RexFakeSession(sessionID: "session:1", panes: [
            .init(block: "b1", label: "shell", title: "zsh", screen: "first pane"),
            .init(block: "b2", label: "shell", title: "pi", screen: "second pane"),
        ])
        world.setStatus(url: tailnetHost.url, hostID: "host-1")
        fake.setStatus(url: tailnetHost.url, hostID: "host-1")
        let tailnetStore = RexDirectStore(
            defaults: try #require(UserDefaults(suiteName: "rex-list-tailnet-pane-\(UUID().uuidString)"))
        )
        tailnetStore.saveTailnetHost(tailnetHost)
        // A saved host reaching the same Rex is deduplicated into the tailnet
        // Rex; its pane rows still get the new-pane actions under the tailnet node.
        let deduped = SSHTerminalProfile(host: "mac-studio", username: "alex", authentication: .password, opensRexSessions: true)
        tailnetStore.apply(.available(url: tailnetHost.url, hostID: "host-1"), for: RexDirectHost(profile: deduped))
        let store = hosts.store
        let tailnetSection = RexTailnetSection(
            store: tailnetStore,
            discovery: RexTailnetDiscovery { _ in .unreachable },
            reach: { .systemOnly },
            makeFollower: { host in
                RexTailnetFollower(
                    host: host,
                    monitor: RexMonitor(
                        tailnet: host,
                        openDirect: { _, _, _, sink in world.host().open(sink: sink) },
                        publishDelay: .milliseconds(20),
                        retryDelay: { _, _ in .seconds(30) }
                    ),
                    session: SSHTerminalConnectSession(
                        registry: registry, profileStore: store, openRexDirect: fake.openDirect()
                    )
                )
            }
        )
        let built = Built()
        let rig = try mount([deduped], built: built, tailnetRex: tailnetSection, inPanes: true) { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false,
                session: SSHTerminalConnectSession(registry: registry, profileStore: store),
                signsInSilently: { _ in false }
            )
            built.followers[profile.id] = follower
            return follower
        }
        defer { rig.tearDown() }
        let panes = try #require(rig.panes)
        let row = RexListViewController.Item.rexRow(host: tailnetHost.id, id: "pane|session:1|b2")
        let cellID = "sshTerminal.rexList.\(tailnetHost.id.uuidString).b2"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return rig.list.indexPath(for: row) != nil
                && self.actionCells(in: rig).contains { $0.accessibilityIdentifier == cellID }
        }, "the tailnet Rex pane row did not appear")
        #expect(built.followers[deduped.id] == nil, "the saved host was deduplicated into the tailnet Rex")

        let indexPath = try #require(rig.list.indexPath(for: row))
        let collection = try #require(collectionView(rig.list))
        let cell = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == cellID })
        #expect(rig.list.collectionView(collection, contextMenuConfigurationForItemsAt: [indexPath], point: .zero) != nil)
        let items = rig.list.rexPaneMenuItems(near: collection, for: row)
        #expect(items.map(\.title) == ["Open in New Pane to the Right", "Open in New Pane Below"])
        #expect(items.map(\.identifier) == ["pane.open.newPane.right", "pane.open.newPane.below"])
        let actions = try #require(cell.accessibilityCustomActions)
        #expect(actions.map(\.name) == ["Open in New Pane to the Right", "Open in New Pane Below", "Close Pane"])

        // Activate via VoiceOver's Below custom action.
        let below = try #require(actions.first { $0.name == "Open in New Pane Below" })
        _ = below.actionHandler?(below)

        var terminal: SSHTerminalViewController?
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            guard panes.panes.tree.leaves.count == 2, let opened = rig.scenePanes?.splitLeaves.first else { return false }
            terminal = panes.frontScreen(ofCell: opened.id) as? SSHTerminalViewController
            return terminal?.channel.connected == true
        }, "the tailnet Rex pane did not open in a new pane")
        let shown = try #require(terminal)
        let target = RexPaneTarget(sessionID: "session:1", blockID: "b2", label: "pi")
        #expect(shown.channel.rex?.route == .tailscale(tailnetHost.url))
        #expect(shown.channel.rex?.shownTarget.blockID == "b2")
        #expect(registry.terminal(for: tailnetHost.id, folder: nil, rexPane: target)?.channel === shown.channel)
        #expect(panes.presentedViewController == nil)
        #expect(shown.navigationController?.viewControllers.first is SSHTerminalRexPaneViewController)
    }

    /// On a compact window (iPhone, narrow multitasking), a Rex pane row offers
    /// no new-pane items; its own Close stays, in the menu and for VoiceOver, and
    /// cell reuse clears them.
    @Test func compactWidthShowsNoNewPaneItemsAndReuseClearsActions() async throws {
        let rig = try mountTab([rexHost], inPanes: true)
        defer { rig.tearDown() }
        let row = RexListViewController.Item.rexRow(host: rexHost.id, id: "pane|\(oppiSession)|\(piBlock)")
        let cellID = "sshTerminal.rexList.\(rexHost.id.uuidString).\(piBlock)"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return rig.list.indexPath(for: row) != nil
                && self.actionCells(in: rig).contains { $0.accessibilityIdentifier == cellID }
        }, "the Rex pane row did not appear")
        let indexPath = try #require(rig.list.indexPath(for: row))
        let collection = try #require(collectionView(rig.list))
        let cell = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == cellID })
        #expect(cell.accessibilityCustomActions?.map(\.name) == ["Open in New Pane to the Right", "Open in New Pane Below", "Close Pane"])

        rig.window.traitOverrides.horizontalSizeClass = .compact
        rig.window.layoutIfNeeded()
        #expect(rig.list.rexPaneMenuItems(near: collection, for: row).isEmpty)
        // Its own Close needs no split: the menu keeps it at any width.
        #expect(rig.list.collectionView(collection, contextMenuConfigurationForItemsAt: [indexPath], point: .zero) != nil)
        #expect(cell.accessibilityCustomActions?.map(\.name) == ["Close Pane"])

        rig.window.traitOverrides.horizontalSizeClass = .regular
        rig.window.layoutIfNeeded()
        #expect(cell.accessibilityCustomActions?.count == 3)
        cell.prepareForReuse()
        #expect(cell.accessibilityCustomActions == nil)
    }

    /// When another pane already shows the Rex session's live terminal, Open in
    /// New Pane focuses that pane and switches it to the picked pane instead of
    /// opening a duplicate pane or dialing again.
    @Test func anAlreadyLiveRexTerminalFocusesItsPaneInsteadOfOpeningANewOne() async throws {
        let rexURL = try #require(URL(string: "https://rex.tail0000.ts.net"))
        let registry = SSHTerminalRegistry(
            backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { registry.closeAll(reason: "done") }
        let host = SSHTerminalProfile(
            host: "no-such-host.invalid", username: "alex", authentication: .password, opensRexSessions: false
        )
        let (rig, _, fake) = try makeTailscaleRexRig(host: host, rexURL: rexURL, registry: registry)
        defer { rig.tearDown() }
        let panes = try #require(rig.panes)
        let b1Row = RexListViewController.Item.rexRow(host: host.id, id: "pane|session:1|b1")
        let b2Row = RexListViewController.Item.rexRow(host: host.id, id: "pane|session:1|b2")
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return rig.list.indexPath(for: b1Row) != nil && rig.list.indexPath(for: b2Row) != nil
        }, "the Rex pane rows did not appear")
        let collection = try #require(collectionView(rig.list))

        // Open b1 in a split pane first.
        let b1Items = rig.list.rexPaneMenuItems(near: collection, for: b1Row)
        try #require(b1Items.first).run()
        var terminal: SSHTerminalViewController?
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            guard panes.panes.tree.leaves.count == 2, let opened = rig.scenePanes?.splitLeaves.first else { return false }
            terminal = panes.frontScreen(ofCell: opened.id) as? SSHTerminalViewController
            return terminal?.channel.connected == true
        })
        let shown = try #require(terminal)
        let splitID = try #require(rig.scenePanes?.splitLeaves.first?.id)
        #expect(shown.channel.rex?.shownTarget.blockID == "b1")
        #expect(fake.requests("session.attach").count == 1)

        // Move focus back to the Rex list pane, then ask to open b2 in a new pane.
        panes.focus(cell: panes.panes.mainLeafID)
        #expect(panes.panes.tree.focus == panes.panes.mainLeafID)

        let b2Items = rig.list.rexPaneMenuItems(near: collection, for: b2Row)
        try #require(b2Items.first).run()

        #expect(panes.panes.tree.focus == splitID, "focus moved to the pane already showing the live terminal")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(250)) {
            panes.panes.tree.leaves.count == 2
        }, "no duplicate pane was opened")
        #expect(shown.channel.rex?.shownTarget.blockID == "b2", "the live terminal switched to the picked pane")
        #expect(fake.requests("session.attach").count == 1, "no second Rex session connection")
    }

    // MARK: Changing Rex

    private func json(_ request: RexFakeHost.Request) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? NSDictionary)
    }

    /// A follower reading a fake Rex that keeps its state (`RexFakeWorld`), ready to change it.
    private func managedFollower(_ world: RexFakeWorld) async throws -> SSHTerminalRexFollower {
        let follower = makeFollower(rexHost, stream: RexPreviewStreamHost(world: world))
        follower.sync(active: true)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.canManage })
        return follower
    }

    private func titles(_ follower: SSHTerminalRexFollower) -> [String] { sessions(of: follower).map(\.title) }

    /// New Session on a host whose Rex is not running is the person's ask there: one
    /// starting read, the same as Start Rex, then the session is made and opened.
    /// The reads before it only asked.
    @Test func newSessionStartsARexThatIsNotRunningThenCreatesIt() async throws {
        let world = RexFakeWorld.preview()
        let host = StoppedRexStreamHost(world: world)
        let follower = SSHTerminalRexFollower(
            profile: rexHost, promptsAutomatically: false,
            session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store),
            monitor: RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .seconds(30) }),
            standIn: host
        )
        defer { follower.close() }
        follower.sync(active: true)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.monitor.absence == .notRunning })
        #expect(host.commands == [RexBridge.commandWithoutAutostart])
        var opened: [RexPaneTarget] = []
        follower.monitor.openPane = { opened.append($0) }

        await follower.createSession()
        #expect(follower.manageFailure == nil)
        #expect(host.commands == [RexBridge.commandWithoutAutostart, RexBridge.command])
        #expect(world.requests("session.create").count == 1)
        #expect(opened == [RexPaneTarget(sessionID: "session:new-1", blockID: "block:new-1-1", label: "Shell")])
    }

    /// New Rex Session asks Rex for a session with one window holding a shell,
    /// opens that shell's pane, hands the claim on it back, and the list gains
    /// the session from Rex's own event.
    @Test func creatingASessionAsksForAShellWindowOpensItAndTheListFollowsRex() async throws {
        let world = RexFakeWorld.preview()
        let follower = try await managedFollower(world)
        defer { follower.close() }
        var opened: [RexPaneTarget] = []
        follower.monitor.openPane = { opened.append($0) }

        await follower.createSession()
        let create = try #require(world.requests("session.create").first)
        let shell: NSDictionary = ["initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]]]
        #expect(try json(create) == shell, "no name: Rex chooses one")
        #expect(opened == [RexPaneTarget(sessionID: "session:new-1", blockID: "block:new-1-1", label: "Shell")])
        let disown = try #require(world.requests("session.disown_block").first)
        #expect(try json(disown) == ["session_id": "session:new-1", "block_ids": ["block:new-1-1"]] as NSDictionary)
        #expect(follower.manageFailure == nil && follower.canManage)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.titles(follower) == ["oppi", "dotfiles", "new-session-1"] }, "the list follows the event")
    }

    @Test func renamingSendsTheTrimmedNameAnEmptyOneRestoresRexsAndTheListFollows() async throws {
        let world = RexFakeWorld.preview()
        let follower = try await managedFollower(world)
        defer { follower.close() }

        await follower.rename(session: oppiSession, to: "  work  ")
        #expect(try json(try #require(world.requests("session.set_label").last)) == ["session_id": oppiSession, "label": "work"] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.titles(follower) == ["work", "dotfiles"] })

        await follower.rename(session: oppiSession, to: "   ")
        #expect(try json(try #require(world.requests("session.set_label").last)) == ["session_id": oppiSession, "label": ""] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.titles(follower) == ["oppi", "dotfiles"] }, "Rex gave the session its own name back")
    }

    @Test func closingDestroysTheSessionAndItLeavesTheList() async throws {
        let world = RexFakeWorld.preview()
        let follower = try await managedFollower(world)
        defer { follower.close() }
        await follower.close(session: dotfilesSession)
        #expect(try json(try #require(world.requests("session.destroy").first)) == ["session_id": dotfilesSession] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.titles(follower) == ["oppi"] })
        #expect(follower.manageFailure == nil)
    }

    private func panes(_ follower: SSHTerminalRexFollower) -> [SSHTerminalRexListPane] {
        SSHTerminalRexListRow.rows(hostName: "h", state: follower.listState).compactMap {
            if case .pane(let pane) = $0.kind { pane } else { nil }
        }
    }

    /// Close Pane asks Rex for that one block. The session keeps its other panes,
    /// and the list follows Rex's own events.
    @Test func closingAPaneSendsBlockCloseAndTheSessionKeepsItsOthers() async throws {
        let world = RexFakeWorld.preview()
        let follower = try await managedFollower(world)
        defer { follower.close() }
        #expect(panes(follower).contains { $0.blockID == claudeBlock })

        await follower.close(pane: claudeBlock, in: oppiSession)
        #expect(
            try json(try #require(world.requests("block.close").first))
                == ["session_id": oppiSession, "block_id": claudeBlock] as NSDictionary
        )
        #expect(follower.manageFailure == nil)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                let left = self.panes(follower).map(\.blockID)
                return left == [self.piBlock, self.logsBlock, self.codexBlock]
            },
            "the pane leaves its window; the session keeps its other one"
        )
    }

    /// The pane rows' cells: the list's action cells that stand for a block.
    private func paneCells(in rig: Rig) -> [SSHTerminalRexListActionCell] {
        let block = "sshTerminal.rexList.\(rexHost.id.uuidString).block:"
        return actionCells(in: rig).filter { $0.accessibilityIdentifier?.hasPrefix(block) == true }
    }

    private func paneCell(_ block: String, in rig: Rig) -> SSHTerminalRexListActionCell? {
        let id = "sshTerminal.rexList.\(rexHost.id.uuidString).\(block)"
        return paneCells(in: rig).first { $0.accessibilityIdentifier == id }
    }

    /// A pane's row closes that pane from its own action (the swipe's, for
    /// VoiceOver); a session left with no pane says so, and closing that empty
    /// session asks nothing: there is no program left to end.
    @Test func closingAPaneLeavesNoPanesAndAnEmptySessionClosesWithoutAsking() async throws {
        let world = RexFakeWorld.preview()
        let rig = try mountTab([rexHost], standIn: { _ in RexPreviewStreamHost(world: world) })
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.paneCells(in: rig).count == 4
        })

        // dotfiles holds one pane (codex): closing it leaves the session with none.
        let codex = try #require(paneCell(codexBlock, in: rig))
        #expect(
            codex.accessibilityCustomActions?.map(\.name) == ["Close Pane"],
            "a compact window offers no new-pane items, and keeps Close Pane"
        )
        let close = try #require(codex.accessibilityCustomActions?.first { $0.name == "Close Pane" })
        _ = close.actionHandler?(close)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { world.requests("block.close").count == 1 })
        #expect(try json(world.requests("block.close")[0]) == ["session_id": dotfilesSession, "block_id": codexBlock] as NSDictionary)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.paneCells(in: rig).count == 3
                && self.sessionCells(in: rig).last.map { self.rowElement($0)?.accessibilityLabel == "dotfiles, No panes" } == true
        }, "the closed pane leaves the card, and the session's heading says it has none")
        let cell = try #require(self.sessionCells(in: rig).last)
        #expect(disclosure(cell)?.accessibilityIdentifier == nil, "an empty session has nothing to fold")

        // The empty session's Close Session asks nothing and closes it.
        let action = try customAction("Close Session", of: cell)
        _ = action.actionHandler?(action)
        #expect(rig.list.presentedViewController == nil, "an empty session has nothing to confirm")
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { world.requests("session.destroy").count == 1 })
        #expect(try json(world.requests("session.destroy")[0]) == ["session_id": dotfilesSession] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.sessionCells(in: rig).count == 1
        })
    }

    /// The session heading's ⋯ carries the same Rename and Close Session the
    /// swipe has, with stable ids, and VoiceOver reaches it.
    @Test func aSessionHeadingOffersRenameAndCloseInItsEllipsis() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.sessionCells(in: rig).isEmpty })
        let cell = try #require(sessionCells(in: rig).first)
        let menu = try #require(cell.actionsElement as? UIButton)
        #expect(menu.accessibilityIdentifier == "sshTerminal.rexList.\(rexHost.id.uuidString).\(oppiSession).menu")
        #expect(menu.accessibilityLabel == "Session Actions")
        #expect(menu.showsMenuAsPrimaryAction, "a touch opens the menu")
        #expect(menu.menu?.children.compactMap { ($0 as? UIAction)?.title } == ["Rename", "Close Session"])
        #expect((cell.accessibilityElements ?? []).contains { ($0 as AnyObject) === menu }, "VoiceOver reaches the same menu")
    }

    /// A refusal shows under the heading as Rex said it, the list stays as it
    /// was, and the next change that works clears it.
    @Test func aRefusalShowsInlineAndTheNextSuccessClearsIt() async throws {
        let world = RexFakeWorld.preview()
        let follower = try await managedFollower(world)
        defer { follower.close() }
        var opened = 0
        follower.monitor.openPane = { _ in opened += 1 }

        world.refuse("session.create", code: "conflict", message: "the server has as many sessions as it allows")
        await follower.createSession()
        #expect(follower.manageFailure == "Could not create a session. Rex refused: the server has as many sessions as it allows")
        #expect(opened == 0 && titles(follower) == ["oppi", "dotfiles"])
        let listed = SSHTerminalRexListRow.rows(hostName: "h", state: follower.listState)
        #expect(listed.contains { $0.id == "action" && $0.kind == .failure(follower.manageFailure ?? "") })

        world.refuse("session.destroy", code: "session_not_found", message: "no such session")
        await follower.close(session: "session:gone")
        #expect(follower.manageFailure == "Could not close the session. Rex refused: no such session")

        world.refuse("session.create", code: nil)
        await follower.createSession()
        #expect(follower.manageFailure == nil && opened == 1)
    }

    @Test func withNoStreamNothingCanBeChangedAndTheCallSaysSo() async throws {
        let follower = makeFollower(rexHost, stream: RexPreviewStreamHost(world: RexFakeWorld.preview()))
        defer { follower.close() }
        #expect(!follower.canManage)
        await follower.close(session: oppiSession)
        #expect(follower.manageFailure == "Could not close the session. The connection to Rex closed.")
    }

    /// Calls a UIAlertAction's handler, as a tap on its button would.
    private func press(_ title: String, in alert: UIAlertController) throws {
        let action = try #require(alert.actions.first { $0.title == title }, "no \(title) button")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = try #require(action.value(forKey: "handler") as AnyObject?)
        unsafeBitCast(block, to: Handler.self)(action)
    }

    private func customAction(_ name: String, of cell: SSHTerminalRexListSessionCell) throws -> UIAccessibilityCustomAction {
        try #require(rowElement(cell)?.accessibilityCustomActions?.first { $0.name == name }, "no \(name) action")
    }

    /// Close is asked about first, and nothing is sent until it is confirmed;
    /// Rename takes a name in an alert. Both are on the row as custom actions,
    /// beside the swipe.
    @Test func closingNeedsAConfirmationAndRenamingTakesAName() async throws {
        let world = RexFakeWorld.preview()
        let rig = try mountTab([rexHost], standIn: { _ in RexPreviewStreamHost(world: world) })
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.sessionCells(in: rig).count == 2 && self.rowElement(self.sessionCells(in: rig)[0])?.accessibilityCustomActions?.isEmpty == false
        })
        let dotfilesCell = try #require(sessionCells(in: rig).last)
        #expect(rowElement(dotfilesCell)?.accessibilityCustomActions?.map(\.name) == ["Rename", "Close Session", "New Pane", "Hide Panes"])

        // Close: an alert names the session and says what ends; Cancel sends nothing.
        _ = try customAction("Close Session", of: dotfilesCell).actionHandler?(try customAction("Close Session", of: dotfilesCell))
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController is UIAlertController })
        var alert = try #require(rig.list.presentedViewController as? UIAlertController)
        #expect(alert.title == "Close session \u{201C}dotfiles\u{201D}?" && alert.message == "Every pane's program ends.")
        #expect(alert.actions.map(\.style) == [.destructive, .cancel])
        #expect(world.requests("session.destroy").isEmpty, "asking is not closing")
        try press("Cancel", in: alert)
        rig.list.dismiss(animated: false)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController == nil })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { world.requests("session.destroy").isEmpty })

        // Rename: the field starts with the name; the new one goes to Rex.
        _ = try customAction("Rename", of: dotfilesCell).actionHandler?(try customAction("Rename", of: dotfilesCell))
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController is UIAlertController })
        alert = try #require(rig.list.presentedViewController as? UIAlertController)
        #expect(alert.title == "Rename Session" && alert.textFields?.first?.text == "dotfiles")
        alert.textFields?.first?.text = "config"
        try press("Rename", in: alert)
        rig.list.dismiss(animated: false)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController == nil })
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { world.requests("session.set_label").count == 1 })
        #expect(try json(world.requests("session.set_label")[0]) == ["session_id": dotfilesSession, "label": "config"] as NSDictionary)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.sessionCells(in: rig).compactMap { self.rowElement($0)?.accessibilityLabel }.contains { $0.hasPrefix("config,") }
        })

        // Confirmed, close sends the call and the row goes.
        let renamed = try #require(sessionCells(in: rig).last)
        _ = try customAction("Close Session", of: renamed).actionHandler?(try customAction("Close Session", of: renamed))
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController is UIAlertController })
        alert = try #require(rig.list.presentedViewController as? UIAlertController)
        #expect(alert.title == "Close session \u{201C}config\u{201D}?")
        try press("Close Session", in: alert)
        rig.list.dismiss(animated: false)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.list.presentedViewController == nil })
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { world.requests("session.destroy").count == 1 })
        #expect(try json(world.requests("session.destroy")[0]) == ["session_id": dotfilesSession] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.sessionCells(in: rig).count == 1
        })
    }

    /// A host with Rex running and nothing in it offers one row, New Session, and it
    /// makes a session and opens it. Beside sessions there is no such row: the
    /// heading's ⋯ and the page's ＋ make one.
    @Test func theEmptySectionsNewSessionRowCreatesAndOpensTheShell() async throws {
        let world = RexFakeWorld(sessions: [])
        let rig = try mountTab([rexHost], standIn: { _ in RexPreviewStreamHost(world: world) })
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[rexHost.id])
        var opened: [RexPaneTarget] = []
        follower.monitor.openPane = { opened.append($0) }
        let id = "sshTerminal.rexList.\(rexHost.id.uuidString).new"
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.actionCells(in: rig).contains { $0.accessibilityIdentifier == id }
        })
        let row = try #require(actionCells(in: rig).first { $0.accessibilityIdentifier == id })
        #expect(row.accessibilityLabel == "New Session")
        try tap(row, in: rig)
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { opened.count == 1 })
        #expect(opened[0].sessionID == "session:new-1")
        // The row goes once the section has a session, and the heading still offers one.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            self.pass(rig)
            return self.sessionCells(in: rig).count == 1 && !self.actionCells(in: rig).contains { $0.accessibilityIdentifier == id }
        })
    }

    @Test func theTabStopsReadingWhenItDisappearsAndReadsAgainOnReturn() async throws {
        let rig = try mountTab([rexHost])
        defer { rig.tearDown() }
        let stream = try #require(rig.built.streams[rexHost.id])
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.count == 1 })

        let covering = UIViewController()
        rig.navigation.pushViewController(covering, animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.first?.isClosed == true }, "a screen over the tab stops its monitor")
        rig.navigation.popViewController(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stream.hosts.count == 2 }, "the tab reads Rex again on return")
    }

    /// A host that would ask is not dialed by the tab, and the tap is what runs
    /// the connect.
    @Test func aRexHostThatNeedsAPromptShowsTapToConnectAndNeverDialsOnItsOwn() async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let rig = try mountDialingTab([host], silent: Silent(false))
        defer { rig.tearDown() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { !self.actionCells(in: rig).isEmpty })
        let connect = try #require(actionCells(in: rig).first)
        #expect(connect.accessibilityIdentifier == "sshTerminal.rexList.\(host.id.uuidString).connect")
        #expect(connect.accessibilityLabel == "Tap to connect")
        let session = try #require(rig.built.followers[host.id]).session
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            !session.connecting && !session.passwordPrompt && session.hostFailure == nil && rig.list.presentedViewController == nil
        }, "the tab dialed nothing and showed no sheet by itself")

        try tap(connect, in: rig)
        #expect(session.connecting || session.failure != nil, "the tap runs the normal connect")
        session.cancel()
    }

    /// What an automatic sign-in can run into although the host looked quiet:
    /// a key that changed or is not trusted, or a password that is not there.
    enum Hit: CaseIterable {
        case changedKey, unknownKey, missingPassword
    }

    /// The tab started the sign-in itself, so it must not present what it ran
    /// into: the row says so and offers Tap to connect, and the tap is what
    /// shows the trust decision or the password sheet.
    @Test(arguments: Hit.allCases)
    func anAutomaticSignInThatHitsAPromptPresentsNothingUntilTheTap(_ hit: Hit) async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let silent = Silent(true)
        let rig = try mountDialingTab([host], silent: silent)
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[host.id])
        let session = follower.session
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.automaticAttempt }, "the tab signs in by itself when nothing would ask")
        session.cancel()
        silent.value = false

        let keyA = SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZbA0Hd5UkWHXHAQsrp7ZCdVjLOZsb9eJwvcdU6UT5q")
        let keyB = SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyOtherKeyOtherKeyOtherKeyOtherKeyOtherKe")
        session.failure = nil
        switch hit {
        case .changedKey: session.hostFailure = .hostKeyMismatch(saved: keyA, presented: keyB)
        case .unknownKey: session.hostFailure = .unknownHostKey(keyB)
        case .missingPassword: session.passwordPrompt = true
        }
        func pass() {
            rig.list.setNeedsUpdateProperties()
            rig.list.updatePropertiesIfNeeded()
            rig.list.view.layoutIfNeeded()
        }
        pass()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            pass()
            return rig.list.presentedViewController == nil
        }, "nothing is presented for what an automatic sign-in hit")
        #expect(follower.needsTap)
        let ids = collectionCells(rig.list).compactMap(\.accessibilityIdentifier)
        let prefix = "sshTerminal.rexList.\(host.id.uuidString)."
        #expect(ids.contains(prefix + "connect") && ids.contains(prefix + "failure"), "a failure line and Tap to connect")

        let connect = try #require(actionCells(in: rig).first)
        try tap(connect, in: rig)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            pass()
            return rig.list.presentedViewController != nil
        }, "the tap presents it")
        session.passwordPrompt = false
        session.hostFailure = nil
    }

    /// The hold is for the list's own sign-in. A pane opened from a row (or a
    /// pane terminal's Reconnect) runs on the same session and chrome with
    /// `listsRexSessions` off: its password prompt is the person's own action.
    @Test func aPanesPromptAfterAnAutomaticSignInIsPresented() async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let rig = try mountDialingTab([host], silent: Silent(true))
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[host.id])
        let session = follower.session
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.automaticAttempt })
        session.cancel()

        // The sign-in held its prompt; a pane open then asks for a password.
        session.listsRexSessions = false
        session.passwordPrompt = true
        #expect(!follower.holdsPrompts)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            rig.list.setNeedsUpdateProperties()
            rig.list.updatePropertiesIfNeeded()
            return rig.list.presentedViewController != nil
        }, "the pane's prompt is presented")
        session.passwordPrompt = false
    }

    /// A host saved with other credentials is a new host: the old one's
    /// trust failure must neither show nor be reopened by a tap.
    @Test func aHostSavedWithOtherCredentialsDropsWhatTheOldOneRanInto() async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let follower = SSHTerminalRexFollower(
            profile: host, promptsAutomatically: false,
            session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store),
            signsInSilently: { _ in true }
        )
        defer { follower.close() }
        follower.sync(active: true)
        try #require(follower.automaticAttempt)
        follower.session.cancel()
        follower.session.failure = nil
        follower.session.hostFailure = .hostKeyMismatch(
            saved: SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZbA0Hd5UkWHXHAQsrp7ZCdVjLOZsb9eJwvcdU6UT5q"),
            presented: SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyOtherKeyOtherKeyOtherKeyOtherKeyOtherKe")
        )
        #expect(follower.promptNote != nil && follower.needsTap)

        var edited = host
        edited.port = 2
        follower.update(profile: edited)
        #expect(follower.promptNote == nil && follower.session.hostFailure == nil && !follower.automaticAttempt)
        #expect(!follower.holdsPrompts)
    }

    /// A host edited or deleted while the tab was covered is signed in, and
    /// saved, from the saved copy, never from the one the tab held before.
    @Test func aHostEditedWhileTheTabWasCoveredIsSignedInFromTheSavedCopy() async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let silent = Silent(false)
        let rig = try mountDialingTab([host], silent: silent)
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[host.id])
        rig.navigation.pushViewController(UIViewController(), animated: false)

        // The form saved a new port; meanwhile an approval makes the host quiet.
        var edited = host
        edited.port = 2
        try hosts.store().save(edited)
        silent.value = true
        rig.navigation.popViewController(animated: false)

        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { follower.session.attemptedPort != 22 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) {
            follower.session.attemptedPort == 2 && self.hosts.store().profile(id: host.id)?.port == 2
        }, "it signs in with the saved copy and the edit is not saved over")
        follower.session.cancel()
    }

    @Test func aHostDeletedWhileTheTabWasCoveredIsNeitherSignedInNorSavedBack() async throws {
        let host = SSHTerminalProfile(host: "127.0.0.1", port: 1, username: "alex", authentication: .deviceKey, opensRexSessions: true)
        let silent = Silent(false)
        let rig = try mountDialingTab([host], silent: silent)
        defer { rig.tearDown() }
        let follower = try #require(rig.built.followers[host.id])
        rig.navigation.pushViewController(UIViewController(), animated: false)
        try hosts.store().delete(id: host.id)
        silent.value = true
        rig.navigation.popViewController(animated: false)

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) {
            !follower.session.connecting && follower.session.failure == nil && self.hosts.store().load().isEmpty
        }, "nothing dials the deleted host and the list stays empty")
    }

    /// The Keychain is asked once per visit, not on every pass of the screen.
    @Test func whetherASignInWouldAskIsNotReadOnEveryPass() {
        var asked = 0
        let follower = SSHTerminalRexFollower(
            profile: rexHost, promptsAutomatically: false,
            session: SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store),
            signsInSilently: { _ in asked += 1; return false }
        )
        defer { follower.close() }
        for _ in 0..<5 {
            _ = follower.needsTap
            follower.sync(active: true)
        }
        #expect(asked == 1)
        follower.appeared()
        _ = follower.needsTap
        #expect(asked == 2, "returning to the screen asks again")
    }
}

/// A terminal's connection whose Rex bridge is a fake host: every stream the
/// terminal opens for `RexBridge.command` is the next one `serve` makes.
private final class RexBridgeConnection: SSHTerminalConnection {
    private let serve: @Sendable (@escaping SSHPTYByteSink) -> SSHExecStream

    init(serve: @escaping @Sendable (@escaping SSHPTYByteSink) -> SSHExecStream) { self.serve = serve }

    func close() {}
    func send(_ bytes: Data) async throws {}
    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {}
    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        guard RexBridge.isBridge(command) else { throw SSHConnectionError.notConnected }
        return serve(sink)
    }
    func run(_ command: String, input: Data) async throws -> SSHExecResult { throw SSHConnectionError.commandRequestRejected }
    func checkAlive() async throws {}
    func cancel() async {}
}

/// The terminal's Rex monitor tells the Terminal tab what it found on the
/// host, and it must keep doing that in a terminal whose Run on Connect
/// command is `herdr`.
@Suite("Rex findings from a Herdr terminal", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SSHTerminalRexFindingBarContextTests {
    private let hosts = IsolatedHosts()
    private let mini = SSHTerminalProfile(host: "mac-mini", username: "alex", authentication: .deviceKey, startupCommand: "herdr")

    private func mountHerdrTerminal(
        serve: @escaping @Sendable (@escaping SSHPTYByteSink) -> SSHExecStream
    ) throws -> (window: UIWindow, channel: SSHTerminalChannel) {
        try hosts.save([mini])
        let session = SSHTerminalConnectSession(registry: SSHTerminalRegistry(), profileStore: hosts.store)
        session.connectedProfile = mini
        let channel = try SSHTerminalChannel()
        channel.opened(RexBridgeConnection(serve: serve), command: "herdr")
        // The screen leaves when its session stops showing a terminal.
        session.channel = channel
        session.showsTerminal = true
        let controller = SSHTerminalViewController(channel: channel, reconnect: {}, editHost: {}, session: session)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        return (window, channel)
    }

    private func tearDown(_ mounted: (window: UIWindow, channel: SSHTerminalChannel)) {
        mounted.window.isHidden = true
        mounted.window.rootViewController = nil
        mounted.channel.close(reason: "done")
    }

    /// Rex read on the host of a `herdr` terminal is remembered, so the
    /// Terminal tab follows that host.
    @Test func aHerdrTerminalThatReadsRexRemembersTheHost() async throws {
        let world = RexFakeWorld.preview()
        let mounted = try mountHerdrTerminal { world.host().open(sink: $0) }
        defer { tearDown(mounted) }
        #expect(!hosts.store().rexHosts.hasSeenRex(on: mini))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.hosts.store().rexHosts.hasSeenRex(on: self.mini) })
        #expect(!world.requests("session.attach_all").isEmpty, "the Herdr terminal read Rex")
    }

    /// No `rex` on the host of a `herdr` terminal: the memory is dropped.
    @Test func aHerdrTerminalOnAHostWithoutRexForgetsTheHost() async throws {
        hosts.store().rexHosts.markSeen(mini)
        let mounted = try mountHerdrTerminal { sink in
            let host = RexFakeHost { _ in .hold }
            let stream = host.open(sink: sink)
            Task { host.end(status: 5) }
            return stream
        }
        defer { tearDown(mounted) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !self.hosts.store().rexHosts.hasSeenRex(on: self.mini) })
    }
}
