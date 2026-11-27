import Foundation

// MARK: - Shared Workspace File URL Helpers

enum WorkspaceFileURL {
    /// Build the client-local workspace-file identity URL
    /// `{base}/workspaces/{workspaceID}/raw/{path}`. It is a cache and routing
    /// key, never requested: the server has no such route, and bytes come from
    /// `/files/current`.
    ///
    /// `worktreeId` uses the same query name as `APIClient` workspace fetches.
    /// Nil, blank, and `main` omit the query so main-checkout URLs keep their
    /// historical identity.
    static func make(baseURL: URL, workspaceID: String, filePath: String, worktreeId: String? = nil) -> URL? {
        guard !workspaceID.isEmpty else { return nil }
        let normalizedPath = filePath.hasPrefix("/") ? String(filePath.dropFirst()) : filePath
        guard !normalizedPath.isEmpty else { return nil }

        let url = baseURL
            .appendingPathComponent("workspaces")
            .appendingPathComponent(workspaceID)
            .appendingPathComponent("raw")
            .appendingPathComponent(normalizedPath)
        guard let queryItem = worktreeQueryItem(worktreeId) else { return url }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.queryItems = [queryItem]
        return components.url ?? url
    }

    /// Parse the workspace-file identity URL `{base}/workspaces/{workspaceID}/raw/{path}`.
    /// Also accepts legacy `/files/` URLs from older transcript renders.
    static func parse(_ url: URL) -> (workspaceID: String, filePath: String, worktreeId: String?)? {
        let components = url.pathComponents

        guard let workspaceIndex = components.firstIndex(of: "workspaces"),
              components.count > workspaceIndex + 1 else {
            return nil
        }

        let workspaceID = components[workspaceIndex + 1]
        guard !workspaceID.isEmpty else { return nil }

        let routeSearchStart = workspaceIndex + 2
        guard routeSearchStart < components.count,
              let routeIndex = components[routeSearchStart..<components.count].firstIndex(where: { $0 == "raw" || $0 == "files" }),
              components.count > routeIndex + 1 else {
            return nil
        }

        let filePath = components[(routeIndex + 1)...].joined(separator: "/")
        guard !filePath.isEmpty else { return nil }

        return (workspaceID: workspaceID, filePath: filePath, worktreeId: worktreeId(from: url))
    }

    /// Same query name as `APIClient.workspaceWorktreeQueryItems`. Nil, blank,
    /// and `main` omit the item so cache identity matches the implicit checkout.
    private static func worktreeQueryItem(_ worktreeId: String?) -> URLQueryItem? {
        let trimmed = worktreeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != "main" else { return nil }
        return URLQueryItem(name: "worktreeId", value: trimmed)
    }

    private static func worktreeId(from url: URL) -> String? {
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "worktreeId" })?
            .value
        return worktreeQueryItem(value)?.value
    }
}

enum SessionFileURL {
    private static let scheme = "oppi-session-file"

    /// Build a client-local URL that encodes a session-scoped file fetch.
    static func make(workspaceID: String, sessionID: String, filePath: String) -> URL? {
        guard !workspaceID.isEmpty, !sessionID.isEmpty, !filePath.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = scheme
        components.host = "session-file"
        components.path = "/\(workspaceID)/\(sessionID)"
        components.queryItems = [
            URLQueryItem(name: "path", value: filePath),
        ]
        return components.url
    }

    /// Parse a client-local `oppi-session-file://...` URL.
    static func parse(_ url: URL) -> (workspaceID: String, sessionID: String, filePath: String)? {
        guard url.scheme == scheme else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 2 else { return nil }
        let workspaceID = components[0]
        let sessionID = components[1]
        guard !workspaceID.isEmpty, !sessionID.isEmpty,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let filePath = query.queryItems?.first(where: { $0.name == "path" })?.value,
              !filePath.isEmpty else {
            return nil
        }
        return (workspaceID: workspaceID, sessionID: sessionID, filePath: filePath)
    }
}

/// Client-local identity URL for an owner-host image. It is never requested
/// directly: the bytes come from an authenticated full-byte GET on the
/// host-origin current-file read. Distinct from workspace/session file URLs so
/// sandbox remapping can reuse the AV host-file route instead of pretending
/// the image is a workspace path.
///
/// Cache identity includes server and route context so `/tmp/a.png` from
/// two servers or two sessions cannot share NativeMarkdownImageView's cache.
enum HostFileURL {
    private static let scheme = "oppi-host-file"

    static func make(
        filePath: String,
        serverID: String? = nil,
        serverBaseURL: URL? = nil,
        workspaceID: String? = nil,
        sessionID: String? = nil,
        worktreeId: String? = nil
    ) -> URL? {
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = scheme
        components.host = "host-file"
        var items = [URLQueryItem(name: "path", value: path)]
        if let server = scopedQueryValue(serverID) ?? scopedQueryValue(serverBaseURL?.absoluteString) {
            items.append(URLQueryItem(name: "server", value: server))
        }
        if let workspaceID = scopedQueryValue(workspaceID) {
            items.append(URLQueryItem(name: "workspaceID", value: workspaceID))
        }
        if let sessionID = scopedQueryValue(sessionID) {
            items.append(URLQueryItem(name: "sessionID", value: sessionID))
        }
        if let worktreeId = scopedQueryValue(worktreeId), worktreeId != "main" {
            items.append(URLQueryItem(name: "worktreeId", value: worktreeId))
        }
        components.queryItems = items
        return components.url
    }

    static func parse(_ url: URL) -> String? {
        guard url.scheme == scheme,
              url.host == "host-file",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = query.queryItems?.first(where: { $0.name == "path" })?.value
        else {
            return nil
        }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func scopedQueryValue(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
