import Foundation

/// Observes `ServerConnection.workspaceFilesChangedNotification` for one paired
/// server workspace/worktree and fires a debounced callback on the main actor.
@MainActor
final class SandboxWebWorkspaceChangeWatcher {
    static let defaultDebounceInterval: Duration = .milliseconds(300)

    private let debounceInterval: Duration
    private let onChanged: @MainActor () async -> Void

    private var target: (serverId: String?, workspaceId: String, worktreeId: String)?
    private var observer: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?

    init(
        debounceInterval: Duration = defaultDebounceInterval,
        onChanged: @escaping @MainActor () async -> Void
    ) {
        self.debounceInterval = debounceInterval
        self.onChanged = onChanged
    }

    isolated deinit {
        stop()
    }

    func start(serverId: String?, workspaceId: String, worktreeId: String?) {
        target = (serverId, workspaceId, worktreeId ?? WorkspaceWorktree.mainId)
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: ServerConnection.workspaceFilesChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let serverId = notification.userInfo?["serverId"] as? String
            let workspaceId = notification.userInfo?["workspaceId"] as? String
            let worktreeId = notification.userInfo?["worktreeId"] as? String
            MainActor.assumeIsolated {
                self?.handle(serverId: serverId, workspaceId: workspaceId, worktreeId: worktreeId)
            }
        }
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        target = nil
    }

    func cancelPending() {
        debounceTask?.cancel()
        debounceTask = nil
    }

    private func handle(serverId: String?, workspaceId: String?, worktreeId: String?) {
        guard let target,
              let workspaceId,
              workspaceId == target.workspaceId
        else { return }

        if let serverId,
           let targetServerId = target.serverId,
           serverId != targetServerId {
            return
        }

        let notifWorktree = worktreeId ?? WorkspaceWorktree.mainId
        guard notifWorktree == target.worktreeId else { return }

        let debounce = debounceInterval
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.onChanged()
        }
    }
}

extension FileViewerViewController {
    enum TextRevalidationResult {
        case handled
        case needsFullReload
    }

    /// Single draft-aware read/compare/reload path shared by re-show and paired-server
    /// change notifications. Ordered by `textReadGeneration` so an older slow read can
    /// never overwrite newer HTML.
    func revalidateLoadedText(
        api: APIClient,
        path requestedPath: String
    ) async throws -> TextRevalidationResult {
        textReadGeneration &+= 1
        let generation = textReadGeneration
        let read: ReaderRead?
        do {
            read = try await readText(api: api, path: requestedPath)
        } catch {
            guard generation == textReadGeneration else { return .handled }
            throw error
        }
        guard let read,
              generation == textReadGeneration,
              isCurrentFile(requestedPath),
              !isEditingText,
              loadedTextPath == requestedPath,
              let shownText = shownTextContent
        else {
            return .handled
        }
        guard case .bytes(let data, let editedText, let resolvedHostPath) = read,
              let updatedText = readerText(data: data, editedText: editedText, path: requestedPath)
        else {
            return .needsFullReload
        }
        let source = fileAccess.source
        if updatedText == shownText {
            shownItem = source
            nextVersion = nil
            return .handled
        }
        if let resolvedHostPath {
            loadedHostFilePath = resolvedHostPath
        }
        if reloadHostedHTMLInPlace(updatedText) {
            shownItem = source
            return .handled
        }
        if source.isItem, let reader {
            guard await waitUntilUnused(), generation == textReadGeneration, isCurrentFile(requestedPath) else { return .handled }
            shownItem = source
            coverReplacement()
            reader.update(content: fullScreenContent(text: updatedText), from: shownText, to: updatedText)
            syncTextInPlace(updatedText)
            return .handled
        }
        return .needsFullReload
    }

    func refreshHostedHTML() async {
        let requestedPath = currentFilePath
        guard isOnScreen, !isEditingText, configuration.revision == nil,
              reader?.isShowingHostedHTML == true,
              loadedTextPath == requestedPath, shownTextContent != nil,
              let api = refreshAPIClient
        else { return }
        _ = try? await revalidateLoadedText(api: api, path: requestedPath)
    }

    func reloadHostedHTMLInPlace(_ text: String) -> Bool {
        guard !isEditingText, let reader, reader.reloadHostedHTMLInPlace(text) else { return false }
        syncTextInPlace(text)
        return true
    }
}
