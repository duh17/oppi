import Foundation

enum SessionContextCompositionKind: String, Sendable, Equatable, CaseIterable {
    /// The prompt except its AGENTS files and Skills list.
    case systemPrompt
    case agentsFiles
    case skills
    case messages
    case tools
    case mcpTools
    case compactionReserve
}

struct SessionContextCompositionSegment: Identifiable, Equatable, Sendable {
    let kind: SessionContextCompositionKind
    let label: String
    let tokens: Int
    /// A short line under the label when the label alone leaves what the part holds open; nil when
    /// it does not.
    var detail: String?

    var id: String { kind.rawValue }
}

/// Splits the context window the way a request fills it, top to bottom: the system
/// prompt (with its AGENTS files and Skills list), the messages, the tool
/// declarations, and the space auto-compaction keeps free.
///
/// The provider-reported total anchors the split. The server estimates the prompt and
/// tool sizes from their text; messages are what remains, so the parts never add up to
/// more than the total.
enum SessionContextCompositionProjection {
    static func segments(
        totalContextTokens: Int,
        contextWindow: Int?,
        composition: SessionContextCompositionSnapshot
    ) -> [SessionContextCompositionSegment] {
        guard totalContextTokens > 0 else { return [] }

        let systemTotal = min(max(composition.piSystemPromptTokens, 0), totalContextTokens)
        let agents = min(max(composition.agentsTokens, 0), systemTotal)
        let skills = min(max(composition.skillsListingTokens, 0), systemTotal - agents)
        let systemPrompt = systemTotal - agents - skills

        let declared = composition.tools.filter(\.inContext)
        let declaredMcp = declared.filter { $0.sourceKind == .mcp }
        let declaredOther = declared.filter { $0.sourceKind != .mcp }
        let afterPrompt = totalContextTokens - systemTotal
        let tools = min(declaredOther.reduce(0) { $0 + max($1.tokens, 0) }, afterPrompt)
        let mcpTools = min(declaredMcp.reduce(0) { $0 + max($1.tokens, 0) }, afterPrompt - tools)
        let messages = afterPrompt - tools - mcpTools

        let reserve: Int
        if let reserveTokens = composition.compactionReserveTokens, let contextWindow, contextWindow > 0 {
            reserve = min(max(reserveTokens, 0), max(contextWindow - totalContextTokens, 0))
        } else {
            reserve = 0
        }

        let candidates: [SessionContextCompositionSegment] = [
            // Less than the Context panel's Whole prompt by the two parts listed beside it, and
            // more than its Base prompt section: it also counts Oppi's additions and the text
            // tools, MCP servers, and extensions add.
            SessionContextCompositionSegment(
                kind: .systemPrompt,
                label: "System prompt",
                tokens: systemPrompt,
                detail: "Without AGENTS files and Skills"
            ),
            SessionContextCompositionSegment(
                kind: .agentsFiles,
                label: "AGENTS files (\(composition.agentsFiles.count))",
                tokens: agents
            ),
            SessionContextCompositionSegment(kind: .skills, label: "Skills", tokens: skills),
            SessionContextCompositionSegment(kind: .messages, label: "Messages", tokens: messages),
            SessionContextCompositionSegment(kind: .tools, label: "Tools (\(declaredOther.count))", tokens: tools),
            SessionContextCompositionSegment(kind: .mcpTools, label: "MCP tools (\(declaredMcp.count))", tokens: mcpTools),
            SessionContextCompositionSegment(kind: .compactionReserve, label: "Compaction reserve", tokens: reserve),
        ]
        return candidates.filter { $0.tokens > 0 }
    }
}

/// The tools of one source: Pi's built-ins, one extension, or one MCP server.
struct ContextToolGroup: Identifiable, Equatable, Sendable {
    let kind: ContextToolSnapshot.SourceKind
    let name: String
    let path: String?
    /// In-context tools first, then on-demand ones; each by size, largest first.
    let tools: [ContextToolSnapshot]

    var id: String { "\(kind.rawValue)\u{0}\(path ?? name)" }
    var inContextCount: Int { tools.count(where: \.inContext) }
    var onDemandCount: Int { tools.count(where: { !$0.inContext }) }
    var inContextTokens: Int { tools.reduce(0) { $0 + ($1.inContext ? $1.tokens : 0) } }
    var onDemandTokens: Int { tools.reduce(0) { $0 + ($1.inContext ? 0 : $1.tokens) } }

    /// Groups by source: built-ins first, then extensions, then MCP servers, each by name.
    static func groups(_ tools: [ContextToolSnapshot]) -> [ContextToolGroup] {
        let bySource = Dictionary(grouping: tools) { tool in
            SourceKey(kind: tool.sourceKind, name: tool.sourceName, path: tool.sourcePath)
        }
        return bySource.map { key, tools in
            ContextToolGroup(
                kind: key.kind,
                name: key.name,
                path: key.path,
                tools: tools.sorted { lhs, rhs in
                    if lhs.inContext != rhs.inContext { return lhs.inContext }
                    if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                    return lhs.name < rhs.name
                }
            )
        }
        .sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return order(lhs.kind) < order(rhs.kind) }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private struct SourceKey: Hashable {
        let kind: ContextToolSnapshot.SourceKind
        let name: String
        let path: String?
    }

    private static func order(_ kind: ContextToolSnapshot.SourceKind) -> Int {
        switch kind {
        case .builtIn: 0
        case .piExtension: 1
        case .mcp: 2
        }
    }
}

/// Where the Context panel lists each section of the system prompt: with what adds it. Only the
/// server's source kind and source name place a section, never its key or a plugin's own name.
/// Each part keeps prompt order; a key the server repeats is placed once.
struct ContextPromptPlacement: Equatable, Sendable {
    /// The base prompt: what Pi, the person, their Agent, or the provider wrote. Pi's own
    /// sections, the Agent's prompt, the workspace instructions, a provider's base group, and the
    /// row that says it rewrote the prompt without reporting. Its other reported rows go to their
    /// own group, as `group` says.
    var basePrompt: [ContextPromptSectionSnapshot] = []
    /// Oppi's own texts.
    var oppiAdditions: [ContextPromptSectionSnapshot] = []
    var agentsFiles: [ContextPromptSectionSnapshot] = []
    var skills: [ContextPromptSectionSnapshot] = []
    var mcpServers: [ContextPromptSectionSnapshot] = []
    /// A tool source's guidance, by `ContextToolGroup.id`: a Pi section that names the extension
    /// whose tools it explains (codemode). Pi's own sections name no source.
    var toolGroups: [String: [ContextPromptSectionSnapshot]] = [:]
    /// A plugin's sections, by the `SessionResourceSnapshot.id` of the extension that adds them.
    var extensionRows: [String: [ContextPromptSectionSnapshot]] = [:]
    /// The Extensions section's own rows: what extensions' edits changed, and a plugin whose
    /// extension the session does not list.
    var extensions: [ContextPromptSectionSnapshot] = []
    /// The sections whose texts, joined as Pi joins a prompt's sections, are the whole prompt the
    /// model gets. A provider that reports the prompt it sends reports all of it, so its rows are
    /// the only ones then; a classic session's `extensions` section already holds that whole
    /// prompt with the extensions' edits. A provider row with no size has no text to read.
    var wholePrompt: [String] = []

    init() {}

    init(
        _ sections: [ContextPromptSectionSnapshot],
        toolGroups groups: [ContextToolGroup],
        extensions loaded: [SessionResourceSnapshot]
    ) {
        var seen = Set<String>()
        let sections = sections.filter { seen.insert($0.key).inserted }
        for section in sections {
            let named = !section.sourceName.isEmpty
            // A provider's reported row goes where the panel lists that part of the prompt, so the
            // AGENTS files, Skills, Oppi additions and Extensions groups hold what was sent rather
            // than Pi's sections beside it.
            if let group = section.group {
                switch group {
                case .agents: agentsFiles.append(section)
                case .skills: skills.append(section)
                case .oppi: oppiAdditions.append(section)
                case .extensions: extensions.append(section)
                case .base: basePrompt.append(section)
                }
                continue
            }
            switch section.sourceKind {
            case .oppi: oppiAdditions.append(section)
            case .agents: agentsFiles.append(section)
            case .skills: skills.append(section)
            case .mcp: mcpServers.append(section)
            case .extensions: extensions.append(section)
            case .plugin:
                if named, let owner = loaded.first(where: { $0.name == section.sourceName }) {
                    extensionRows[owner.id, default: []].append(section)
                } else {
                    extensions.append(section)
                }
            case .pi:
                if named, let group = groups.first(where: { $0.kind == .piExtension && $0.name == section.sourceName }) {
                    toolGroups[group.id, default: []].append(section)
                } else {
                    basePrompt.append(section)
                }
            case .agent, .workspace, .provider: basePrompt.append(section)
            }
        }
        let reported = sections.filter { $0.sourceKind == .provider && $0.chars != nil }
        wholePrompt = if !reported.isEmpty {
            reported.map(\.key)
        } else if let edited = sections.last(where: { $0.sourceKind == .extensions }) {
            [edited.key]
        } else {
            sections.filter { $0.sourceKind != .provider }.map(\.key)
        }
    }
}
