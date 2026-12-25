import UIKit

func workspaceListSummary(
    for workspaceId: String,
    in summaries: [String: WorkspaceListSummary]
) -> WorkspaceListSummary {
    summaries[workspaceId] ?? WorkspaceListSummary(
        workspaceId: workspaceId,
        activeCount: 0,
        stoppedCount: 0,
        hasAttention: false
    )
}

func sortedWorkspacesForList(
    _ workspaces: [Workspace],
    summaries: [String: WorkspaceListSummary]
) -> [Workspace] {
    workspaces.sorted { lhs, rhs in
        let lhsSummary = workspaceListSummary(for: lhs.id, in: summaries)
        let rhsSummary = workspaceListSummary(for: rhs.id, in: summaries)

        if lhsSummary.hasAttention != rhsSummary.hasAttention {
            return lhsSummary.hasAttention
        }
        if (lhsSummary.activeCount > 0) != (rhsSummary.activeCount > 0) {
            return lhsSummary.activeCount > 0
        }

        let lhsLatest = lhsSummary.latestActivity ?? .distantPast
        let rhsLatest = rhsSummary.latestActivity ?? .distantPast
        if lhsLatest != rhsLatest {
            return lhsLatest > rhsLatest
        }

        let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }
        return lhs.id < rhs.id
    }
}

/// Shared accessibility identifiers for workspace-open controls.
/// Production mounts `SessionInboxViewController`; this namespace keeps the existing
/// identifier helper without a dead SwiftUI screen.
enum WorkspaceHomeView {
    static func workspaceOpenAccessibilityIdentifier(workspaceName: String) -> String {
        "workspace.open.\(workspaceName)"
    }
}

/// Navigation target pairing a workspace with its server for on-demand connection switching.
struct WorkspaceNavTarget: Hashable {
    let serverId: String
    let workspace: Workspace
}

/// Navigation target for opening a session directly from the workspace overview.
struct WorkspaceSessionNavTarget: Hashable {
    let serverId: String
    let sessionId: String
    let routeScope: SessionRouteScope?

    var workspaceId: String? { routeScope?.workspaceId }

    init(
        serverId: String,
        sessionId: String,
        workspaceId: String? = nil,
        routeScope: SessionRouteScope? = nil
    ) {
        self.serverId = serverId
        self.sessionId = sessionId
        if let routeScope {
            self.routeScope = routeScope
        } else if let workspaceId = Self.normalizedWorkspaceId(workspaceId) {
            self.routeScope = .workspace(workspaceId)
        } else {
            self.routeScope = nil
        }
    }

    func withWorkspaceIdIfMissing(_ workspaceId: String?) -> Self {
        guard routeScope == nil else { return self }
        return Self(
            serverId: serverId,
            sessionId: sessionId,
            routeScope: Self.normalizedWorkspaceId(workspaceId).map(SessionRouteScope.workspace)
        )
    }

    private static func normalizedWorkspaceId(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

enum WorkspaceLinkedFileKind: Hashable {
    case workspaceFile(path: String, fileName: String)
    case sessionFile(path: String, fileName: String, sessionId: String)
    case hostFile(path: String, fileName: String)
}

struct WorkspaceLinkedFileNavTarget: Hashable {
    let serverId: String
    let workspaceId: String
    let worktreeId: String?
    let kind: WorkspaceLinkedFileKind
    let navigationContext: FileBrowserNavigationContext?
    let lineAnchor: SourceLineAnchor?
    /// The heading a link names; the file opens scrolled to it.
    let headingAnchor: ReaderHeadingAnchor?
    let sourceSessionId: String?
    /// The lock of what showed the file, a question say: it holds the file too, which does not say it itself.
    var lock: ScopedLockTarget?

    init(
        serverId: String,
        workspaceId: String,
        worktreeId: String? = nil,
        kind: WorkspaceLinkedFileKind,
        navigationContext: FileBrowserNavigationContext? = nil,
        lineAnchor: SourceLineAnchor? = nil,
        headingAnchor: ReaderHeadingAnchor? = nil,
        sourceSessionId: String? = nil
    ) {
        self.serverId = serverId
        self.workspaceId = workspaceId
        self.worktreeId = worktreeId
        self.kind = kind
        self.navigationContext = navigationContext
        self.lineAnchor = lineAnchor
        self.headingAnchor = headingAnchor
        self.sourceSessionId = sourceSessionId
    }

    static func workspaceFile(
        serverId: String,
        workspaceId: String,
        worktreeId: String? = nil,
        path: String,
        fileName: String? = nil,
        navigationContext: FileBrowserNavigationContext? = nil,
        lineAnchor: SourceLineAnchor? = nil,
        headingAnchor: ReaderHeadingAnchor? = nil,
        sourceSessionId: String? = nil
    ) -> Self {
        let resolvedFileName: String
        if let fileName, !fileName.isEmpty {
            resolvedFileName = fileName
        } else {
            resolvedFileName = path.split(separator: "/").last.map(String.init) ?? path
        }

        return Self(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: worktreeId,
            kind: .workspaceFile(path: path, fileName: resolvedFileName),
            navigationContext: navigationContext,
            lineAnchor: lineAnchor,
            headingAnchor: headingAnchor,
            sourceSessionId: sourceSessionId
        )
    }

    static func sessionFile(
        serverId: String,
        workspaceId: String,
        sessionId: String,
        path: String,
        fileName: String? = nil,
        lineAnchor: SourceLineAnchor? = nil,
        headingAnchor: ReaderHeadingAnchor? = nil,
        sourceSessionId: String? = nil
    ) -> Self {
        let resolvedFileName: String
        if let fileName, !fileName.isEmpty {
            resolvedFileName = fileName
        } else {
            resolvedFileName = path.split(separator: "/").last.map(String.init) ?? path
        }
        return Self(
            serverId: serverId,
            workspaceId: workspaceId,
            kind: .sessionFile(path: path, fileName: resolvedFileName, sessionId: sessionId),
            lineAnchor: lineAnchor,
            headingAnchor: headingAnchor,
            sourceSessionId: sourceSessionId
        )
    }

    static func hostFile(
        serverId: String,
        workspaceId: String,
        path: String,
        fileName: String? = nil,
        lineAnchor: SourceLineAnchor? = nil,
        headingAnchor: ReaderHeadingAnchor? = nil,
        sourceSessionId: String? = nil
    ) -> Self {
        let resolvedFileName: String
        if let fileName, !fileName.isEmpty {
            resolvedFileName = fileName
        } else {
            resolvedFileName = path.split(separator: "/").last.map(String.init) ?? path
        }

        return Self(
            serverId: serverId,
            workspaceId: workspaceId,
            kind: .hostFile(path: path, fileName: resolvedFileName),
            lineAnchor: lineAnchor,
            headingAnchor: headingAnchor,
            sourceSessionId: sourceSessionId
        )
    }
}

/// Utility destinations that live under the Workspaces navigation stack.
/// These are intentionally not bottom-tab destinations; they are secondary
/// management surfaces reached from the server/environment menu.
enum WorkspaceUtilityNavTarget: Hashable {
    /// The server's pins: the server view that owns the Pinned place (`AppPlaceRouteViewController`).
    case pinned
    case schedules
    case agents
    case extensions
    /// A server plugin's sidebar entry, by its id (`PluginScreenViewController`).
    case pluginScreen(String)
    /// One place of a server's tree (`ServerPlaceViewController`).
    case serverPlace(ServerPlaceNavTarget)
    case sshTerminal
    /// Every Rex this device reaches (`RexListViewController`).
    case rex
    /// A view the server lists in its server menu (`HostSwitcherDestination.view`), with the menu's
    /// pill in its bar.
    case serverMenuView(PluginScreenSidebarEntry)
    case appSettings

    /// The server switch that hides this page in that server's windows, or nil for a page
    /// every server has.
    var serverFeature: ServerFeature? {
        switch self {
        case .schedules: .schedules
        case .agents, .extensions, .sshTerminal, .rex, .pinned, .pluginScreen, .serverPlace, .serverMenuView, .appSettings: nil
        }
    }

    /// The name a server view owning this place gives it (`/server/info` `places`), or nil for a
    /// page the app draws itself. A place with a name shows the view its server lists for it, and
    /// only on a server that lists one.
    var appPlace: String? {
        switch self {
        case .pinned: "pinned"
        case .schedules, .agents, .extensions, .sshTerminal, .rex, .pluginScreen, .serverPlace, .serverMenuView, .appSettings: nil
        }
    }
}

/// A place of a server's tree; its id is also its workspace's.
struct ServerPlaceNavTarget: Hashable {
    let serverId: String
    let placeId: String
    /// The lock of something in the place that has one of its own: a thing's chat's.
    var ownLock: ScopedLockTarget?

    /// The lock that holds it: its own, else its workspace's.
    var lockTarget: ScopedLockTarget { ownLock ?? .workspace(serverId: serverId, workspaceId: placeId) }
}

struct WorkspaceCreateSheetContext: Identifiable {
    let server: PairedServer
    let presentation: WorkspaceCreatePresentation
    let openWorkspaceAfterCreate: Bool
    let prefillName: String?
    let prefillPath: String?

    var id: String {
        [
            server.id,
            presentation == .guidedFirstWorkspace ? "guided" : "standard",
            openWorkspaceAfterCreate ? "open" : "stay",
            prefillName ?? "",
            prefillPath ?? ""
        ].joined(separator: "|")
    }

    /// The create screen for this context, to present in a sheet with a
    /// navigation bar. `onCreate` takes the workspace it created.
    @MainActor
    func makeScreen(
        root: AppRootEnvironment,
        onCreate: ((Workspace) -> Void)? = nil
    ) -> WorkspaceCreateViewController {
        WorkspaceCreateViewController(
            root: root,
            server: server,
            presentation: presentation,
            prefillName: prefillName,
            prefillPath: prefillPath,
            onCreate: onCreate
        )
    }

    /// Presents the create screen in a sheet with a navigation bar, from a
    /// UIKit screen (the workspace sidebar). `onDismiss` runs after any dismissal.
    @MainActor
    func present(root: AppRootEnvironment, from presenter: UIViewController, onDismiss: @escaping () -> Void) {
        Router.present(
            makeScreen(root: root),
            presentation: .sheet.inNavigation(),
            from: presenter,
            theme: root.themeStore,
            onDismiss: onDismiss
        )
    }
}

/// Which rail items stay on the short Duo outer display.
///
/// Items overflow from the bottom. Navigation outranks the frequent actions,
/// and an accessory leaves before either.
enum VerticalRailItemPriority: Equatable {
    case navigation
    case keep
    case overflowFirst
}
