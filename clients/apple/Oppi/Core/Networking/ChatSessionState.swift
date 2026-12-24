import Foundation

struct ExtensionEditorTextUpdate: Equatable, Sendable {
    let sessionId: String
    let text: String
    let revision: Int
}

/// Observable state bag for per-connection chat UI concerns.
///
/// Extracted from `ServerConnection` to isolate view-model properties
/// (model/slash command caches, file suggestions, thinking level)
/// from transport and networking state. Views that only need these properties
/// observe `ChatSessionState` instead of the full `ServerConnection`.
///
/// Owned by `ServerConnection` as a `let` property. Server message handlers
/// write to it; views read from it via `@Environment(ChatSessionState.self)`.
@MainActor @Observable
final class ChatSessionState {

    // MARK: - Composer

    /// Extension-driven editor updates (`ctx.ui.setEditorText`) with revision
    /// tokens so repeated identical payloads still trigger view updates.
    var extensionEditorTextUpdate: ExtensionEditorTextUpdate?
    @ObservationIgnored private var extensionEditorTextRevision = 0

    // MARK: - Thinking level

    var thinkingLevel: ThinkingLevel = .medium

    // MARK: - Slash commands

    var slashCommands: [SlashCommand] = []
    var slashCommandsCacheKey: String?
    var slashCommandsRequestId: String?
    var slashCommandsTask: Task<Void, Never>?

    // MARK: - Model cache

    var cachedModels: [ModelInfo] = []
    /// The models the server uses for titles and suggestions, when they are set.
    var sideModels: [AISharingConsent.Recipient] = []
    var modelsCacheReady = false
    var modelPrefetchTask: Task<Void, Never>?

    // MARK: - File suggestions

    var fileSuggestions: [FileSuggestion] = []
    var fileSuggestionTask: Task<Void, Never>?
    /// Bumped on every keystroke / clear so a stale ranking never lands.
    @ObservationIgnored var fileSuggestionGeneration: UInt64 = 0
    /// Last `@file` query issued while `suggestionRanker` was nil. Replayed when a ranker is installed.
    @ObservationIgnored var pendingFileSuggestionQuery: String?

    // MARK: - Model Cache

    /// Refresh the model cache from the server.
    /// Called by views that need fresh model data (QuickSessionModel, the guided composer).
    func refreshModelCache(api: APIClient) async {
        do {
            apply(try await api.modelCatalog())
        } catch {
            // Non-fatal — keep stale cached data
        }
    }

    func apply(_ catalog: APIClient.ModelCatalog) {
        cachedModels = catalog.models
        sideModels = catalog.sideModels?.compactMap(\.recipient) ?? []
        modelsCacheReady = true
    }

    // MARK: - Lifecycle

    /// Cancel all in-flight background tasks.
    func cancelTasks() {
        slashCommandsTask?.cancel()
        slashCommandsTask = nil
        slashCommandsRequestId = nil
        slashCommandsCacheKey = nil
        fileSuggestionTask?.cancel()
        fileSuggestionTask = nil
        fileSuggestionGeneration &+= 1
        pendingFileSuggestionQuery = nil
        modelPrefetchTask?.cancel()
        modelPrefetchTask = nil
    }

    func stageExtensionEditorText(text: String, sessionId: String) {
        extensionEditorTextRevision &+= 1
        extensionEditorTextUpdate = ExtensionEditorTextUpdate(
            sessionId: sessionId,
            text: text,
            revision: extensionEditorTextRevision
        )
    }

    /// Reset all cached state (called on session disconnect).
    func resetSessionState() {
        cancelTasks()
        slashCommands = []
        fileSuggestions = []
        extensionEditorTextUpdate = nil
    }
}
