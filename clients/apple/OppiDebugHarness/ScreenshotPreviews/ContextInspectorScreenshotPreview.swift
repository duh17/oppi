#if DEBUG
import UIKit

/// `SCREENSHOT_SCREEN=context-inspector`: the Context panel over a session whose provider an
/// extension streams itself, so the prompt it sends is not the one Pi built.
/// `SCREENSHOT_CONTEXT_PROMPT` picks what that extension said:
///
/// - `reported` (default): the sections it sent, laid out in tiers — OMP's base prompt, the
///   AGENTS files, the Agent's text, the Skills, the platform additions, the runtime facts.
/// - `not-reported`: Pi's replayed sections, and one line saying the extension that streams the
///   provider rewrote the prompt without reporting it.
///
/// The sizes are shaped like the ones a long Anthropic session reports, so the panel reads the way
/// it does in use. `SCREENSHOT_COLOR_SCHEME=dark` draws it as the owner's theme does.
final class ContextInspectorPreviewController: PreviewRootController {
    init(root: AppRootEnvironment) {
        let state = ProcessInfo.processInfo.environment["SCREENSHOT_CONTEXT_PROMPT"] ?? "reported"
        let fixture = Self.fixture(state == "reported" ? .reported : .notReported)
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: PreviewHost.screenStack(root: root) {
                ContextInspectorViewController(
                    session: { fixture.session },
                    workspace: { nil },
                    connection: ServerConnection(),
                    reviewCommentSelectionScope: nil,
                    loadSessionStats: { fixture.stats },
                    loadPromptSection: { key in fixture.texts[key] ?? "No text for \(key)" },
                    reloadSession: { .reloaded },
                    onClose: {}
                )
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    enum PromptState { case reported, notReported }

    /// The panel group a reported row is filed under.
    typealias PromptGroup = ContextPromptSectionSnapshot.Group

    /// One row of the fixture's prompt: its key, the source the extension named, where the panel
    /// files it, and the text it shows (a seed repeated to `chars`, so a size is a real measure).
    struct Row {
        let key: String
        let source: String
        let group: PromptGroup?
        let chars: Int
        let seed: String
    }

    struct Fixture {
        let session: Session
        let stats: SessionStatsSnapshot
        /// What each reported row's text reads as, by key.
        let texts: [String: String]
    }

    /// A durable Anthropic session as the owner's bridge sends it: Pi's prompt replaced by OMP's
    /// base prompt, the user, project and Agent text after it, then the Skills and platform
    /// additions, then the runtime facts. Every size here is the panel's own measure of the text
    /// below it, so the card and the rows agree the way they do in use.
    static func fixture(_ state: PromptState) -> Fixture {
        // What the bridge reports: each row filed under the group that adds that part of the
        // prompt, so the panel lists a section once, where its source is.
        let reported: [Row] = [
            Row(key: "omp-base", source: "OMP base", group: .base, chars: 18_240, seed: "You are Claude Code, Anthropic's official CLI for Claude. "),
            Row(key: "agents", source: "AGENTS", group: .agents, chars: 8_913, seed: "## Working Style\n\n- Be direct and tactful.\n- Expect voice dictation.\n"),
            Row(key: "instructions", source: "Agent text", group: .base, chars: 2_464, seed: "Always answer with the shortest correct change, and name the file you touched. "),
            Row(key: "skills", source: "Skills", group: .skills, chars: 11_986, seed: "<skill>\n  <name>release-notes</name>\n  <description>Write release notes.</description>\n</skill>\n"),
            Row(key: "platform", source: "Platform", group: .oppi, chars: 7_420, seed: "Oppi renders Markdown on a phone: keep tables narrow, and link every path. "),
            Row(key: "runtime", source: "Runtime facts", group: .base, chars: 486, seed: "Working directory: /Users/me/workspace/oppi\n"),
        ]
        // What Pi built, replayed: the same parts under Pi's own sections.
        let piRows: [Row] = [
            Row(key: "internal-urls", source: "oppi.file-tools", group: nil, chars: 1_032, seed: "Oppi's schemes for `read`: agent, history, proc, stream. "),
            Row(key: "background-jobs", source: "background-jobs", group: nil, chars: 2_964, seed: "Long work runs as a background job the session can check. "),
            Row(key: "oppi_append/output-guide", source: "Mobile Output Guide", group: nil, chars: 7_568, seed: "Keep answers short on a phone, and lead with the outcome. "),
            Row(key: "project_context", source: "AGENTS", group: nil, chars: 8_913, seed: "## Working Style\n\n- Be direct and tactful.\n"),
            Row(key: "skills", source: "Skills", group: nil, chars: 11_986, seed: "<skill>\n  <name>release-notes</name>\n</skill>\n"),
            Row(key: "codemode", source: "codemode", group: nil, chars: 21_720, seed: "Tool calls run as code, so one script can call several in order. "),
            Row(key: "notebook", source: "notebook", group: nil, chars: 43_012, seed: "Read the notebook index before writing a daily entry. "),
            Row(key: "instructions", source: "Pi", group: nil, chars: 9_856, seed: "You are a coding assistant running inside pi. "),
        ]
        let rows = state == .reported ? reported : piRows
        let texts = Dictionary(uniqueKeysWithValues: rows.map {
            ($0.key, Self.padded($0.seed, to: $0.chars))
        })
        let sections = rows.map {
            ContextPromptSectionSnapshot(
                key: $0.key, chars: texts[$0.key]?.count, group: $0.group,
                sourceKind: state == .reported ? .provider : Self.kind($0.source),
                sourceName: $0.source
            )
        }
        let providerLine = ContextPromptSectionSnapshot(
            key: "provider-overlay", chars: nil, sourceKind: .provider,
            // What the panel says when the extension that streams the provider reports nothing.
            sourceName: "Anthropic (Trenchcoat)"
        )
        // The card's split: the whole prompt (its AGENTS files and Skills list included), then the
        // conversation's messages. Both totals are the panel's own measure of the rows above.
        let promptTokens = sections.reduce(0) { $0 + ContextInspectorViewController.promptTokens($1.chars ?? 0) }
        let agentsTokens = 2_229
        let skillsTokens = 2_997
        let contextTokens = promptTokens + 43_400
        return Fixture(
            session: Session(
                id: "ctx-preview",
                workspaceId: "ws-preview",
                workspaceName: "oppi",
                name: "Tier the Anthropic prompt",
                status: .ready,
                createdAt: Date(timeIntervalSince1970: 1_780_000_000),
                lastActivity: Date(timeIntervalSince1970: 1_780_000_600),
                model: "anthropic/claude-opus-5.5",
                messageCount: 14,
                tokens: TokenUsage(input: 92_400, output: 8_100, cacheRead: 210_000, cacheWrite: 31_000),
                cost: 1.42,
                contextTokens: contextTokens,
                contextWindow: 200_000,
                firstMessage: nil,
                lastMessage: nil,
                thinkingLevel: "high",
                engine: .durable
            ),
            stats: SessionStatsSnapshot(
                tokens: SessionTokenStats(input: 92_400, output: 8_100, cacheRead: 210_000, cacheWrite: 31_000, total: 341_500),
                cost: 1.42,
                cacheWaste: SessionCacheWasteSnapshot(missedTokens: 21_400, missedCost: 0.11, missCount: 2),
                modelBreakdown: [
                    SessionModelUsageSnapshot(provider: "anthropic", model: "claude-opus-5.5", tokens: 341_500, cost: 1.42),
                ],
                contextComposition: SessionContextCompositionSnapshot(
                    piSystemPromptChars: promptTokens * 4, piSystemPromptTokens: promptTokens,
                    agentsChars: 8_913, agentsTokens: agentsTokens,
                    agentsFiles: [ContextFileTokenSnapshot(path: "/Users/me/.codex/AGENTS.md", chars: 8_913, tokens: agentsTokens)],
                    skillsListingChars: 11_986, skillsListingTokens: skillsTokens,
                    tools: [
                        ContextToolSnapshot(name: "read", tokens: 160, inContext: true, sourceKind: .builtIn, sourceName: "", sourcePath: nil),
                        ContextToolSnapshot(name: "codemode", tokens: 150, inContext: true, sourceKind: .piExtension, sourceName: "codemode", sourcePath: nil),
                        ContextToolSnapshot(name: "mcp__docs__search", tokens: 400, inContext: false, sourceKind: .mcp, sourceName: "docs", sourcePath: nil),
                    ],
                    compactionReserveTokens: 16_384,
                    promptSections: state == .reported ? sections : sections + [providerLine]
                ),
                loadedResources: SessionLoadedResourcesSnapshot(
                    skills: [SessionResourceSnapshot(name: "release-notes", description: "Write release notes.", path: "/Users/me/.pi/agent/skills/release-notes")],
                    extensions: [
                        SessionResourceSnapshot(name: "codemode", description: nil, path: ""),
                        SessionResourceSnapshot(name: "notebook", description: nil, path: ""),
                    ]
                )
            ),
            texts: texts
        )
    }

    /// `seed` repeated to `chars`: a fixture's text as long as the size it stands for.
    private static func padded(_ seed: String, to chars: Int) -> String {
        var text = ""
        while text.count < chars { text += seed }
        return String(text.prefix(chars))
    }

    /// Turn a fixture source into the kind the panel lists it under.
    private static func kind(_ source: String) -> ContextPromptSectionSnapshot.SourceKind {
        switch source {
        case "AGENTS": .agents
        case "Skills": .skills
        case "codemode": .pi
        case "Pi": .pi
        case "Mobile Output Guide": .oppi
        default: .plugin
        }
    }
}
#endif
