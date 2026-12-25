import Foundation

enum AgentManagementRow: Equatable, Identifiable {
    case pi
    case saved(AgentDefinitionSummary)

    var id: String {
        switch self {
        case .pi: "pi"
        case .saved(let agent): "saved:\(agent.id)"
        }
    }

    var agentId: String? {
        guard case .saved(let agent) = self else { return nil }
        return agent.id
    }

    var name: String {
        switch self {
        case .pi: "Pi"
        case .saved(let agent): agent.name
        }
    }
}

enum AgentManagementPresentation {
    static let globalSystemPromptPath = "~/.pi/agent/SYSTEM.md"
    /// The same file as the server's `origin=pi` document names it: Pi-agent-relative.
    static let piSystemPromptFilePath = "SYSTEM.md"
    static let piIdentityAccessibilityLabel = "Pi"
    static let piDefaultPromptInUseLabel = "Pi default in use until SYSTEM.md exists"
    static let piStandardToolsSummary = "Pi standard"
    static let piToolsInheritFooter =
        "Uses Pi's standard built-in tools. Extension tools stay enabled."
    static let piToolsExactFooter =
        "Only the selected built-in tools are available. Extension tools stay enabled."
    static let agentToolsFollowSettingFooter =
        "Uses the tools the server's Pi Tools setting starts a session with, including optional tools like codemode when they are on there. Switch to Choose tools to set this Agent's own built-in and optional tools."
    static let agentToolsExactFooter =
        "These are the Pi tools this Agent's sessions start with; an MCP server it names can still turn codemode or tool_search on. A set without edit and write cannot change files, and then names the plugins and MCP servers it may use."
    static let agentToolsOptionalFooter =
        "Pi and its extensions register these tools off. Turning one on adds it to this Agent's tools. An MCP server can still turn codemode or tool_search on when its exposure needs it."
    static let piOptionalToolsFooter =
        "Pi and its extensions register these tools off; turning one on adds it to Pi's defaultTools. MCP servers can still turn on codemode or tool_search when their exposure needs it."

    /// `showsPi`: Pi's own settings have a page on this server.
    static func rows(savedAgents: [AgentDefinitionSummary], showsPi: Bool = true) -> [AgentManagementRow] {
        (showsPi ? [.pi] : []) + savedAgents.map(AgentManagementRow.saved)
    }

    static func piSystemPromptAccessibilityLabel(source: PiSystemPromptSnapshot.Source) -> String {
        source == .file ? "Read and comment on SYSTEM.md" : piDefaultPromptInUseLabel
    }

    static func piSystemPromptAccessibilityValue(source: PiSystemPromptSnapshot.Source) -> String? {
        source == .file ? nil : piDefaultPromptInUseLabel
    }

    struct PiToolsSaveCoordinator: Equatable {
        var persisted: [String]?
        private(set) var isSaving = false
        private var hasQueuedSave = false

        init(persisted: [String]? = nil) {
            self.persisted = persisted
        }

        private(set) var pendingDesired: [String]?

        /// Returns true when the caller should run the save loop.
        mutating func requestSave() -> Bool {
            if isSaving {
                hasQueuedSave = true
                return false
            }
            isSaving = true
            hasQueuedSave = false
            return true
        }

        /// Captures the latest leave-time payload, then requests the save loop.
        mutating func requestSave(desired next: [String]?) -> Bool {
            pendingDesired = next
            return requestSave()
        }

        /// Call after a write or unchanged skip. Returns true to continue with the latest desired value.
        mutating func finishAttempt(persisted next: [String]?) -> Bool {
            persisted = next
            if hasQueuedSave {
                hasQueuedSave = false
                return true
            }
            isSaving = false
            return false
        }

        mutating func fail() {
            hasQueuedSave = false
            isSaving = false
        }
    }

    enum PiToolsSavePayload: Equatable {
        /// Tools never loaded; do not PUT.
        case skip
        /// PUT this defaultTools value. `nil` writes JSON null (Pi defaults).
        case write([String]?)
    }

    /// PUT body for Pi Tools: the selection as it stands when a save is requested.
    /// `PiToolsEditor` requests a save only for a user selection change or when
    /// the Tools page closes, so no picker state is read here.
    static func piToolsSavePayload(
        hasLoadedTools: Bool,
        mode: AgentToolSelectionMode,
        selectedNames: Set<String>,
        optionalNames: Set<String>,
        builtInTools: [ServerToolSummary],
        optionalTools: [ServerToolSummary],
        isApplyingLoadedTools: Bool = false,
        namesChanged: Bool = false
    ) -> PiToolsSavePayload {
        guard hasLoadedTools else { return .skip }
        // GET/revert binding writes are not a user selection change.
        guard !isApplyingLoadedTools else { return .skip }
        // inherit→exact sets names then mode; names onChange must not PUT null.
        if namesChanged && mode == .inherit { return .skip }
        return .write(piDefaultTools(
            mode: mode,
            selectedNames: selectedNames,
            optionalNames: optionalNames,
            builtInTools: builtInTools,
            optionalTools: optionalTools
        ))
    }

    struct PiToolsSelection: Equatable {
        let mode: AgentToolSelectionMode
        let builtInNames: Set<String>
        /// Turned-on tools that Pi extensions register off, such as `codemode`.
        let optionalNames: Set<String>
    }

    /// Reads Pi's `defaultTools` the way Pi resolves it: plain names replace the standard
    /// tools, then `+name` / `-name` apply in order. A modifier-only list that leaves the
    /// built-ins standard, like Pi's documented `["+codemode"]`, stays on Pi defaults.
    static func piToolsSelection(
        defaultTools: [String]?,
        builtInTools: [ServerToolSummary],
        optionalTools: [ServerToolSummary]
    ) -> PiToolsSelection {
        let standard = builtInTools.filter { $0.defaultEnabled == true }.map(\.name)
        guard let defaultTools else {
            return PiToolsSelection(mode: .inherit, builtInNames: Set(standard), optionalNames: [])
        }
        let plain = defaultTools.filter { !isPiToolModifier($0) }
        let modifiesStandard = plain.isEmpty && !defaultTools.isEmpty
        var resolved = modifiesStandard ? standard : plain
        for entry in defaultTools where isPiToolModifier(entry) {
            let name = String(entry.dropFirst())
            if entry.hasPrefix("+") {
                if !name.isEmpty, !resolved.contains(name) { resolved.append(name) }
            } else if let index = resolved.firstIndex(of: name) {
                resolved.remove(at: index)
            }
        }
        let resolvedSet = Set(resolved)
        let builtInNames = resolvedSet.intersection(builtInTools.map(\.name))
        return PiToolsSelection(
            mode: modifiesStandard && builtInNames == Set(standard) ? .inherit : .exact,
            builtInNames: builtInNames,
            optionalNames: resolvedSet.intersection(optionalTools.map(\.name))
        )
    }

    /// `defaultTools` for a Pi Tools selection. On Pi defaults, optional tools are written as
    /// `+name` so the standard built-ins keep following Pi.
    static func piDefaultTools(
        mode: AgentToolSelectionMode,
        selectedNames: Set<String>,
        optionalNames: Set<String>,
        builtInTools: [ServerToolSummary],
        optionalTools: [ServerToolSummary]
    ) -> [String]? {
        let optional = optionalTools.map(\.name).filter { optionalNames.contains($0) }
        guard mode == .exact else {
            return optional.isEmpty ? nil : optional.map { "+\($0)" }
        }
        return piExactToolNames(selectedNames: selectedNames, builtInTools: builtInTools) + optional
    }

    private static func isPiToolModifier(_ entry: String) -> Bool {
        entry.hasPrefix("+") || entry.hasPrefix("-")
    }

    /// Skip replacing the in-memory selection while a write is in flight or the picker is open.
    /// PUT failure still reverts visible selection, including while the picker is presented.
    static func shouldApplyLoadedPiTools(
        hasLoadedTools: Bool,
        isSaving: Bool,
        pickerIsPresented: Bool,
        isRevertingAfterFailure: Bool = false
    ) -> Bool {
        if isRevertingAfterFailure { return true }
        return !hasLoadedTools || (!isSaving && !pickerIsPresented)
    }

    static func piToolsSummary(defaultTools: [String]?) -> String {
        guard let defaultTools else { return piStandardToolsSummary }
        if defaultTools.isEmpty { return "None" }
        if defaultTools.allSatisfy(isPiToolModifier) {
            return ([piStandardToolsSummary] + defaultTools).joined(separator: " ")
        }
        return defaultTools.joined(separator: ", ")
    }

    static func piExactToolNames(
        selectedNames: Set<String>,
        builtInTools: [ServerToolSummary]
    ) -> [String] {
        builtInTools.map(\.name).filter { selectedNames.contains($0) }
    }

    /// An Agent's own Pi tools, in the order the tools page lists them: Pi's built-in tools, the
    /// ones extensions register off, then any name the catalog does not know (a server that has
    /// since changed, or a tool a newer Pi has) so a save never drops a choice it cannot show.
    static func toolNames(
        selected: Set<String>,
        builtInTools: [ServerToolSummary],
        optionalTools: [ServerToolSummary]
    ) -> [String] {
        let listed = (builtInTools + optionalTools).map(\.name)
        let known = Set(listed)
        let chosen = listed.filter { selected.contains($0) }
        let unlisted = selected.filter { !known.contains($0) }.sorted()
        return chosen + unlisted
    }

    /// An Agent's tools row: what following the setting means, or how many tools it names.
    static func agentToolsSummary(tools: [String]?) -> String {
        guard let tools else { return piStandardToolsSummary }
        if tools.isEmpty { return "None" }
        if tools.count <= 3 { return tools.joined(separator: ", ") }
        return "\(tools.count) tools"
    }
}
