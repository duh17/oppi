import UIKit

/// What Edit Agent and New Agent edit where the server names the fields itself (`capabilities.agentEditor`): beside the
/// draft's own ones the tools by the server's names, whom the Agent may start, and what it is when another starts it.
struct AgentHostFields {
    /// Nil: a new one.
    let agentId: String?
    /// One new Agent for each form, however often Save is tapped.
    let key = UUID().uuidString
    var tools: [AgentEditorOptions.Tool] = []
    /// The other Agents of this person.
    var others: [AgentDefinitionSummary] = []
    var mayStart: Set<String>
    var startedAs: AgentStartedAs
    /// Who changed it since it was opened, in the server's words: the next Save is written over that.
    var newer: String?
    /// What it was when it was opened: Save sends only what differs.
    var opened: [String: JSONValue] = [:]
}

extension AgentNativeEditDraft {
    /// The fields as the server takes them.
    var hostValues: [String: JSONValue] {
        guard let host else { return [:] }
        func list(_ all: some Sequence<String>) -> JSONValue { .array(all.sorted().map(JSONValue.string)) }
        var defaults: [String: JSONValue] = ["thinkingLevel": .string((thinkingLevel ?? .medium).rawValue)]
        if !model.isEmpty { defaults["model"] = .string(model) }
        return [
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
            "description": .string(description),
            "instructions": .object(["mode": .string("append"), "text": .string(instructionText)]),
            "sessionDefaults": .object(defaults),
            "capabilities": .object(["tools": toolsAll ? .null : list(selectedTools)]),
            "launchConstraints": .object(["allowedWorkspaceIds": workspaceConstraintMode == .inherit ? .null : list(selectedAllowedWorkspaceIds)]),
            "chatStyle": chatStyle.map { .string($0.rawValue) } ?? .null,
            "mayStart": list(toolsAll ? host.mayStart : []),
            "startedAs": .string((toolsAll ? .session : host.startedAs).rawValue),
        ]
    }

    var canSaveHostFields: Bool {
        !model.isEmpty && !instructionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (workspaceConstraintMode == .inherit || !selectedAllowedWorkspaceIds.isEmpty)
    }

    func loadHostOptions(apiClient: APIClient?) async {
        guard let apiClient, let agentId = host.map(\.agentId) else { return }
        async let options = apiClient.agentEditorOptions()
        async let agents = apiClient.listAgents()
        do {
            let (tools, all) = try await (options.tools, agents)
            host?.tools = tools
            host?.others = all.filter { $0.mayEdit == true && $0.id != agentId }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    /// Nil when it was not saved: `error`, or `host.newer`, says why.
    func saveHostFields(_ apiClient: APIClient) async -> StoredAgentDefinition? {
        guard let host else { return nil }
        let values = hostValues
        do {
            let saved: StoredAgentDefinition
            if let agentId = host.agentId {
                saved = try await apiClient.changeAgent(
                    agentId, values.filter { host.opened[$0.key] != $0.value },
                    expectedVersion: host.newer == nil ? agent.version : nil
                )
            } else {
                saved = try await apiClient.makeAgent(values, key: host.key, anyway: host.newer != nil)
            }
            if let serverId = connection.currentServerId { AgentChatStyleDirectory.remember(saved, serverId: serverId) }
            return saved
        } catch {
            if RecordVersionConflict.isVersionConflict(error) {
                self.host?.newer = error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
            return nil
        }
    }

    // MARK: Pages

    var hostToolsSummary: String {
        if toolsAll { return String(localized: "Every tool") }
        return selectedTools.isEmpty ? String(localized: "None") : "\(selectedTools.count)"
    }

    /// A chosen one that isn't there now keeps its row, so it can be turned off.
    private func choices(_ all: [AgentCapabilityChoice], chosen: Set<String>) -> [AgentCapabilityChoice] {
        let known = Set(all.map(\.name))
        return all + chosen.subtracting(known).sorted().map {
            AgentCapabilityChoice(name: $0, title: $0, subtitle: nil, isAvailable: false, status: String(localized: "Not here now"))
        }
    }

    func hostToolsPage() -> UIViewController {
        AgentCapabilitySelectionViewController(
            page: { [self] in
                AgentCapabilityPage(
                    title: String(localized: "Tools"), key: "hostTool", allKey: "hostToolAll",
                    allTitle: String(localized: "Every Tool of Its Project"), allIsOn: toolsAll,
                    listFooter: String(localized: "An Agent with a list of its own can't start others."),
                    emptyMessage: String(localized: "No Tools"),
                    choices: choices((host?.tools ?? []).map { .init(name: $0.id, title: $0.name, subtitle: nil) }, chosen: selectedTools),
                    isChosen: { self.selectedTools.contains($0) }
                )
            },
            setAll: { [self] in setToolsMode($0 ? .inherit : .exact) },
            setChosen: { [self] name, chosen in
                if chosen { selectedTools.insert(name) } else { selectedTools.remove(name) }
            }
        )
    }

    func hostPlacesPage() -> UIViewController {
        AgentCapabilitySelectionViewController(
            page: { [self] in
                AgentCapabilityPage(
                    title: String(localized: "Works In"), key: "hostPlace", allKey: "hostPlaceAll",
                    allTitle: String(localized: "Every Project"), allIsOn: workspaceConstraintMode == .inherit,
                    listFooter: String(localized: "“Every Project” leaves out those closed to other projects' agents; choose such a one here."),
                    emptyMessage: String(localized: "No Projects"),
                    choices: choices(workspaces.map { .init(name: $0.id, title: $0.name, subtitle: nil) }, chosen: selectedAllowedWorkspaceIds),
                    isChosen: { self.selectedAllowedWorkspaceIds.contains($0) }
                )
            },
            setAll: { [self] in workspaceConstraintMode = $0 ? .inherit : .exact },
            setChosen: { [self] id, chosen in
                if chosen { selectedAllowedWorkspaceIds.insert(id) } else { selectedAllowedWorkspaceIds.remove(id) }
            }
        )
    }

    func hostMayStartPage() -> UIViewController {
        AgentCapabilitySelectionViewController(
            page: { [self] in
                AgentCapabilityPage(
                    title: String(localized: "May Start"), key: "hostMayStart",
                    listFooter: String(localized: "It starts them by name, and hears how each ended."),
                    emptyMessage: String(localized: "No Other Agents"),
                    choices: (host?.others ?? []).map { .init(name: $0.id, title: $0.name, subtitle: $0.description) },
                    isChosen: { self.host?.mayStart.contains($0) == true }
                )
            },
            setAll: nil,
            setChosen: { [self] id, chosen in
                if chosen { host?.mayStart.insert(id) } else { host?.mayStart.remove(id) }
            }
        )
    }
}

extension StoredAgentDefinition {
    /// What New Agent begins with; `like`: with what that one has.
    static func new(like other: Self? = nil) -> Self {
        var definition = other?.definition ?? AgentDefinition(name: "")
        definition.icon = .defaultValue
        if other != nil { definition.name += " 2" }
        return Self(
            id: "", name: definition.name, icon: .defaultValue, description: definition.description, status: .active,
            version: 0, definition: definition, createdAt: .now, updatedAt: .now
        )
    }
}

extension AgentNativeEditViewController {
    /// Opens Edit Agent, or New Agent for one without an id, over `presenter`.
    static func present(
        _ agent: StoredAgentDefinition, from presenter: UIViewController, root: AppRootEnvironment,
        onSaved: @escaping (StoredAgentDefinition) -> Void
    ) {
        let connection = root.windowConnectionOrStandIn
        Router.present(
            AgentNativeEditViewController(
                agent: agent, apiClient: connection.apiClient, connection: connection, serverName: root.windowServerName, onSaved: onSaved
            ),
            presentation: .fullScreen.inNavigation(), from: presenter, theme: root.themeStore
        )
    }
}

extension IconPickerViewController.Source {
    /// The picture of an Agent on a server that keeps only pictures. An Emoji is drawn as one.
    @MainActor
    static func agentPicture(_ agent: StoredAgentDefinition, on connection: ServerConnection, saved: @escaping () -> Void) -> Self {
        let upload: (Data) async throws -> String = { [weak connection] picture in
            guard let client = connection?.apiClient else { throw IconPickerViewController.offlineError }
            return try await client.setAgentPicture(agent.id, picture)
        }
        return Self(
            purpose: .agentPicture, savedValue: agent.icon, assetCache: connection.iconAssetCache,
            uploadAsset: { picture, _ in try await upload(picture) },
            commit: { icon in
                // A picture's upload has set it.
                if case .emoji(let emoji) = icon { _ = try await upload(drawing(emoji)) }
                saved()
            }
        )
    }

    @MainActor
    private static func drawing(_ emoji: String) -> Data {
        let side: CGFloat = 256
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { _ in
            let text = NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: side * 0.7)])
            let size = text.size()
            text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
        }
    }
}
