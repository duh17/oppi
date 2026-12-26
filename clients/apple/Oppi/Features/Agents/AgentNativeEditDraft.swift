import Foundation
import Observation

/// Whether a value follows the server's default or is an exact list.
enum AgentSelectionMode: String, CaseIterable {
    case inherit
    case exact
}

/// One row of an Agent's capability page: a plugin, an MCP server, a server's tool,
/// or a Skill. `name` is what the definition stores.
struct AgentCapabilityChoice: Identifiable, Equatable {
    let name: String
    let title: String
    let subtitle: String?
    /// A row that cannot be chosen (a plugin whose last load failed).
    var isAvailable = true
    /// The row opens a page of its own (an MCP server and its tools).
    var opensPage = false
    var status: String?

    var id: String { name }
}

/// What Edit Agent edits: the draft Save sends and Cancel drops. The screen and
/// the capability pages it pushes read and change this one observable model, so a
/// change on a pushed page shows on the editor.
@MainActor @Observable
final class AgentNativeEditDraft {
    /// The scope an Agent's MCP servers live in: `capabilities.mcp` names servers from
    /// `mcp.json`, which the global scope holds. A project's own servers are named the
    /// same way, and one this scope does not list keeps its row so it can be turned off.
    static let mcpScopeId = "global"

    let agent: StoredAgentDefinition
    let connection: ServerConnection
    /// The server the Agent is saved on, for the pages' scope sentences.
    let serverName: String

    var name: String
    var description: String
    var usesCustomInstructions: Bool
    var instructionMode: AgentInstructionMode
    var instructionText: String
    var model: String
    var thinkingLevel: ThinkingLevel?
    /// Models a session switches to, in order, after a quota failure. Shown and sent
    /// only where the server keeps them (`ServerConnection.editsAgentFallbackModels`).
    var fallbackModels: [String]
    /// The Agent's chat style, saved on its definition; nil follows
    /// Settings → Chat → Style.
    var chatStyle: AgentChatStyle?

    /// The Pi tools this Agent's sessions start with, as Pi's `defaultTools` names them.
    /// `toolsAll` follows the server's Pi Tools setting; otherwise `selectedTools` is that set,
    /// whichever row of the tools page named each one.
    var toolsAll: Bool
    var selectedTools: Set<String>
    /// The order the server stored the tools in, so a page that has not loaded its catalog yet
    /// shows them as saved instead of resorting them under the reader.
    private let storedOrder: [String]
    /// The catalog the tools page shows: Pi's built-in tools and the ones extensions register off.
    var builtInTools: [ServerToolSummary] = []
    var optionalTools: [ServerToolSummary] = []
    var canAsk: Bool
    var canNotify: Bool
    var canDelegate: Bool
    /// The plugins and MCP servers the Agent names; it reaches no other (a bare Agent is plain Pi).
    var selectedPlugins: Set<String>
    /// A server's tools: `.all`, or the exact names. A server with no tools is not reached,
    /// so it has no entry here.
    var mcpSelection: [String: AgentMcpTools]
    /// Skills by name (a Skill's folder). Omitted follows Pi discovery.
    var skillsAll: Bool
    var selectedSkills: Set<String>
    var contextFiles: Bool
    var sessionHistory: Bool

    var workspaceConstraintMode: AgentSelectionMode
    var selectedAllowedWorkspaceIds: Set<String>
    var requiredRuntime: WorkspaceRuntime?
    var requiredEngine: SessionEngine?

    /// One MCP server as this editor lists it, with the workspace whose `.pi/mcp.json` names it
    /// (nil for the global scope). A project server is still an Agent's to choose, and a row that
    /// pretended otherwise would invite deleting a server the Agent needs.
    struct ListedMcpServer: Identifiable {
        let server: McpServerSummary
        let workspaceName: String?

        var id: String { server.name }
        var name: String { server.name }
    }

    /// Every MCP server this server configures: the global scope's and each workspace's own,
    /// loaded with the editor's catalogs.
    var mcpServers: [ListedMcpServer] = []
    var isLoadingMcpServers = false
    var mcpCatalogError: String?
    var isLoadingResources = false
    var isSaving = false
    var error: String?
    /// Only where the server names the fields itself (`ServerConnection.hasAgentEditor`).
    var host: AgentHostFields?

    init(agent: StoredAgentDefinition, connection: ServerConnection, serverName: String) {
        self.agent = agent
        self.connection = connection
        self.serverName = serverName
        let definition = agent.definition
        let capabilities = definition.capabilities
        let context = definition.context
        let defaults = definition.sessionDefaults
        name = definition.name
        description = definition.description ?? ""
        usesCustomInstructions = definition.instructions != nil
        instructionMode = definition.instructions?.mode ?? .append
        instructionText = definition.instructions?.text ?? ""
        model = defaults?.model ?? ""
        thinkingLevel = defaults?.thinkingLevel
        fallbackModels = defaults?.fallbackModels ?? []
        chatStyle = definition.chatStyle
        toolsAll = capabilities?.tools == nil
        selectedTools = Set(capabilities?.tools ?? [])
        storedOrder = capabilities?.tools ?? []
        canAsk = capabilities?.canAsk ?? false
        canNotify = capabilities?.canNotify ?? false
        canDelegate = capabilities?.canDelegate ?? false
        selectedPlugins = Set(capabilities?.plugins ?? [])
        mcpSelection = capabilities?.mcp ?? [:]
        skillsAll = context?.skills == nil
        selectedSkills = Set(context?.skills ?? [])
        contextFiles = context?.readsContextFiles ?? true
        sessionHistory = context?.readsSessionHistory ?? false
        workspaceConstraintMode = definition.launchConstraints?.allowedWorkspaceIds == nil ? .inherit : .exact
        selectedAllowedWorkspaceIds = Set(definition.launchConstraints?.allowedWorkspaceIds ?? [])
        requiredRuntime = definition.launchConstraints?.requiredRuntime
        requiredEngine = definition.launchConstraints?.requiredEngine
        guard connection.hasAgentEditor else { return }
        usesCustomInstructions = true
        thinkingLevel = thinkingLevel ?? .medium
        host = AgentHostFields(
            agentId: agent.id.isEmpty ? nil : agent.id, mayStart: Set(definition.mayStart ?? []),
            startedAs: definition.startedAs ?? .session
        )
        let opened = hostValues
        host?.opened = opened
    }

    // MARK: Validation

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!usesCustomInstructions
                || !instructionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && (host == nil ? canSaveLaunchConstraints : canSaveHostFields)
            && !isSaving
    }

    private var canSaveLaunchConstraints: Bool {
        guard workspaceConstraintMode == .exact else { return true }
        guard !selectedAllowedWorkspaceIds.isEmpty else { return false }
        return workspaces.contains { workspace in
            selectedAllowedWorkspaceIds.contains(workspace.id)
                && (requiredRuntime.map { $0 == (workspace.runtime ?? .host) } ?? true)
        }
    }

    // MARK: Capabilities

    /// Choosing a set starts from the tools Pi itself starts a session with, as the Pi Tools page
    /// does.
    func setToolsMode(_ mode: AgentToolSelectionMode) {
        if mode == .inherit {
            toolsAll = true
            return
        }
        if toolsAll {
            selectedTools = defaultToolNames
        }
        toolsAll = false
    }

    /// Pi's standard four tools (`DEFAULT_TOOL_NAMES` in Pi), used when switching to an exact set
    /// before the server's tool catalog has loaded so the set never starts empty and wipes plugins
    /// and MCP.
    static let fallbackDefaultToolNames: Set<String> = ["read", "bash", "edit", "write"]

    /// The tools Pi itself starts a session with (`defaultEnabled`), the set the page begins from.
    var defaultToolNames: Set<String> {
        let listed = Set(builtInTools.filter { $0.defaultEnabled == true }.map(\.name))
        return listed.isEmpty ? Self.fallbackDefaultToolNames : listed
    }

    /// The whole set at once, as the page's Select All, Select None, and its rows write it.
    func selectTools(_ names: Set<String>) {
        selectedTools = names
    }

    /// The set as a save sends it: in the tools page's own order, so a name the catalog cannot
    /// show keeps its place at the end instead of being dropped. Before the catalog loads it is
    /// the stored order, the same list without a flicker.
    var resolvedToolNames: [String] {
        guard builtInTools.isEmpty && optionalTools.isEmpty else {
            return AgentManagementPresentation.toolNames(
                selected: selectedTools,
                builtInTools: builtInTools,
                optionalTools: optionalTools
            )
        }
        let stored = storedOrder.filter { selectedTools.contains($0) }
        let known = Set(stored)
        return stored + selectedTools.filter { !known.contains($0) }.sorted()
    }

    func selectPlugin(_ name: String, _ selected: Bool) {
        if selected { selectedPlugins.insert(name) } else { selectedPlugins.remove(name) }
    }

    /// The plugins only a durable Agent may name, by the name a session selects: an owner plugin
    /// with no classic entry, unless a row every engine runs has its name.
    private var durableOnlyPluginNames: Set<String> {
        Set(availablePlugins.filter { $0.agentSelectableForDurable == true }.map { pluginName($0) })
    }

    /// Whether this edit left Durable, so the plugins only durable runs are dropped: the plugin
    /// list may arrive after the engine was chosen.
    private var leftDurable = false

    /// Sets the engine this Agent requires. Leaving Durable drops the plugins only durable can
    /// run: a classic session cannot load them, and a launch that names one fails.
    func setRequiredEngine(_ engine: SessionEngine?) {
        requiredEngine = engine
        leftDurable = engine != .durable
        dropDurableOnlyPlugins()
    }

    private func dropDurableOnlyPlugins() {
        guard leftDurable else { return }
        selectedPlugins.subtract(durableOnlyPluginNames)
    }

    func selectMcpServer(_ name: String, _ selected: Bool) {
        mcpSelection[name] = selected ? mcpSelection[name] ?? .all : nil
    }

    /// A server's tools, when it is reached at all; nil when it has no entry.
    func mcpTools(_ server: String) -> AgentMcpTools? { mcpSelection[server] }

    func setMcpTools(_ server: String, _ tools: AgentMcpTools) {
        // The server refuses a tool list with no names; a server with no tools is not reached.
        mcpSelection[server] = tools == .tools([]) ? nil : tools
    }

    func setSkillsAll(_ all: Bool) {
        skillsAll = all
        if !all { selectedSkills = [] }
    }

    func selectSkill(_ name: String, _ selected: Bool) {
        if selected { selectedSkills.insert(name) } else { selectedSkills.remove(name) }
    }

    var resolvedCapabilities: AgentCapabilities {
        AgentCapabilities(
            tools: toolsAll ? nil : resolvedToolNames,
            ask: canAsk,
            notify: canNotify,
            subagent: canDelegate,
            plugins: selectedPlugins.sorted(),
            mcp: Dictionary(uniqueKeysWithValues: mcpSelection.keys.sorted().map {
                ($0, mcpSelection[$0] ?? .all)
            })
        )
    }

    var resolvedContext: AgentContext {
        AgentContext(
            skills: skillsAll ? nil : selectedSkills.sorted(),
            contextFiles: contextFiles,
            sessionHistory: sessionHistory
        )
    }

    // MARK: Catalogs

    var workspaces: [Workspace] { connection.workspaceStore.workspaces }

    var availableSkills: [ServerSkillSummary] {
        guard let serverId = connection.currentServerId else { return [] }
        return connection.serverResourceStore.skills(forServer: serverId)
    }

    /// The plugins an Agent may name, in name order: the server marks them (`agentSelectable`,
    /// or `agentSelectableForDurable` for a plugin with no classic entry), so the core, a
    /// toggle's package, or a built-in with no tool is never offered, and a name the server does
    /// not offer shows as "Not on this server" instead. A row without a plugin summary is still a
    /// plugin (the live `secret` row is one): its tools are what it contributes. A plugin is
    /// selected by the name its installed extension has, which is the name a session selects it
    /// by, so one name is one row: the built-in's, when the owner's Pi package links Oppi's own
    /// (`background-jobs`) and an older server marks both.
    var availablePlugins: [ServerExtensionSummary] {
        guard let serverId = connection.currentServerId else { return [] }
        var byName: [String: ServerExtensionSummary] = [:]
        for plugin in connection.serverResourceStore.extensions(forServer: serverId)
        where plugin.agentSelectable == true || plugin.agentSelectableForDurable == true {
            let name = pluginName(plugin)
            if let kept = byName[name] {
                // A built-in wins over the owner's link of it, and of two owner rows, one every
                // engine can name wins over a durable-only one of the same name.
                if kept.isBuiltIn { continue }
                if !plugin.isBuiltIn, kept.agentSelectable == true || plugin.agentSelectable != true {
                    continue
                }
            }
            byName[name] = plugin
        }
        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The tools a plugin row offers, whether or not its plugin summary is attached.
    private func pluginTools(_ plugin: ServerExtensionSummary) -> [String] {
        plugin.plugin?.tools ?? plugin.contributedTools ?? []
    }

    private func pluginName(_ plugin: ServerExtensionSummary) -> String {
        plugin.plugin?.extensionName ?? plugin.name
    }

    var pluginChoices: [AgentCapabilityChoice] {
        var choices = availablePlugins.map { plugin in
            let tools = pluginTools(plugin)
            // A plugin with no classic entry is listed on every Agent and says why it cannot be
            // chosen yet: naming it in a classic session would fail the launch. A server that runs
            // no classic sessions starts every Agent durable, so there it is always choosable.
            let durableOnly = plugin.agentSelectableForDurable == true && requiredEngine != .durable
                && connection.classicSessionsAvailable
            return AgentCapabilityChoice(
                name: pluginName(plugin),
                title: plugin.name,
                subtitle: tools.isEmpty
                    ? nil
                    : tools.prefix(3).joined(separator: ", ") + (tools.count > 3 ? ", …" : ""),
                isAvailable: plugin.state != .error && !durableOnly,
                status: durableOnly
                    ? "Needs the Durable engine"
                    : (plugin.state == .error ? (plugin.loadError ?? "Cannot load") : nil)
            )
        }
        choices += unlisted(selectedPlugins, listed: choices.map(\.name)) { name in
            AgentCapabilityChoice(name: name, title: name, subtitle: nil, isAvailable: false,
                                  status: "Not on this server")
        }
        return choices
    }

    /// A server's tools as chosen here: none, all of them, or some of them.
    private func mcpToolsSummary(_ listed: ListedMcpServer) -> String {
        let tools = listed.server.tools.count
        let summary: String
        switch mcpSelection[listed.name] {
        case .all: summary = String(localized: "All tools")
        case .tools(let names): summary = "\(names.count) of \(tools) tools"
        case .none: summary = "\(tools) tools"
        }
        guard let workspaceName = listed.workspaceName else { return summary }
        return "\(summary) \u{00B7} \(workspaceName) project"
    }

    var mcpServerChoices: [AgentCapabilityChoice] {
        var choices = mcpServers.map { listed in
            AgentCapabilityChoice(
                name: listed.name,
                title: listed.name,
                subtitle: mcpToolsSummary(listed),
                isAvailable: true,
                opensPage: true,
                status: listed.server.enabled
                    ? (listed.server.error == nil ? nil : listed.server.error)
                    : "Off on this server"
            )
        }
        // Until every workspace has answered, a chosen project server may still be on its way.
        let unlistedStatus = isLoadingMcpServers
            ? String(localized: "Looking in workspaces…")
            : "Not on this server"
        choices += unlisted(mcpSelection.keys, listed: choices.map(\.name)) { name in
            AgentCapabilityChoice(name: name, title: name, subtitle: nil, isAvailable: false,
                                  opensPage: true, status: unlistedStatus)
        }
        return choices
    }

    /// One MCP server's tools: what its last listing reported, and any saved name it
    /// no longer reports so it can be turned off.
    func mcpToolChoices(_ server: String) -> [AgentCapabilityChoice] {
        let listed = mcpServers.first { $0.name == server }?.server.tools ?? []
        var choices = listed.map { name in
            AgentCapabilityChoice(name: name, title: name, subtitle: nil)
        }
        let saved = mcpSelection[server]?.toolNames ?? []
        choices += unlisted(saved, listed: listed) { name in
            AgentCapabilityChoice(name: name, title: name, subtitle: nil, isAvailable: false,
                                  status: "Not on this server")
        }
        return choices
    }

    var skillChoices: [AgentCapabilityChoice] {
        var choices = availableSkills.map { skill in
            AgentCapabilityChoice(
                name: skill.name,
                title: skill.name,
                subtitle: skill.description,
                isAvailable: skill.state != .error,
                status: skill.state == .error ? (skill.loadError ?? "Cannot load") : nil
            )
        }
        choices += unlisted(selectedSkills, listed: choices.map(\.name)) { name in
            AgentCapabilityChoice(name: name, title: name, subtitle: nil, isAvailable: false,
                                  status: "Not on this server")
        }
        return choices
    }

    /// Chosen names the catalog no longer lists, in name order: each keeps a row so a
    /// stale choice can be turned off.
    private func unlisted(
        _ selected: some Sequence<String>,
        listed: [String],
        make: (String) -> AgentCapabilityChoice
    ) -> [AgentCapabilityChoice] {
        let known = Set(listed)
        return Set(selected).filter { !known.contains($0) }.sorted().map(make)
    }

    // MARK: Summaries

    var modelDisplayName: String {
        guard let model = model.managementNilIfBlank else { return host == nil ? "Server default" : String(localized: "Choose…") }
        return SessionFormatting.shortModelName(model) ?? model
    }

    var pluginsSummary: String { selectionSummary(all: false, selected: selectedPlugins.count) }
    var mcpSummary: String { selectionSummary(all: false, selected: mcpSelection.count) }
    var skillsSummary: String { selectionSummary(all: skillsAll, selected: selectedSkills.count) }

    private func selectionSummary(all: Bool, selected: Int) -> String {
        if all { return String(localized: "All") }
        return selected == 0 ? String(localized: "None") : "\(selected) selected"
    }

    var skillCatalogState: AgentResourceCatalogState {
        // A refusal on a cold launch commits no route, so no server is current yet.
        if connection.devicePairing == .rejected { return .unpaired(serverName: connection.unpairedServerName) }
        guard let serverId = connection.currentServerId else { return .unavailable }
        let store = connection.serverResourceStore
        let sync = store.syncState(for: .skills, serverId: serverId)
        return AgentResourceCatalogState.resolve(
            hasLoaded: store.hasLoadedSkills(forServer: serverId),
            isSyncing: isLoadingResources || sync.isSyncing,
            lastSyncFailed: sync.lastSyncFailed,
            hasRows: !availableSkills.isEmpty
        )
    }

    var pluginCatalogState: AgentResourceCatalogState {
        if connection.devicePairing == .rejected { return .unpaired(serverName: connection.unpairedServerName) }
        guard let serverId = connection.currentServerId else { return .unavailable }
        let store = connection.serverResourceStore
        let sync = store.syncState(for: .extensions, serverId: serverId)
        return AgentResourceCatalogState.resolve(
            hasLoaded: store.hasLoadedExtensions(forServer: serverId),
            isSyncing: isLoadingResources || sync.isSyncing,
            lastSyncFailed: sync.lastSyncFailed,
            hasRows: !availablePlugins.isEmpty
        )
    }

    /// The page's status row, only while it has no server to list: the list shows as soon as the
    /// global scope answers, and project servers join it as their workspaces do.
    var mcpCatalogStatus: String? {
        guard mcpServers.isEmpty else { return nil }
        if isLoadingMcpServers { return String(localized: "Loading MCP servers…") }
        guard mcpCatalogError != nil else { return nil }
        return String(localized: "Could not load this server's MCP servers.")
    }

    // MARK: Loading

    /// The tools page's catalog: Pi's built-in tools and the ones extensions register off. The Pi
    /// Tools page reads the same list from the same call, and it is not part of the resource store.
    func refreshTools(apiClient: APIClient?) async {
        guard let apiClient else { return }
        do {
            let catalog = try await apiClient.listServerExtensions(plugins: false)
            builtInTools = catalog.builtInTools
            optionalTools = catalog.optionalTools ?? []
        } catch {
            // The rows it already has stay: the page says the catalog is unavailable, and a save
            // keeps the names it cannot list (`AgentManagementPresentation.toolNames`).
        }
    }

    func refreshResources(apiClient: APIClient?) async {
        guard let apiClient, let serverId = connection.currentServerId else { return }
        isLoadingResources = true
        defer { isLoadingResources = false }
        await connection.serverResourceStore.load(serverId: serverId, api: apiClient)
        dropDurableOnlyPlugins()
    }

    func refreshMcpServers(apiClient: APIClient?) async {
        guard let apiClient else { return }
        isLoadingMcpServers = true
        defer { isLoadingMcpServers = false }
        var listed: [ListedMcpServer] = []
        var failure: String?
        // The global scope, then each workspace's own `.pi/mcp.json`: a project server an Agent
        // names is a server it may reach, so the picker lists it too. Each listing is Pi's live
        // probe of that scope (a second or more each, one after another so the host starts one
        // set of MCP servers at a time), so the page shows each scope's servers as it answers
        // rather than after the last workspace.
        let scopes: [(id: String, workspaceName: String?)] = [Self.mcpScopeId].map { ($0, nil) }
            + workspaces.map { ($0.id, $0.name) }
        for scope in scopes {
            do {
                let response = try await apiClient.listMcpServers(scopeId: scope.id)
                let servers = response.scope.servers.map {
                    ListedMcpServer(server: $0, workspaceName: scope.workspaceName)
                }
                listed += servers
                if !servers.isEmpty { mcpServers = Self.oneChoicePerName(listed) }
            } catch {
                failure = error.localizedDescription
            }
        }
        // The rows it already has stay: a saved server is still turned off from here.
        mcpCatalogError = failure
    }

    /// One server configured in several scopes is one choice: the first listing (global) keeps
    /// its tool list, and a project one labels it.
    private static func oneChoicePerName(_ listed: [ListedMcpServer]) -> [ListedMcpServer] {
        var byName: [String: ListedMcpServer] = [:]
        for entry in listed where byName[entry.name] == nil { byName[entry.name] = entry }
        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Saving

    /// Sends the definition, chat style included. Nil when the save failed;
    /// `error` says why.
    func save(apiClient: APIClient?) async -> StoredAgentDefinition? {
        guard let apiClient else {
            error = "Server is offline"
            return nil
        }
        isSaving = true
        defer { isSaving = false }
        error = nil
        if host != nil { return await saveHostFields(apiClient) }
        dropDurableOnlyPlugins()

        do {
            let updated = try await apiClient.updateAgentNative(
                agentId: agent.id,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                description: description.managementNilIfBlank,
                instructions: usesCustomInstructions
                    ? AgentInstructions(mode: instructionMode, text: instructionText)
                    : nil,
                capabilities: resolvedCapabilities,
                context: resolvedContext,
                model: model.managementNilIfBlank,
                thinkingLevel: thinkingLevel,
                fallbackModels: connection.editsAgentFallbackModels ? fallbackModels : nil,
                chatStyle: chatStyle,
                previouslyHadChatStyle: agent.definition.chatStyle != nil,
                launchConstraints: resolvedLaunchConstraints,
                previouslyHadLaunchConstraints: agent.definition.launchConstraints != nil,
                // The version this form opened: a prompt edited in the editor
                // meanwhile is a conflict, not a silent overwrite.
                expectedVersion: agent.version
            )
            if let serverId = connection.currentServerId {
                // The saved definition is the server's answer: an open chat of this
                // Agent follows it without another read.
                AgentChatStyleDirectory.remember(updated, serverId: serverId)
            }
            return updated
        } catch {
            self.error = RecordVersionConflict.message(for: error) ?? error.localizedDescription
            return nil
        }
    }

    private var resolvedLaunchConstraints: AgentLaunchConstraints? {
        let constraints = AgentLaunchConstraints(
            allowedWorkspaceIds: workspaceConstraintMode == .inherit ? nil : selectedAllowedWorkspaceIds.sorted(),
            requiredRuntime: requiredRuntime,
            requiredEngine: requiredEngine
        )
        return constraints.isEmpty ? nil : constraints
    }
}
