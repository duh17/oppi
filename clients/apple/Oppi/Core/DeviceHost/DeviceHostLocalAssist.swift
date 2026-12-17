import Foundation

/// The two built-in plugin slots the device host fills itself, with Apple's on-device model, where
/// a server runs the `composer-suggestions` and `auto-name` plugins.
enum DeviceHostBuiltInPlugin: String, CaseIterable, Codable, Sendable {
    case composerSuggestions = "composer-suggestions"
    case autoName = "auto-name"

    var summary: String {
        switch self {
        case .composerSuggestions:
            String(localized: "After each reply, Apple's on-device model suggests up to three short next messages, shown above the empty composer; a tap fills the composer and never sends.")
        case .autoName:
            String(localized: "Names an unnamed session from its first message, on this device.")
        }
    }
}

/// The device host's on-device helper: its model, which built-ins are on, and the side calls in
/// flight. Both built-ins start off and stay off until the person turns them on in Extensions;
/// the choice persists in `Application Support/Oppi/DeviceHost/built-in-plugins.json`.
struct DeviceHostLocalAssist: Sendable {
    /// Ids a build does not know (a newer build's plugin) are kept out, never a reason to drop
    /// the rest.
    private struct SettingsFile: Codable {
        var enabled: [String]
    }

    let backend: any LocalAssistBackend
    let settingsURL: URL
    private(set) var enabled: Set<DeviceHostBuiltInPlugin>
    /// Sessions a title was tried for, claimed before the first await so two first prompts make
    /// one title call (the server plugin's `tried`).
    private var titleClaims: Set<String> = []
    private var titleTasks: [String: Task<Void, Never>] = [:]
    private var suggestionTasks: [String: Task<Void, Never>] = [:]

    init(backend: any LocalAssistBackend, settingsURL: URL) {
        self.backend = backend
        self.settingsURL = settingsURL
        let file = (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(SettingsFile.self, from: $0) }
        enabled = Set((file?.enabled ?? []).compactMap(DeviceHostBuiltInPlugin.init(rawValue:)))
    }

    // MARK: - Side calls in flight

    /// Claims `sessionId`'s one title attempt; false when it was claimed before.
    mutating func claimTitle(sessionId: String) -> Bool {
        titleClaims.insert(sessionId).inserted
    }

    /// Gives back a claim whose prompt failed, so the next first prompt may title.
    mutating func releaseTitle(sessionId: String) {
        titleClaims.remove(sessionId)
    }

    mutating func trackTitle(_ task: Task<Void, Never>, sessionId: String) {
        titleTasks[sessionId] = task
    }

    /// Tracks the session's suggestion call, cancelling the one before: only the newest turn's
    /// can show.
    mutating func trackSuggestions(_ task: Task<Void, Never>, sessionId: String) {
        suggestionTasks.updateValue(task, forKey: sessionId)?.cancel()
    }

    mutating func cancelSuggestions(sessionId: String) {
        suggestionTasks.removeValue(forKey: sessionId)?.cancel()
    }

    /// A deleted session: its calls stop and its claim goes.
    mutating func forget(sessionId: String) {
        titleTasks.removeValue(forKey: sessionId)?.cancel()
        cancelSuggestions(sessionId: sessionId)
        titleClaims.remove(sessionId)
    }

    /// The host stops: every call stops.
    mutating func cancelAll() {
        for task in titleTasks.values { task.cancel() }
        for task in suggestionTasks.values { task.cancel() }
        titleTasks = [:]
        suggestionTasks = [:]
    }

    /// Whether `plugin` is on and the model can run now. Never a cloud fallback: unavailable is off.
    func runs(_ plugin: DeviceHostBuiltInPlugin) -> Bool {
        enabled.contains(plugin) && backend.availability.isReady
    }

    /// Switches `plugin`; switching one off stops its calls in flight.
    mutating func setEnabled(_ plugin: DeviceHostBuiltInPlugin, _ on: Bool) throws {
        var next = enabled
        if on { next.insert(plugin) } else { next.remove(plugin) }
        let file = SettingsFile(enabled: DeviceHostBuiltInPlugin.allCases.filter(next.contains).map(\.rawValue))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(file).write(to: settingsURL, options: .atomic)
        enabled = next
        guard !on else { return }
        switch plugin {
        case .autoName:
            for task in titleTasks.values { task.cancel() }
            titleTasks = [:]
        case .composerSuggestions:
            for task in suggestionTasks.values { task.cancel() }
            suggestionTasks = [:]
        }
    }

    /// The plugin's Extensions row, shaped like a server's built-in plugin row. While the model is
    /// unavailable the row says why.
    func row(_ plugin: DeviceHostBuiltInPlugin) -> ServerExtensionSummary {
        let on = enabled.contains(plugin)
        return ServerExtensionSummary(
            id: plugin.rawValue,
            name: plugin.rawValue,
            description: plugin.summary,
            kind: .builtIn,
            provenance: ServerResourceProvenance(kind: .builtIn, label: "Oppi"),
            path: nil,
            state: on ? .on : .off,
            loadError: nil,
            warnings: backend.availability.unavailableReason.map { [$0.displayText] } ?? [],
            isRemovable: false,
            kinds: [.plugin],
            source: .builtIn,
            plugin: ServerPluginSummary(
                extensionName: plugin.rawValue,
                required: false,
                enabled: on,
                runtimes: [],
                tools: [],
                hooks: [],
                sections: [],
                wraps: [],
                tasks: [],
                loadError: nil,
                kept: false
            ),
            agentSelectable: false,
            agentSelectableForDurable: false
        )
    }

    /// When a run's end gets suggestions: mirrors the plugin's `afterRun`. A subagent's run, a run
    /// while a dialog waits on the person, and a turn that did not end in a reply get none.
    static func suggestionTurn(
        entries: [ConversationEntryView],
        isSubagent: Bool,
        hasPendingDialog: Bool
    ) -> ComposerSuggestionTurn? {
        guard !isSubagent, !hasPendingDialog else { return nil }
        return ComposerSuggestionTurn.read(entries)
    }
}
