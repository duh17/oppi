import UIKit

// How a pin reads in a list, from its route: the Pinned screen's group and
// icon, the row's title and second line, and its identifier. One place for
// every list that shows pins (the Pinned screen, the File Browser's Pinned
// section, the pane launcher).

/// What kind of place a pin opens: the Pinned screen's groups, in order.
enum PinKind: Int, Hashable, Sendable, CaseIterable {
    case sessions, web, streams, panels, things, folders, files

    /// Nil for a route a pin never names (`PaneRoute.isPinnable`).
    init?(_ route: PaneRoute) {
        switch route {
        case .session, .thread, .sessions: self = .sessions
        case .browser: self = .web
        case .stream: self = .streams
        case .panel, .read: self = .panels
        case .files, .hostFiles: self = .folders
        case .file: self = .files
        case .thing: self = .things
        case .git, .commit, .local, .unsupported: return nil
        }
    }

    var title: String {
        switch self {
        case .sessions: String(localized: "Sessions")
        case .web: String(localized: "Web Pages")
        case .streams: String(localized: "Live Streams")
        case .panels: String(localized: "Panels")
        case .things: String(localized: "Things")
        case .folders: String(localized: "Folders")
        case .files: String(localized: "Files")
        }
    }

    /// The row's symbol; a file shows its own file icon instead.
    var symbol: String {
        switch self {
        case .sessions: "bubble.left.and.text.bubble.right"
        case .web: "globe"
        case .streams: "dot.radiowaves.left.and.right"
        case .panels: "rectangle.righthalf.inset.filled"
        case .things: "cube"
        case .folders: "folder.fill"
        case .files: "doc"
        }
    }
}

extension PaneRoute {
    /// Whether a pin may name this route: it has a link (a web page only
    /// under the link rules) and is not a workspace's Git or a commit,
    /// which open from links only.
    var isPinnable: Bool {
        PinKind(self) != nil && PaneLinkCodec.encode(PaneLink(server: nil, route: self)) != nil
    }

    /// The route a pin saves for this place, or nil where a pin cannot name
    /// it. The route is the one the server stores (`protocol/pins-http.json`
    /// normalizes a folder's slash away and writes the home folder's root as
    /// none), and it keeps no line: a pin names a file, so a link's pin and a
    /// row's are one pin.
    var pinTarget: PaneRoute? {
        let stored: PaneRoute = switch self {
        case .files(let workspace, let path):
            .files(workspace: workspace, path: Self.pinnedFolderPath(path))
        case .hostFiles(let path):
            .hostFiles(path: path == "~" ? nil : Self.pinnedFolderPath(path))
        case .file(let origin, let path, _):
            .file(origin, path: path, line: nil)
        default:
            self
        }
        return stored.isPinnable ? stored : nil
    }

    /// A folder's path as a pin stores it: no slashes around it, and the root
    /// (nil) when nothing is left.
    private static func pinnedFolderPath(_ path: String?) -> String? {
        let trimmed = (path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A folder or file in the home folder or a workspace's main checkout:
    /// what the File Browser's Pinned section and the launcher list.
    var isBrowserPlace: Bool {
        switch self {
        case .files, .hostFiles, .file(.host, _, _), .file(.workspace(_, .none), _, _): true
        default: false
        }
    }

    /// The session the route belongs to, if it names one.
    var sessionId: String? {
        switch self {
        case .session(let id), .thread(let id), .panel(let id?, _, _, _), .read(let id, _), .file(.session(let id), _, _): id
        default: nil
        }
    }

    /// A pin row's identifier suffix: a Home path (`~/notebook`), a
    /// workspace place (`<workspace>:<path>`), else `<kind>:<what>`
    /// (`session:<id>`, `git:<workspace>`, `browser:<url>`).
    var pinKey: String {
        switch self {
        case .hostFiles(let path): path ?? "~"
        case .file(.host, let path, _): path
        case .files(let id, let path): "\(id):\(path ?? "")"
        case .file(.workspace(let id, nil), let path, _): "\(id):\(path)"
        case .file(.workspace(let id, let worktree?), let path, _): "\(id)@\(worktree):\(path)"
        case .file(.session(let id), let path, _): "session:\(id):\(path)"
        case .session(let id): "session:\(id)"
        case .thread(let id): "thread:\(id)"
        case .sessions(let id): "sessions:\(id ?? "all")"
        case .git(let id, let worktree): "git:\(id)" + (worktree.map { "@\($0)" } ?? "")
        case .commit(let id, let sha): "commit:\(id):\(sha)"
        case .panel(let session, let id, let workspace, let page):
            "panel:\(session ?? workspace.map { "workspace:\($0)" } ?? "server"):\(id)" + (page.map { ":\($0)" } ?? "")
        case .read(let session, let url): "read:\(session):\(url)"
        case .browser(let url): "browser:\(url.absoluteString)"
        case .stream(let name): "stream:\(name)"
        case .thing(let id): "thing:\(id)"
        case .local(let token): "local:\(token.raw)"
        case .unsupported(let kind, _): "unsupported:\(kind)"
        }
    }
}

extension PaneOpenContent {
    /// The place a pin saves for this content, and the server whose list keeps
    /// it: a link's menu pins what its `Open in New Pane` would show. A folder
    /// link resolves to a browser target before it has an entry, so that one
    /// answers through `PaneEntries`.
    @MainActor
    var pinPlace: (route: PaneRoute, serverId: String)? {
        switch route {
        case .entry(let entry):
            return (entry.route, entry.serverId)
        case .fileBrowser:
            return PaneEntries.entry(for: route).map { ($0.route, $0.serverId) }
        case .linkedFile(let target):
            return target.pinRoute.map { ($0, target.serverId) }
        default:
            return nil
        }
    }
}

extension WorkspaceLinkedFileNavTarget {
    /// The file as a pin names it, without the line a link carried; nil for a
    /// host file outside `~/`, which a pin cannot name.
    var pinRoute: PaneRoute? {
        switch kind {
        case .workspaceFile(let path, _):
            return .file(.workspace(id: workspaceId, worktree: worktreeId), path: path, line: nil)
        case .sessionFile(let path, _, let sessionId):
            return .file(.session(sessionId), path: path, line: nil)
        case .hostFile(let path, _):
            return path.hasPrefix("~/") ? .file(.host, path: path, line: nil) : nil
        }
    }
}

extension ResourceReference {
    /// The home path a `~/…` link names, as a pin stores it; nil for another
    /// kind of link, or an absolute host path, which a pin cannot name. The
    /// lookup answers with the file's real path (`/Users/…`), so the link is
    /// the only place the `~/` form survives; `found` says the lookup found
    /// the file the link names, or the `.md` the link left out.
    func pinnedHomePath(found: String) -> String? {
        guard kind == .hostFile, let path = fileCandidatePath, path.hasPrefix("~/") else { return nil }
        let foundName = (found as NSString).lastPathComponent
        let named = (path as NSString).lastPathComponent
        if foundName == named { return path }
        return foundName == named + ".md" ? path + ".md" : nil
    }
}

/// What a list resolves for a pin's row from its stores: its workspace's and its session's
/// names, and a live stream's state in words.
struct PinNames {
    var workspace: String?
    var session: String?
    /// "Live", "Not live", "Stopped", or why there is none; nil before the server's list is read.
    var streamState: String?
    /// A view's title as its server lists it (`/server/info` `chat`, `sidebar`, `serverMenu`).
    var view: String?
    /// A thing's name and kind while its lock allows them (`ThingNames`).
    var thing = ThingNames.Shown()

    static let none = Self()
}

extension Pin {
    var kind: PinKind? { PinKind(target) }

    /// Whether the server says the target is gone (or its workspace is).
    var isGone: Bool { status == .missing || status == .workspaceMissing }

    /// The label, else the target's own name.
    func displayName(_ names: PinNames = .none) -> String {
        if let label, !label.isEmpty { return label }
        return ownName(names)
    }

    /// The target's own name (`PaneRoute.placeName`).
    func ownName(_ names: PinNames = .none) -> String {
        target.placeName(names)
    }

    /// The second line, the same in every list: why it cannot open, else
    /// where it lives (`PaneRoute.placeLocation`).
    func subtitle(_ names: PinNames = .none) -> String? {
        switch status {
        case .missing: return PaneRoute.notFound
        case .workspaceMissing: return String(localized: "Workspace removed")
        case .unreadable where kind == .folders: return String(localized: "Oppi can\u{2019}t read this folder")
        case .unreadable: return String(localized: "Oppi can\u{2019}t read this file")
        case .ok, .unknown: return target.placeLocation(names)
        }
    }

    /// The pane entry this pin opens as: its route on its server.
    func paneEntry(serverId: String) -> PaneStackEntry {
        PaneStackEntry(serverId: serverId, route: target)
    }
}

extension PaneRoute {
    /// The second line of a place that is no longer there.
    static var notFound: String { String(localized: "Not found") }

    /// The place's own name: a file or folder's name (Home, or a workspace
    /// root's workspace), a session's title, a web page's host.
    func placeName(_ names: PinNames = .none) -> String {
        func last(_ path: String) -> String { (path as NSString).lastPathComponent }
        switch self {
        case .hostFiles(nil): return String(localized: "Home")
        case .hostFiles(let path?): return last(path)
        case .files(_, nil): return names.workspace ?? String(localized: "Workspace")
        case .files(_, let path?): return last(path)
        case .file(_, let path, _): return last(path)
        case .session: return names.session ?? String(localized: "Session")
        case .thread: return names.session ?? String(localized: "Thread")
        case .sessions(nil): return String(localized: "All Sessions")
        case .sessions: return names.workspace ?? String(localized: "Sessions")
        case .panel(_, let id, _, _): return names.view ?? id
        case .read(_, let url): return url
        case .browser(let url): return url.host() ?? url.absoluteString
        case .stream(let name): return name
        case .thing: return names.thing.name ?? ServerPlaceWords.thing
        case .git, .commit, .local, .unsupported: return ""
        }
    }

    /// Where the place lives, the same in every list ("Home › Books", a
    /// workspace and its folders, a worktree, a page's path). Nil where the
    /// name already says where.
    func placeLocation(_ names: PinNames = .none) -> String? {
        func folders(_ path: String) -> [String] {
            (path as NSString).deletingLastPathComponent.split(separator: "/").map(String.init)
        }
        func crumbs(_ parts: [String]) -> String { parts.joined(separator: " \u{203A} ") }
        let workspace = names.workspace ?? String(localized: "Workspace")
        switch self {
        case .hostFiles(let path?), .file(.host, let path, _):
            return crumbs([String(localized: "Home")] + folders(path).dropFirst())
        case .files(_, let path?):
            return crumbs([workspace] + folders(path))
        case .file(.workspace(_, let worktree), let path, _):
            // A worktree's id is opaque: the line names the workspace and says it is a worktree.
            return crumbs([workspace] + (worktree == nil ? [] : [String(localized: "Worktree")]) + folders(path))
        case .file(.session, let path, _):
            return crumbs([names.session ?? String(localized: "Session")] + folders(path))
        case .panel, .read:
            return names.session
        case .browser(let url):
            let path = url.path()
            return path.isEmpty || path == "/" ? nil : path
        case .stream:
            // A stream lives on its server; what its row says is its state.
            return names.streamState
        case .thing:
            return names.thing.kind
        default:
            return nil
        }
    }
}
