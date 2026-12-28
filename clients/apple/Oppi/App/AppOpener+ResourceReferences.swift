import Foundation
import UIKit

// Resource, session-file, and file-link opens. The resolution rules are the
// ones the timeline and extension surfaces always used; the owner adds App
// Lock, launch, and server readiness before any of it runs.

/// A `[[link]]` that matched more than one resource; the user picks one.
struct PendingResourceReferenceChoice {
    let reference: ResourceReference
    let matches: [ResourceReferenceMatch]
}

/// A `file://` link inside a workspace, resolved when it opens.
struct FileLinkPayload: Equatable, Sendable {
    let workspaceID: String
    let filePath: String
    let originalURL: URL
}

/// Resolves a `file://` payload to the workspace (and server) that owns it.
enum FileLinkOpenPolicy {
    enum Kind: Equatable {
        case workspaceFile
        case hostFile
    }

    struct ResolvedLink: Equatable {
        let serverId: String
        let kind: Kind
        let path: String

        var relativePath: String { path }

        var fileName: String {
            (path as NSString).lastPathComponent
        }
    }

    static func resolve(
        payload: FileLinkPayload,
        workspacesByServer: [String: [Workspace]]
    ) -> ResolvedLink? {
        for (serverId, workspaces) in workspacesByServer {
            guard let workspace = workspaces.first(where: { $0.id == payload.workspaceID }) else {
                continue
            }
            if let relativePath = payload.filePath.workspaceRelativePath(hostMount: workspace.hostMount) {
                return ResolvedLink(
                    serverId: serverId,
                    kind: .workspaceFile,
                    path: relativePath
                )
            }
            return ResolvedLink(
                serverId: serverId,
                kind: .hostFile,
                path: payload.filePath
            )
        }
        return nil
    }
}

extension AppOpener {
    // MARK: - Root prompts

    /// The user picked one of several `[[link]]` matches.
    func startOpeningResourceReferenceMatch(_ match: ResourceReferenceMatch) {
        guard let reference = pendingResourceReferenceChoice?.reference else { return }
        pendingResourceReferenceChoice = nil
        generation &+= 1
        let generation = generation
        currentTask?.cancel()
        currentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.openResourceReferenceMatch(
                match,
                reference: reference,
                generation: generation
            )
            // An unreachable choice parks like an unreachable single match:
            // the next foreground resolves the link again.
            self.finish(.resourceReference(reference), outcome: outcome, generation: generation)
        }
    }

    func cancelResourceReferenceRequest() {
        // A newer open already ended this choice; a late Cancel from its
        // sheet must not cancel that open.
        guard pendingResourceReferenceChoice != nil else { return }
        generation &+= 1
        currentTask?.cancel()
        currentTask = nil
        pendingResourceReferenceChoice = nil
    }

    // MARK: - Session files

    nonisolated static func sessionFileTarget(
        for reference: ResourceReference
    ) -> WorkspaceLinkedFileNavTarget? {
        guard let serverID = reference.sourceServerID,
              let workspaceID = reference.workspaceID,
              let sessionID = reference.sourceSessionID,
              let path = reference.fileCandidatePath,
              !serverID.isEmpty,
              !workspaceID.isEmpty,
              !sessionID.isEmpty,
              !path.isEmpty else {
            return nil
        }
        return .sessionFile(
            serverId: serverID,
            workspaceId: workspaceID,
            sessionId: sessionID,
            path: path,
            lineAnchor: reference.lineAnchor,
            headingAnchor: reference.headingAnchor,
            sourceSessionId: sessionID
        )
    }

    func openSessionFileReference(
        _ reference: ResourceReference,
        generation: UInt64
    ) async -> AppOpenOutcome {
        if asksServer(what: reference) {
            return await handleResourceReference(reference, generation: generation)
        }
        guard let target = Self.sessionFileTarget(for: reference) else {
            brief("Could not open this session file")
            return .finished
        }
        guard await scopedLock.authorize(
            WorkspaceLinkedFileViewController.lockTarget(for: target)
        ), isCurrent(generation) else {
            return .finished
        }
        let switched = await openServer(target.serverId, generation: generation)
        guard isCurrent(generation) else { return .finished }
        guard switched else {
            toastUnreachableIfFirstAttempt(target.serverId)
            return .unreachable
        }
        await showLinkedFile(target, generation: generation) { [weak self] in
            self?.openLinkedFile(target, reference: reference)
        }
        return .finished
    }

// MARK: - Resource references

    func handleResourceReference(
        _ reference: ResourceReference,
        generation: UInt64
    ) async -> AppOpenOutcome {
#if DEBUG
        if let handler = _resourceReferenceHandlerForTesting, handler(reference) {
            return .finished
        }
#endif
        guard !ResourceReferenceSelfLinkPolicy.isCurrentSession(reference) else {
            return .finished
        }
        let sessionMatches = reference.lineAnchor == nil
            ? knownSessionMatches(for: reference.target)
            : []
        let fileLookup: ResourceReferenceFileLookup
        do {
            fileLookup = try await currentFileMatches(for: reference)
        } catch is CancellationError {
            // A superseded tap is dropped rather than surfaced as "right now".
            return .finished
        } catch {
            // Host-file lookup never throws; unexpected workspace throws stay
            // "right now" instead of looking like a true unresolved file.
            fileLookup = .unavailable
        }
        guard isCurrent(generation) else { return .finished }

        switch ResourceReferenceCandidateCollector.resolve(
            reference,
            sessionMatches: sessionMatches,
            fileLookup: fileLookup
        ) {
        case .refused(let reason):
            brief(reason)
        case .unavailable:
            brief(String(localized: "Could not look for \(reference.shownTarget) right now"))
        case .authorizationFailed:
            brief(String(localized: "This device may not open \(reference.shownTarget)"))
        case .resolution(.unresolved):
            // No file by that name: a folder opens in the File Browser.
            if let folder = await folderTarget(for: reference) {
                guard isCurrent(generation) else { return .finished }
                return await openFolder(folder, generation: generation)
            }
            guard isCurrent(generation) else { return .finished }
            brief(String(localized: "\(reference.shownTarget) was not found"))
        case .resolution(.resolved(let match)):
            return await openResourceReferenceMatch(
                match,
                reference: reference,
                generation: generation
            )
        case .resolution(.ambiguous(let matches)):
            guard isCurrent(generation) else { return .finished }
            pendingResourceReferenceChoice = PendingResourceReferenceChoice(
                reference: reference,
                matches: matches
            )
        }
        return .finished
    }

    func knownSessionMatches(for target: String) -> [ResourceReferenceMatch] {
        coordinator.connections.flatMap { serverID, connection in
            connection.sessionStore.sessions.compactMap { session in
                guard session.id == target else { return nil }
                let workspaceName = session.workspaceId.flatMap { workspaceID in
                    connection.workspaceStore.workspaces.first { $0.id == workspaceID }?.name
                }
                return .session(SessionResourceReference(
                    serverID: serverID,
                    sessionID: session.id,
                    workspaceID: session.workspaceId,
                    displayName: session.displayTitle,
                    workspaceName: workspaceName,
                    serverName: resourceReferenceServerName(serverID)
                ))
            }
        }
    }

    func currentFileMatches(
        for reference: ResourceReference
    ) async throws -> ResourceReferenceFileLookup {
        if let connection = sourceConnection(of: reference), connection.names(reference) {
            return try await namedFileMatches(for: reference, on: connection)
        }
        switch ResourceReferenceFileLookupPolicy.kind(for: reference) {
        case .hostFile:
            return await currentHostFileMatches(for: reference)
        case .workspaceFile:
            return try await currentWorkspaceFileMatches(for: reference)
        }
    }

    /// What the source server says the path names, folders too (`ServerConnection.names`): asked at each tap, kept nowhere.
    private func namedFileMatches(
        for reference: ResourceReference,
        on connection: ServerConnection
    ) async throws -> ResourceReferenceFileLookup {
        guard let serverID = reference.sourceServerID, let workspaceID = reference.workspaceID,
              let api = connection.apiClient else { return .unavailable }
        do {
            for path in reference.candidatePaths {
                let answer = try await api.namedPath(path, near: reference.nearFolders, workspaceId: workspaceID, sessionId: reference.sourceSessionID)
                try Task.checkCancellation()
                if answer.outside == true {
                    return .refused(reference.sourceSessionID?.isEmpty == false
                        ? String(localized: "On your computer, outside this chat\u{2019}s folders: \(reference.shownTarget)")
                        : String(localized: "On your computer, outside this project\u{2019}s folder: \(reference.shownTarget)"))
                }
                guard !answer.matches.isEmpty else { continue }
                return .complete(answer.matches.map { match in
                    .workspaceFile(WorkspaceFileResourceReference(
                        serverID: serverID,
                        workspaceID: workspaceID,
                        worktreeID: nil,
                        path: match.path,
                        workspaceName: connection.heldPlaceTree?.value?[workspaceID]?.title ?? "",
                        serverName: resourceReferenceServerName(serverID),
                        sessionID: match.origin == .session ? reference.sourceSessionID : nil,
                        found: match.kind
                    ))
                })
            }
            return .complete([])
        } catch let APIError.server(status, message) where status == 403 || status == 503 {
            return .refused(message)
        } catch let APIError.codedServer(status, message, _) where status == 403 || status == 503 {
            return .refused(message)
        } catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }

    func currentHostFileMatches(
        for reference: ResourceReference
    ) async -> ResourceReferenceFileLookup {
        guard reference.fileCandidatePath != nil else {
            return .notApplicable
        }

        let scopes: [(serverID: String, connection: ServerConnection)]
        if let sourceServerID = reference.sourceServerID {
            guard let connection = sourceConnection(of: reference) else {
                return .unavailable
            }
            scopes = [(sourceServerID, connection)]
        } else {
            scopes = coordinator.connections.map { ($0.key, $0.value) }
            guard !scopes.isEmpty else { return .unavailable }
        }

        var matches: [ResourceReferenceMatch] = []
        for scope in scopes {
            guard scope.connection.offersHostFiles else { continue }
            guard let apiClient = scope.connection.apiClient else { return .unavailable }
            for candidatePath in reference.candidatePaths {
                do {
                    let resolvedPath = try await apiClient.resolveHostFile(path: candidatePath)
                    try Task.checkCancellation()
                    if let resolvedPath {
                        matches.append(.hostFile(HostFileResourceReference(
                            serverID: scope.serverID,
                            path: resolvedPath,
                            serverName: resourceReferenceServerName(scope.serverID)
                        )))
                        break
                    }
                } catch let APIError.server(status, _) where status == 404 {
                    continue
                } catch let APIError.server(status, _) where status == 401 || status == 403 {
                    return .authorizationFailed
                } catch let APIError.codedServer(status, _, _) where status == 401 || status == 403 {
                    return .authorizationFailed
                } catch {
                    return .unavailable
                }
            }
        }
        return .complete(matches)
    }

    func currentWorkspaceFileMatches(
        for reference: ResourceReference
    ) async throws -> ResourceReferenceFileLookup {
        guard reference.kind == .workspaceFile,
              let workspaceID = reference.workspaceID,
              reference.fileCandidatePath != nil else {
            return .notApplicable
        }

        let scopes: [(serverID: String, connection: ServerConnection, workspaceName: String)]
        if let sourceServerID = reference.sourceServerID {
            guard let connection = sourceConnection(of: reference) else {
                return .unavailable
            }
            if let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == workspaceID }) {
                scopes = [(sourceServerID, connection, workspace.name)]
            } else if connection.hasPlaces, connection.offersFiles {
                let placeName = connection.heldPlaceTree?.value?[workspaceID]?.title ?? ""
                scopes = [(sourceServerID, connection, placeName)]
            } else {
                return .unavailable
            }
        } else {
            scopes = coordinator.connections.compactMap { serverID, connection in
                if let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == workspaceID }) {
                    return (serverID, connection, workspace.name)
                }
                if connection.hasPlaces, connection.offersFiles {
                    let placeName = connection.heldPlaceTree?.value?[workspaceID]?.title ?? ""
                    return (serverID, connection, placeName)
                }
                return nil
            }
            guard !scopes.isEmpty else { return .unavailable }
        }

        var matches: [ResourceReferenceMatch] = []
        for scope in scopes {
            guard scope.connection.offersFiles else { continue }
            guard let apiClient = scope.connection.apiClient else { return .unavailable }

            // On a server with places (Pi Roam), resolve relative chat links against
            // the session's own folder (which may differ from the project's).
            if scope.connection.hasPlaces, let sourceSessionID = reference.sourceSessionID, !sourceSessionID.isEmpty {
                let candidates = reference.candidatePaths
                let outcome = try await exactFileListingResult(
                    candidates,
                    workspaceID: workspaceID,
                    worktreeID: nil,
                    sessionID: sourceSessionID,
                    apiClient: apiClient
                )
                switch outcome {
                case .present(let path):
                    matches.append(.workspaceFile(WorkspaceFileResourceReference(
                        serverID: scope.serverID,
                        workspaceID: workspaceID,
                        worktreeID: nil,
                        path: path,
                        workspaceName: scope.workspaceName,
                        serverName: resourceReferenceServerName(scope.serverID),
                        sessionID: sourceSessionID
                    )))
                case .absent:
                    break
                case .truncated, .unavailable:
                    return .unavailable
                }
                continue
            }

            // Resolve the source session's checkout. A missing or foreign
            // source session means the checkout is unknown: list the main
            // checkout (nil) instead of failing closed, because a gitignored
            // workspace file (for example `.pi/skills/...`) may exist only on
            // the main checkout.
            let sourceCheckout = sourceCheckout(
                of: reference,
                connection: scope.connection,
                workspaceID: workspaceID
            )
            let firstWorktreeID = WorkspaceWikiLinkFileLookupPolicy.firstCheckout(
                sourceSessionResolved: sourceCheckout.resolved,
                sourceSessionWorktreeID: sourceCheckout.worktreeID
            )
            // An extensionless target is tried as the file, then as its `.md`
            // note, in one listing of the folder that holds both.
            let candidates = reference.candidatePaths

            var outcome = try await exactFileListingResult(
                candidates,
                workspaceID: workspaceID,
                worktreeID: firstWorktreeID,
                apiClient: apiClient
            )
            let effectiveWorktreeID = WorkspaceWikiLinkFileLookupPolicy.resolvedCheckout(
                sourceSessionResolved: sourceCheckout.resolved,
                sourceSessionWorktreeID: sourceCheckout.worktreeID,
                firstOutcome: outcome
            )

            // A git-ignored workspace file (for example `.pi/skills/...`) is
            // not checked out into a fresh worktree. If the worktree lookup is
            // a deterministic absence, retry the same workspace-relative path
            // against the main checkout before declaring the link unresolvable.
            // The server's realpath sandbox still bounds both lookups.
            if effectiveWorktreeID != firstWorktreeID {
                outcome = try await exactFileListingResult(
                    candidates,
                    workspaceID: workspaceID,
                    worktreeID: effectiveWorktreeID,
                    apiClient: apiClient
                )
            }

            switch outcome {
            case .present(let path):
                matches.append(.workspaceFile(WorkspaceFileResourceReference(
                    serverID: scope.serverID,
                    workspaceID: workspaceID,
                    worktreeID: effectiveWorktreeID,
                    path: path,
                    workspaceName: scope.workspaceName,
                    serverName: resourceReferenceServerName(scope.serverID)
                )))
            case .absent:
                break
            case .truncated, .unavailable:
                return .unavailable
            }
        }

        return .complete(matches)
    }

    /// Whether a wiki link's candidate files sit in their folder, in candidate
    /// order. The candidates share one parent folder, so one paged listing
    /// answers them all.
    func exactFileListingResult(
        _ filePaths: [String],
        workspaceID: String,
        worktreeID: String?,
        sessionID: String? = nil,
        apiClient: APIClient
    ) async throws -> ExactFileListingOutcome {
        guard let firstPath = filePaths.first else { return .absent }
        let parent = (firstPath as NSString).deletingLastPathComponent
        let directoryPath = parent.isEmpty || parent == "." ? "" : parent + "/"

        // Page through the folder until the first candidate turns up or the
        // pages end. A later candidate found on an early page cannot win yet:
        // an earlier one may sit on a page that follows.
        var after: String?
        var laterPresent: String?
        repeat {
            let listing: DirectoryListingResponse
            do {
                listing = try await apiClient.listWorkspaceDirectory(
                    workspaceId: workspaceID,
                    path: directoryPath,
                    worktreeId: worktreeID,
                    sessionId: sessionID,
                    after: after
                )
            } catch {
                // A superseded tap must stay silent: propagate cancellation instead
                // of turning it into a transient "right now" failure.
                try Task.checkCancellation()
                return WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error)
                    ? .absent
                    : .unavailable
            }

            try Task.checkCancellation()
            let present = ResourceFileCandidatePolicy.presentPaths(filePaths, entries: listing.entries)
            if let first = present.first, first == firstPath {
                return .present(first)
            }
            if laterPresent == nil {
                laterPresent = present.first
            }
            // More pages may hold the first name; a server that does not page
            // cannot say it is absent. A name on a page is present whatever the
            // pages left unread.
            guard let next = listing.next else {
                if let laterPresent { return .present(laterPresent) }
                return listing.truncated ? .truncated : .absent
            }
            after = next
        } while true
    }

    func openResourceReferenceMatch(
        _ match: ResourceReferenceMatch,
        reference: ResourceReference,
        generation: UInt64
    ) async -> AppOpenOutcome {
        switch match {
        case .session(let session):
            guard !ResourceReferenceSelfLinkPolicy.isCurrentSession(reference) else {
                return .finished
            }
            guard let connection = coordinator.connection(for: session.serverID) else {
                guard isCurrent(generation) else { return .finished }
                brief("Could not open session \(session.sessionID)")
                return .finished
            }
            guard await scopedLock.authorize(
                scopedLock.sessionTarget(serverId: session.serverID, sessionId: session.sessionID)
            ), isCurrent(generation) else { return .finished }
            let previousServerId = windowServerId
            let switched = await openServer(session.serverID, generation: generation)
            guard isCurrent(generation) else { return .finished }
            guard switched else {
                toastUnreachableIfFirstAttempt(session.serverID)
                return .unreachable
            }
            // A `[[session]]` match opens like a timeline session link.
            return await openPreparedSession(
                serverId: session.serverID,
                sessionId: session.sessionID,
                workspaceIdHint: nil,
                connection: connection,
                origin: .link,
                previousServerId: previousServerId,
                generation: generation
            )

        case .workspaceFile(let file) where file.found == .directory:
            return await openFolder(Self.folderTarget(file), generation: generation)

        case .workspaceFile(let file):
            guard let connection = coordinator.connection(for: file.serverID),
                  connection.hasPlaces || connection.workspaceStore.workspaces.contains(where: { $0.id == file.workspaceID }) else {
                guard isCurrent(generation) else { return .finished }
                brief("Could not open file \(file.path)")
                return .finished
            }
            guard await scopedLock.authorize(
                .workspace(serverId: file.serverID, workspaceId: file.workspaceID)
            ), isCurrent(generation) else { return .finished }
            let switched = await openServer(file.serverID, generation: generation)
            guard isCurrent(generation) else { return .finished }
            guard switched else {
                toastUnreachableIfFirstAttempt(file.serverID)
                return .unreachable
            }

            let target = Self.linkedFileTarget(file, reference: reference)
            await showLinkedFile(target, generation: generation) { [weak self] in
                self?.openLinkedFile(target, reference: reference)
            }
            return .finished

        case .hostFile(let file):
            guard coordinator.connection(for: file.serverID) != nil else {
                guard isCurrent(generation) else { return .finished }
                brief("Could not open file \(file.path)")
                return .finished
            }
            guard await scopedLock.authorize(.server(file.serverID)),
                  isCurrent(generation) else { return .finished }
            let switched = await openServer(file.serverID, generation: generation)
            guard isCurrent(generation) else { return .finished }
            guard switched else {
                toastUnreachableIfFirstAttempt(file.serverID)
                return .unreachable
            }

            let target = Self.linkedFileTarget(file, reference: reference)
            await showLinkedFile(target, generation: generation) { [weak self] in
                self?.openLinkedFile(target, reference: reference)
            }
            return .finished
        }
    }

    /// The folder a server found (`WorkspaceFileResourceReference.found`).
    nonisolated static func folderTarget(_ file: WorkspaceFileResourceReference) -> FileBrowserNavTarget {
        let path = file.path.isEmpty ? "" : file.path + "/"
        if let sessionID = file.sessionID {
            return FileBrowserNavTarget(
                serverId: file.serverID, scope: .session(workspaceId: file.workspaceID, sessionId: sessionID), path: path
            )
        }
        return FileBrowserNavTarget(serverId: file.serverID, workspaceId: file.workspaceID, path: path)
    }

    /// The file a `[[path]]` match opens, at the reference's anchors.
    nonisolated static func linkedFileTarget(
        _ file: WorkspaceFileResourceReference,
        reference: ResourceReference
    ) -> WorkspaceLinkedFileNavTarget {
        if let sessionID = file.sessionID {
            return .sessionFile(
                serverId: file.serverID,
                workspaceId: file.workspaceID,
                sessionId: sessionID,
                path: file.path,
                lineAnchor: reference.lineAnchor,
                headingAnchor: reference.headingAnchor,
                sourceSessionId: reference.sourceSessionID
            )
        }
        return .workspaceFile(
            serverId: file.serverID,
            workspaceId: file.workspaceID,
            worktreeId: file.worktreeID,
            path: file.path,
            lineAnchor: reference.lineAnchor,
            headingAnchor: reference.headingAnchor,
            sourceSessionId: reference.sourceSessionID
        )
    }

    /// The host file a `[[/path]]` match opens; it keeps no workspace of its own.
    nonisolated static func linkedFileTarget(
        _ file: HostFileResourceReference,
        reference: ResourceReference
    ) -> WorkspaceLinkedFileNavTarget {
        .hostFile(
            serverId: file.serverID,
            workspaceId: reference.workspaceID ?? "",
            path: file.path,
            lineAnchor: reference.lineAnchor,
            headingAnchor: reference.headingAnchor,
            sourceSessionId: reference.sourceSessionID
        )
    }

    // MARK: - Opening in a pane

    /// Whether a link names a file, folder or web page an item menu can open
    /// in a pane (`PaneOpenMenu`): a `[[path]]`, a session's file, a
    /// `file://` link, an `oppi://file` or `oppi://files` link, or an
    /// http(s) page.
    nonisolated static func opensInPane(_ request: AppOpenRequest) -> Bool {
        switch request {
        case .resourceReference(let reference):
            return reference.fileCandidatePath?.isEmpty == false
        case .sessionFile, .fileLink, .webLink:
            return true
        case .pane(let link, _):
            switch link.route {
            case .file, .files: return true
            default: return false
            }
        default:
            return false
        }
    }

    /// What a link opens as in a pane, found as a tap finds it: a `[[path]]`
    /// resolves against its checkout (a file, else a folder; an ambiguous
    /// one is left to the tap's chooser), and a web page opens on the
    /// window's server unless it turned Web Pages in Panes off. Nil when it
    /// names nothing this device can open in a pane.
    func paneContent(for request: AppOpenRequest) async -> PaneOpenContent? {
        switch request {
        case .resourceReference(let reference):
            guard let lookup = try? await currentFileMatches(for: reference) else { return nil }
            switch ResourceReferenceCandidateCollector.resolve(reference, sessionMatches: [], fileLookup: lookup) {
            case .resolution(.resolved(.workspaceFile(let file))) where file.found == .directory:
                return PaneOpenContent(folder: Self.folderTarget(file))
            case .resolution(.resolved(.workspaceFile(let file))):
                return PaneOpenContent(file: Self.linkedFileTarget(file, reference: reference))
            case .resolution(.resolved(.hostFile(let file))):
                return PaneOpenContent(file: Self.linkedFileTarget(file, reference: reference))
            case .resolution(.unresolved):
                return await folderTarget(for: reference).map { PaneOpenContent(folder: $0) }
            default:
                return nil
            }
        case .webLink(let url, let sourceServerID, _):
            if let owner = serverOwning(url, source: sourceServerID), let link = await resolvedLink(of: url, on: owner) {
                // The pane asks its lock first, which is known once the server said where the thing lives.
                if case .thing(let id) = link.route { _ = await coordinator.lookupThing(id, on: owner) }
                return PaneOpenContent(entry: PaneStackEntry(serverId: owner, route: link.route))
            }
            guard let serverId = windowServerId else { return nil }
            return PaneOpenContent(entry: PaneStackEntry(serverId: serverId, route: .browser(url)))
        case .sessionFile(let reference):
            // Found as the tap finds it, never by a guess of its own.
            guard !asksServer(what: reference) else { return await paneContent(for: .resourceReference(reference)) }
            return Self.sessionFileTarget(for: reference).map { PaneOpenContent(file: $0) }
        case .fileLink(let payload):
            return resolveFileLink(payload).map { PaneOpenContent(file: $0) }
        case .pane(let link, let sourceServerID):
            guard Self.opensInPane(request), let serverId = link.server ?? sourceServerID ?? windowServerId else { return nil }
            return PaneOpenContent(entry: PaneStackEntry(serverId: serverId, route: link.route))
        default:
            return nil
        }
    }

    /// Tells a mounted source chat to freeze its scroll anchor before the open
    /// replaces the visible screen.
    func postWorkspaceLinkedFileWillOpen(reference: ResourceReference) {
        guard let sourceSessionID = reference.sourceSessionID,
              let sourceServerID = reference.sourceServerID else {
            return
        }
        // Session IDs are only unique within one server. Keep this
        // pre-navigation capture scoped so another server's chat cannot freeze
        // its viewport when IDs happen to collide.
        NotificationCenter.default.post(
            name: .workspaceLinkedFileWillOpen,
            object: sourceSessionID,
            userInfo: [Notification.Name.workspaceLinkedFileSourceServerIDKey: sourceServerID]
        )
    }

    /// Closes a document viewer covering this opener's window, then runs
    /// `navigate` unless a newer open has taken over.
    func dismissCoveringDocumentOverlayThenNavigateIfCurrent(
        generation: UInt64,
        navigate: @escaping @MainActor () -> Void = {}
    ) async {
        await FullScreenViewerPresentationPolicy.dismissCoveringOverlayThenNavigate(
            from: navigation.window?.rootViewController,
            shouldNavigate: { [weak self] in self?.isCurrent(generation) ?? false },
            navigate: navigate
        )
    }

    /// Shows a linked file above a question that is open in front (`LinksOpenAbove`), so its
    /// answer stays as it is; else `navigate` puts it in the window once nothing covers that.
    private func showLinkedFile(
        _ target: WorkspaceLinkedFileNavTarget,
        generation: UInt64,
        navigate: @escaping @MainActor () -> Void
    ) async {
        guard let front = FullScreenViewerPresentationPolicy.screenForLinksAbove(from: navigation.window?.rootViewController),
              let root = AppRootEnvironment.near(front) else {
            await dismissCoveringDocumentOverlayThenNavigateIfCurrent(generation: generation, navigate: navigate)
            return
        }
        let screen = WorkspaceLinkedFileViewController(target: target, root: root)
        screen.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak screen] _ in
            guard let screen else { return }
            Router.finish(screen)
        })
        Router.present(screen, presentation: .largeViewer(over: front.view).inNavigation(), from: front)
    }

    // MARK: - File links

    func handleFileLink(
        _ payload: FileLinkPayload,
        generation: UInt64
    ) async -> AppOpenOutcome {
        guard let target = resolveFileLink(payload) else {
            brief("Could not open this file link")
            return .finished
        }
        guard await scopedLock.authorize(
            WorkspaceLinkedFileViewController.lockTarget(for: target)
        ), isCurrent(generation) else { return .finished }
        let switched = await openServer(target.serverId, generation: generation)
        guard isCurrent(generation) else { return .finished }
        guard switched else {
            toastUnreachableIfFirstAttempt(target.serverId)
            return .unreachable
        }

        await showLinkedFile(target, generation: generation) { [weak self] in
            self?.openSideContent(PaneOpenContent(file: target), kind: .file)
        }
        return .finished
    }

    // MARK: - Folders

    /// Whether the reference's server says itself what it names, so no reader opens it by its own guess.
    func asksServer(what reference: ResourceReference) -> Bool {
        sourceConnection(of: reference)?.names(reference) == true
    }

    /// The connection of the server a reference came from: its files and
    /// folders resolve there, never on the window's server.
    private func sourceConnection(of reference: ResourceReference) -> ServerConnection? {
        reference.sourceServerID.flatMap { coordinator.connection(for: $0) }
    }

    /// The source session's checkout, as the wiki-link lookup policies take
    /// it: whether this device knows that session, and the worktree it runs
    /// in. A session missing from the store, or one belonging to another
    /// workspace, names no checkout.
    func sourceCheckout(
        of reference: ResourceReference,
        connection: ServerConnection,
        workspaceID: String
    ) -> (resolved: Bool, worktreeID: String?) {
        guard let sourceSessionID = reference.sourceSessionID,
              let session = connection.sessionStore.session(id: sourceSessionID),
              session.workspaceId == workspaceID else {
            return (false, nil)
        }
        return (true, session.worktreeId)
    }

    /// The folder a `[[path]]` or `[label](path/)` names when no file does: a
    /// folder in the reference's workspace checkout, or one in the host's
    /// home (`~/…`, the only host folders the File Browser reads). Nil when
    /// the server lists no folder there.
    func folderTarget(for reference: ResourceReference) async -> FileBrowserNavTarget? {
        guard let path = reference.fileCandidatePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
              let serverID = reference.sourceServerID,
              let connection = sourceConnection(of: reference), let api = connection.apiClient,
              // Such a server named a folder beside the files.
              !connection.names(reference) else { return nil }
        switch ResourceReferenceFileLookupPolicy.kind(for: reference) {
        case .hostFile:
            guard connection.offersHostFiles, let written = await api.hostHomePath(path) else { return nil }
            let folder = FileBrowserHostHomePath.directoryPath(rawPath: written)
            guard (try? await api.listHostDirectory(path: folder)) != nil else { return nil }
            return FileBrowserNavTarget(serverId: serverID, scope: .hostHome, path: folder)
        case .workspaceFile:
            guard connection.offersFiles, let workspaceID = reference.workspaceID else { return nil }
            let folder = path.hasSuffix("/") ? path : path + "/"
            if connection.hasPlaces, let sourceSessionID = reference.sourceSessionID, !sourceSessionID.isEmpty {
                guard (try? await api.listWorkspaceDirectory(
                    workspaceId: workspaceID,
                    path: folder,
                    sessionId: sourceSessionID
                )) != nil else { return nil }
                return FileBrowserNavTarget(
                    serverId: serverID,
                    scope: .session(workspaceId: workspaceID, sessionId: sourceSessionID),
                    path: folder
                )
            }
            // The source session's checkout first, then main for a folder only
            // main has: a git-ignored folder such as `.internal/…` is not
            // checked out into a worktree, exactly as a file there is not.
            let sourceCheckout = sourceCheckout(
                of: reference,
                connection: connection,
                workspaceID: workspaceID
            )
            let firstWorktreeID = WorkspaceWikiLinkFileLookupPolicy.firstCheckout(
                sourceSessionResolved: sourceCheckout.resolved,
                sourceSessionWorktreeID: sourceCheckout.worktreeID
            )
            if await workspaceListsFolder(folder, workspaceID: workspaceID, worktreeID: firstWorktreeID, api: api) {
                return FileBrowserNavTarget(
                    serverId: serverID,
                    workspaceId: workspaceID,
                    worktreeId: firstWorktreeID,
                    path: folder
                )
            }
            guard WorkspaceWikiLinkFileLookupPolicy.shouldFallBackToMainCheckout(
                worktreeID: firstWorktreeID,
                outcome: .absent
            ), await workspaceListsFolder(folder, workspaceID: workspaceID, worktreeID: nil, api: api) else {
                return nil
            }
            return FileBrowserNavTarget(serverId: serverID, workspaceId: workspaceID, path: folder)
        }
    }

    /// Whether that folder lists in the workspace's checkout.
    func workspaceListsFolder(
        _ folder: String,
        workspaceID: String,
        worktreeID: String?,
        api: APIClient
    ) async -> Bool {
        (try? await api.listWorkspaceDirectory(
            workspaceId: workspaceID,
            path: folder,
            worktreeId: worktreeID
        )) != nil
    }

    /// Opens a linked folder in the File Browser, beside the focused pane
    /// where there is room, once its lock allows.
    func openFolder(_ target: FileBrowserNavTarget, generation: UInt64) async -> AppOpenOutcome {
        let content = PaneOpenContent(folder: target)
        guard await scopedLock.authorize(content.lockTarget), isCurrent(generation) else { return .finished }
        let switched = await openServer(target.serverId, generation: generation)
        guard isCurrent(generation) else { return .finished }
        guard switched else {
            toastUnreachableIfFirstAttempt(target.serverId)
            return .unreachable
        }
        await dismissCoveringDocumentOverlayThenNavigateIfCurrent(generation: generation) { [weak self] in
            self?.openSideContent(content, kind: .folder)
        }
        return .finished
    }

    func resolveFileLink(
        _ payload: FileLinkPayload
    ) -> WorkspaceLinkedFileNavTarget? {
        let workspacesByServer = Dictionary(
            uniqueKeysWithValues: coordinator.connections.map { serverId, connection in
                (serverId, connection.workspaceStore.workspaces)
            }
        )
        guard let resolution = FileLinkOpenPolicy.resolve(
            payload: payload,
            workspacesByServer: workspacesByServer
        ) else {
            return nil
        }
        let kind: WorkspaceLinkedFileKind
        switch resolution.kind {
        case .workspaceFile:
            kind = .workspaceFile(path: resolution.path, fileName: resolution.fileName)
        case .hostFile:
            kind = .hostFile(path: resolution.path, fileName: resolution.fileName)
        }
        return WorkspaceLinkedFileNavTarget(serverId: resolution.serverId, workspaceId: payload.workspaceID, kind: kind)
    }
}
