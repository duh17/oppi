import Foundation

/// Pure presentation text, token formatting, and control routing for the Context
/// inspector and its extension detail screen.
enum ContextInspectorPresentation {
    // MARK: - Tools and Paths

    static func sectionToolSummary(_ tools: [ContextToolSnapshot]) -> String? {
        guard !tools.isEmpty else { return nil }
        let inContext = tools.filter(\.inContext)
        return "\(inContext.count) · \(SessionFormatting.tokenCount(inContext.reduce(0) { $0 + $1.tokens }))"
    }

    static func groupTitle(_ group: ContextToolGroup) -> String {
        group.kind == .builtIn ? "Built-in" : group.name
    }

    static func groupDetail(_ group: ContextToolGroup) -> String {
        var parts: [String] = []
        if group.inContextCount > 0 { parts.append("\(group.inContextCount) in context") }
        if group.onDemandCount > 0 { parts.append("\(group.onDemandCount) on demand") }
        return parts.joined(separator: " · ")
    }

    static func toolCountDetail(_ tools: [ContextToolSnapshot]) -> String {
        let tokens = tools.reduce(0) { $0 + $1.tokens }
        let noun = tools.count == 1 ? "tool" : "tools"
        return "\(tools.count) \(noun) · \(SessionFormatting.tokenCount(tokens))"
    }

    /// Share of the context window, one decimal: what the legend's right column shows.
    static func percent(_ tokens: Int, of window: Int) -> String {
        guard window > 0 else { return "" }
        return String(format: "%.1f%%", Double(tokens) / Double(window) * 100)
    }

    /// Host paths under a home folder read as `~/…`.
    static func displayPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home" else { return path }
        return "~/" + parts.dropFirst(3).joined(separator: "/")
    }

    /// One line, and absolute or under `~/`: the paths a host-origin read resolves.
    static func isHostReadablePath(_ path: String) -> Bool {
        !path.contains(where: \.isNewline) && (path.hasPrefix("/") || path.hasPrefix("~/"))
    }

    static func cacheWasteDetail(_ waste: SessionCacheWasteSnapshot) -> String {
        let misses = waste.missCount == 1 ? "1 miss" : "\(waste.missCount) misses"
        let cost = waste.missedCost >= 0.0005
            ? ", about \(SessionFormatting.costString(waste.missedCost)) extra"
            : ""
        return "\(SessionFormatting.tokenCount(waste.missedTokens)) tokens across \(misses)\(cost)."
    }

    /// The `<skill>` entry the Skills list adds to the system prompt for one Skill.
    static func skillPromptTokens(_ skill: SessionResourceSnapshot) -> Int {
        let snippet = """
          <skill>
            <name>\(skill.name)</name>
            <description>\(skill.description ?? "")</description>
            <location>\(skill.path)</location>
          </skill>
        """
        return max(1, Int(ceil(Double(snippet.count) / 4.0)))
    }

    // MARK: - Prompt Sections

    /// The screen that turns a prompt section on or off, or changes it.
    enum PromptControl: Equatable {
        /// The saved Agent's page, whose switches chose what it gets.
        case agent(String)
        /// Pi's page: its system prompt and tools.
        case pi
        /// The plugin's row on the Extensions page, by extension name.
        case extensions(String)
        case skills
        case mcpServers
        case workspaceInstructions
        case promptTexts

        var title: String {
            switch self {
            case .agent: String(localized: "Agent")
            case .pi: String(localized: "Pi")
            case .extensions: String(localized: "Extensions")
            case .skills: String(localized: "Skills")
            case .mcpServers: String(localized: "MCP Servers")
            case .workspaceInstructions: String(localized: "Instructions")
            case .promptTexts: String(localized: "Prompt Texts")
            }
        }
    }

    /// Where a section is controlled. A session with a saved Agent got what the Agent
    /// chose, so its page holds those switches; the workspace's instructions and Oppi's
    /// own texts are the same for every session. An extension's edit and a provider's
    /// rows have no screen.
    static func promptControl(
        for section: ContextPromptSectionSnapshot,
        agentId: String?,
        hasWorkspace: Bool
    ) -> PromptControl? {
        switch section.sourceKind {
        case .workspace: return hasWorkspace ? .workspaceInstructions : nil
        case .oppi: return .promptTexts
        case .extensions, .provider: return nil
        default: break
        }
        if let agentId { return .agent(agentId) }
        switch section.sourceKind {
        case .pi: return .pi
        case .plugin: return section.sourceName.isEmpty ? nil : .extensions(section.sourceName)
        case .skills: return hasWorkspace ? .skills : nil
        case .mcp: return hasWorkspace ? .mcpServers : nil
        default: return nil
        }
    }

    /// A row's name: what the section is, in words where its kind says it, without repeating
    /// the panel section it is listed in; otherwise the part's own name (Oppi's texts), or the
    /// last part of its key.
    static func promptTitle(_ section: ContextPromptSectionSnapshot, hasPlaces: Bool = false) -> String {
        let key = section.key.split(separator: "/").last.map(String.init) ?? section.key
        return switch section.sourceKind {
        case .workspace:
            if hasPlaces { String(localized: "Project instructions") } else { String(localized: "Workspace instructions") }
        case .agents: String(localized: "Project context")
        case .skills: String(localized: "Skills list")
        case .mcp: String(localized: "Server list")
        case .extensions: String(localized: "Edited by extensions")
        case .oppi: section.sourceName.isEmpty ? key : section.sourceName
        case .pi, .plugin, .agent, .provider: key
        }
    }

    static func promptKindLabel(_ kind: ContextPromptSectionSnapshot.SourceKind, hasPlaces: Bool = false) -> String {
        switch kind {
        case .pi: String(localized: "Pi")
        case .oppi: String(localized: "Oppi")
        case .plugin: String(localized: "Plugin")
        case .mcp: String(localized: "MCP")
        case .skills: String(localized: "Skills")
        case .agents: String(localized: "AGENTS")
        case .agent: String(localized: "Agent")
        case .workspace:
            if hasPlaces { String(localized: "Project") } else { String(localized: "Workspace") }
        case .extensions: String(localized: "Extensions")
        case .provider: String(localized: "Provider")
        }
    }

    /// What else names the section, after its kind: the plugin or Agent that adds it, the source
    /// a provider reported for it, else its key in the prompt. Nil when that only repeats the
    /// row's name or kind. A provider row always shows the source it reported: it is what the
    /// extension called that part of the prompt, and a key that spells it differently is still
    /// worth both.
    static func promptDetail(_ section: ContextPromptSectionSnapshot, hasPlaces: Bool = false) -> String? {
        let title = promptTitle(section, hasPlaces: hasPlaces)
        let kind = promptKindLabel(section.sourceKind, hasPlaces: hasPlaces)
        let named: String? = switch section.sourceKind {
        case .plugin, .agent, .pi, .provider: section.sourceName.isEmpty ? nil : section.sourceName
        default: nil
        }
        let detail = named ?? section.key
        let others = section.sourceKind == .provider ? [kind] : [title, kind]
        return others.contains { $0.caseInsensitiveCompare(detail) == .orderedSame } ? nil : detail
    }

    /// What a session's prompt says when the extension that streams its provider rewrote it and
    /// reported no sections: named by the extension where it declared one, else by the provider.
    static func promptOverlayText(_ section: ContextPromptSectionSnapshot) -> String {
        String(localized: "Rewritten by \(section.sourceName), not reported")
    }

    /// A prompt text's size in tokens, from its characters as the server estimates the window
    /// card's split (`estimateTokensFromChars`), so every size in the panel shares the card's
    /// unit. An extensions' edit keeps its sign.
    static func promptTokens(_ chars: Int) -> Int {
        guard chars != 0 else { return 0 }
        let tokens = max(1, (chars.magnitude + 3) / 4)
        return chars > 0 ? Int(tokens) : -Int(tokens)
    }

    /// A section's size; an extensions' edit shows what it added or cut.
    static func promptSizeText(_ chars: Int, signed: Bool) -> String {
        let tokens = promptTokens(chars)
        let number = SessionFormatting.tokenCount(abs(tokens))
        guard signed else { return number }
        return tokens >= 0 ? "+\(number)" : "-\(number)"
    }

    /// The section count and their size, in the unit of every other section's summary.
    static func promptSummary(_ sections: [ContextPromptSectionSnapshot]) -> String? {
        let measured = sections.compactMap(\.chars)
        guard !measured.isEmpty else { return nil }
        let tokens = measured.reduce(0) { $0 + promptTokens($1) }
        return "\(measured.count) · \(SessionFormatting.tokenCount(tokens))"
    }
}
