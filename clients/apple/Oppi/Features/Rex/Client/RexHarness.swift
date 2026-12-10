import Foundation

/// A coding-agent harness running in a Rex pane, matched the way Rex matches its
/// own pane icons: by the program's name and by its command path, from the
/// process facts Rex reports (`com.superlogical.terminal.process`,
/// `process_changed`). Rex's API names the processes, not an icon, so the list
/// of harnesses and their marks is this client's. A harness installed as a
/// `node` or Python script (`pi`, `codex`, `copilot`) resolves by its script.
enum RexHarness: String, CaseIterable, Sendable {
    case claude
    case pi
    case codex
    case antigravity = "agy"
    case cursor = "cursor-agent"
    case herdr
    case gemini
    case opencode
    case amp
    case droid
    case aider
    case goose
    case copilot
    case kimi
    case qwen
    case crush
    case grok
    case vibe
    case kilo

    /// What the harness calls itself.
    var title: String {
        switch self {
        case .claude: "Claude Code"
        case .pi: "pi"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .cursor: "Cursor"
        case .herdr: "herdr"
        case .gemini: "Gemini CLI"
        case .opencode: "OpenCode"
        case .amp: "Amp"
        case .droid: "Droid"
        case .aider: "Aider"
        case .goose: "Goose"
        case .copilot: "Copilot"
        case .kimi: "Kimi"
        case .qwen: "Qwen Code"
        case .crush: "Crush"
        case .grok: "Grok"
        case .vibe: "Vibe"
        case .kilo: "Kilo"
        }
    }

    /// Whether this harness is a coding agent rather than a terminal
    /// multiplexer (`herdr`). `SSHTerminalAgentDetection` uses this so a Herdr
    /// client keeps the shell's keys and stays out of agent pickers.
    var isAgent: Bool {
        self != .herdr
    }

    /// Program names: an executable, script, or OSC 7501 `app` with one of
    /// these basenames is the harness.
    var names: [String] {
        switch self {
        case .claude: ["claude", "claude-code"]
        case .antigravity: ["agy", "antigravity", "antigravity-cli"]
        case .opencode: ["opencode", "open-code"]
        case .amp: ["amp", "amp-local"]
        case .kimi: ["kimi", "kimi-code"]
        case .qwen: ["qwen", "qwen-code"]
        case .kilo: ["kilo", "kilo-code", "kilocode"]
        default: [rawValue]
        }
    }

    /// Fragments of a script or executable path only this harness has.
    private var paths: [String] {
        switch self {
        case .claude: ["/@anthropic-ai/claude-code/"]
        case .pi: ["/pi-coding-agent/"]
        case .codex: ["/@openai/codex/"]
        case .gemini: ["/@google/gemini-cli/"]
        case .opencode: ["/opencode-ai/"]
        case .amp: ["/@sourcegraph/amp/"]
        case .copilot: ["/@github/copilot/", "/copilot/npm-loader.js"]
        case .qwen: ["/@qwen-code/qwen-code/"]
        case .crush: ["/@charmland/crush/"]
        case .vibe: ["/vibe/_bin/vibe-rs"]
        case .kilo: ["/@kilocode/cli/"]
        default: []
        }
    }

    /// The image the Rex screen draws for it (`RexHarnessMarks.xcassets`): the
    /// harness's own mark, else its provider's icon for one that publishes
    /// none. Nil for a harness with no mark that reads at a row's size.
    var mark: String? {
        switch self {
        case .claude: "rex-harness-claude-code"
        case .pi: "rex-harness-pi"
        case .antigravity: "rex-harness-antigravity"
        case .cursor: "rex-harness-cursor"
        case .herdr: "rex-harness-herdr"
        case .gemini: "rex-harness-gemini"
        case .opencode: "rex-harness-opencode"
        case .amp: "rex-harness-amp"
        case .droid: "rex-harness-droid"
        case .copilot: "rex-harness-copilot"
        case .qwen: "rex-harness-qwen-code"
        case .crush: "rex-harness-crush"
        case .codex: "rex-provider-openai"
        case .kimi: "rex-provider-kimi"
        case .grok: "rex-provider-xai"
        case .vibe: "rex-provider-mistral"
        case .aider, .goose, .kilo: nil
        }
    }

    /// The harness an already-normalized OSC 7501 `app` or executable basename
    /// names; nil for anything else.
    init?(appName: String) {
        guard !appName.isEmpty,
              let found = Self.allCases.first(where: { $0.names.contains(appName) }) else { return nil }
        self = found
    }

    /// The harness a name (`claude`, `/opt/homebrew/bin/pi`, `-zsh`) or a path
    /// names; nil for anything else, including a name that only contains one
    /// (`claudette`).
    init?(word: String?) {
        guard let word, !word.isEmpty else { return nil }
        var name = (word as NSString).lastPathComponent.lowercased()
        if name.hasPrefix("-") { name.removeFirst() }
        guard let found = Self.allCases.first(where: { harness in
            harness.names.contains(name) || harness.paths.contains { word.contains($0) }
        }) else { return nil }
        self = found
    }

    /// The harness among `processes`, the pane's foreground process first and
    /// then the programs above it, so a tool a harness runs in front of it
    /// (`vim` under `claude`) still shows the harness. Each process is matched
    /// by its script first (a `node` or `python` runs one), then by the path
    /// it was started through, its executable, `argv0`, and its name.
    init?(processes: [RexPaneProcess.Running]) {
        for process in processes {
            let words = [process.script, process.invokedPath, process.path, process.argv0, process.name]
            if let found = words.lazy.compactMap(Self.init(word:)).first {
                self = found
                return
            }
        }
        return nil
    }
}
