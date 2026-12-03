import Foundation
import Testing
import UIKit
@testable import Oppi

/// Which harness a Rex pane runs, from the process facts Rex reports
/// (`process`, `process_changed`), as Rex's own app picks a pane's glyph.
@Suite("Rex pane harness")
struct RexHarnessTests {
    private typealias Running = RexPaneProcess.Running

    private func process(_ json: String) throws -> RexPaneProcess {
        try JSONDecoder().decode(RexPaneProcess.self, from: Data(json.utf8))
    }

    private let shell = #"{"pid":40,"name":"zsh","path":"/bin/zsh","argv0":"-zsh"},{"pid":1,"name":"login","path":"/usr/bin/login"}"#
    private let node = #""name":"node","path":"/opt/homebrew/Cellar/node/25.0.0/bin/node","argv0":"node""#

    /// A harness installed as a `node` script is `node` to the process table: its script names it.
    @Test func aNodeScriptHarnessResolvesByItsScriptNotNode() throws {
        func harness(script: String) throws -> RexHarness? {
            try process(#"{"child":{"pid":1,"name":"login"},"foreground":{"pid":9,\#(node),"script":"\#(script)"},"ancestors":[\#(shell)]}"#)
                .paneForeground.harness
        }
        #expect(try harness(script: "/opt/homebrew/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js") == .pi)
        #expect(try harness(script: "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js") == .codex)
        #expect(try harness(script: "/usr/local/lib/node_modules/@github/copilot/npm-loader.js") == .copilot)
        #expect(try harness(script: "/srv/job.js") == nil, "a script no harness has is no harness")
    }

    /// Claude Code runs as a version-named native binary; the link it was started through names it.
    @Test func aNativeHarnessResolvesByTheLinkItWasStartedThrough() throws {
        let claude = try process(#"{"child":{"pid":1,"name":"login"},"foreground":{"pid":9,"name":"2.1.335","path":"/Users/alex/.local/share/claude/versions/2.1.335","invoked_path":"/Users/alex/.local/bin/claude","argv0":"claude","cwd":"/Users/alex/oppi"},"ancestors":[\#(shell)]}"#)
        #expect(claude.paneForeground == RexPaneForeground(command: "claude", harness: .claude, cwd: "/Users/alex/oppi"))
        #expect(RexHarness(processes: [Running(name: "agy")]) == .antigravity)
        #expect(RexHarness(processes: [Running(name: "cursor-agent")]) == .cursor)
    }

    /// A tool a harness runs in front of it still shows the harness above it; a
    /// shell, or a program no harness started, is none.
    @Test func theNearestHarnessAboveTheForegroundCounts() throws {
        let vim = try process(#"{"child":{"pid":1,"name":"login"},"foreground":{"pid":12,"name":"vim"},"ancestors":[{"pid":11,"name":"zsh"},{"pid":10,"name":"herdr"},\#(shell)]}"#)
        #expect(vim.paneForeground.harness == .herdr)
        #expect(vim.paneForeground.command == "vim")
        let idle = try process(#"{"child":{"pid":1,"name":"login"},"foreground":{"pid":40,"name":"zsh","argv0":"-zsh"},"ancestors":[{"pid":1,"name":"login"}]}"#)
        #expect(idle.paneForeground == RexPaneForeground(command: nil, harness: nil, cwd: nil))
        let htop = try process(#"{"child":{"pid":1,"name":"login"},"foreground":{"pid":9,"name":"htop"},"ancestors":[\#(shell)]}"#)
        #expect(htop.paneForeground.harness == nil)
    }

    /// A name that only contains a harness's name is not it.
    @Test func onlyAWholeNameMatches() {
        #expect(RexHarness(word: "pip") == nil)
        #expect(RexHarness(word: "claudette") == nil)
        #expect(RexHarness(word: "/opt/homebrew/bin/gemini") == .gemini)
        #expect(RexHarness(word: "claude-code") == .claude, "Claude Code's OSC 7501 app")
    }

    /// Rex keeps a program's status record after the program exits, so once Rex
    /// has said what runs in the pane, the processes decide; the `app` a record
    /// names counts only while nothing about the processes is known.
    @Test func processFactsWinOverAStatusRecordsApp() {
        let stale = SSHTerminalPaneRecord(id: "", state: .idle, app: "opencode")
        func pane(_ foreground: RexPaneForeground?) -> RexSnapshot.Pane {
            RexSnapshot.Pane(blockID: "b", label: "shell", title: nil, pwd: nil, records: [stale], foreground: foreground)
        }
        #expect(pane(nil).harness == .opencode)
        #expect(pane(RexPaneForeground(command: nil, harness: nil, cwd: nil)).harness == nil)
        #expect(pane(RexPaneForeground(command: "claude", harness: .claude, cwd: nil)).harness == .claude)
        let claude = SSHTerminalPaneRecord(id: "", state: .working, app: "claude-code")
        #expect(RexSnapshot.Pane(blockID: "b", label: nil, title: nil, pwd: nil, records: [claude]).harness == .claude)
    }

    /// Every harness with a mark has its image in the Rex module's catalog.
    @Test @MainActor func everyMarkIsInTheCatalog() {
        for harness in RexHarness.allCases {
            guard let mark = harness.mark else { continue }
            #expect(UIImage(named: mark) != nil, "\(harness) has no image \(mark)")
        }
    }
}
