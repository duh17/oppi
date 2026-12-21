import Foundation

// The HTTP and WebSocket route table `DeviceHostServer` dispatches through. Kept beside the
// host so both share the actor's nested route vocabulary without growing `DeviceHostServer.swift`
// past the source line budget.
extension DeviceHostServer {
    // MARK: - Route Table

    /// One route the host answers. `pattern` is slash-separated with `:name` for one segment
    /// and a trailing `*` for any remaining segments (including none).
    struct Route: Equatable, Sendable {
        enum Transport: String, Sendable {
            case http
            case webSocket
        }

        enum Method: Equatable, Sendable {
            case exact(String)
            case any

            var label: String {
                switch self {
                case .exact(let method): method
                case .any: "ANY"
                }
            }
        }

        enum Handler: Equatable, Sendable {
            case health, serverInfo, providerQuotas, listWorkspaces, createWorkspace, updateWorkspace,
                 deleteWorkspace, setDefaultModel, skills, hostDirectories, hostPathStatus, recentSessions,
                 getSession, sessionDialogs, worktrees, attention, sessionBuckets, listSessions, createSession,
                 getWorkspaceSession, deleteSession, tracePage, sessionEvents, stopSession, command, listDirectory,
                 fileIndex, currentFile, currentFileSidecars, builtInPlugin, devicePi, appEventsStream, sessionStream
        }

        let transport: Transport
        let method: Method
        let pattern: String
        let handler: Handler

        func matches(method: String?, segments: [String]) -> Bool {
            switch self.method {
            case .exact(let expected):
                guard method == expected else { return false }
            case .any:
                break
            }
            var index = 0
            for part in pattern.split(separator: "/").map(String.init) {
                if part == "*" { return true }
                guard index < segments.count else { return false }
                if !part.hasPrefix(":") && part != segments[index] {
                    return false
                }
                index += 1
            }
            return index == segments.count
        }
    }

    /// Every HTTP and WebSocket route the host answers. The dispatcher matches requests only
    /// through this table; `DeviceHostRouteSurfaceTests` pins it, so a new phone route is a
    /// deliberate edit there too.
    static let routeTable: [Route] = [
        Route(transport: .http, method: .exact("GET"), pattern: "/health", handler: .health),
        Route(transport: .http, method: .exact("GET"), pattern: "/server/info", handler: .serverInfo),
        Route(transport: .http, method: .exact("GET"), pattern: "/server/provider-quotas", handler: .providerQuotas),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces", handler: .listWorkspaces),
        Route(transport: .http, method: .exact("POST"), pattern: "/workspaces", handler: .createWorkspace),
        Route(transport: .http, method: .exact("PUT"), pattern: "/workspaces/:wid", handler: .updateWorkspace),
        Route(transport: .http, method: .exact("DELETE"), pattern: "/workspaces/:wid", handler: .deleteWorkspace),
        Route(transport: .http, method: .exact("PUT"), pattern: "/server/resources/pi/default-model", handler: .setDefaultModel),
        Route(transport: .http, method: .exact("GET"), pattern: "/skills", handler: .skills),
        Route(transport: .http, method: .exact("GET"), pattern: "/host/directories", handler: .hostDirectories),
        Route(transport: .http, method: .exact("GET"), pattern: "/host/path/status", handler: .hostPathStatus),
        Route(transport: .http, method: .exact("GET"), pattern: "/sessions/recent", handler: .recentSessions),
        Route(transport: .http, method: .exact("GET"), pattern: "/sessions/:sid", handler: .getSession),
        Route(transport: .http, method: .exact("GET"), pattern: "/sessions/:sid/dialogs", handler: .sessionDialogs),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/worktrees", handler: .worktrees),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/attention", handler: .attention),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/session-buckets", handler: .sessionBuckets),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/sessions", handler: .listSessions),
        Route(transport: .http, method: .exact("POST"), pattern: "/workspaces/:wid/sessions", handler: .createSession),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/sessions/:sid", handler: .getWorkspaceSession),
        Route(transport: .http, method: .exact("DELETE"), pattern: "/workspaces/:wid/sessions/:sid", handler: .deleteSession),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/sessions/:sid/trace-page", handler: .tracePage),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/sessions/:sid/events", handler: .sessionEvents),
        Route(transport: .http, method: .exact("POST"), pattern: "/workspaces/:wid/sessions/:sid/stop", handler: .stopSession),
        Route(transport: .http, method: .exact("POST"), pattern: "/workspaces/:wid/sessions/:sid/command", handler: .command),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/contents/*", handler: .listDirectory),
        Route(transport: .http, method: .exact("GET"), pattern: "/workspaces/:wid/paths", handler: .fileIndex),
        Route(transport: .http, method: .exact("GET"), pattern: "/files/current", handler: .currentFile),
        Route(transport: .http, method: .exact("HEAD"), pattern: "/files/current", handler: .currentFile),
        Route(transport: .http, method: .exact("GET"), pattern: "/files/current/sidecars", handler: .currentFileSidecars),
        Route(transport: .http, method: .exact("GET"), pattern: "/server/resources/extensions", handler: .builtInPlugin),
        Route(transport: .http, method: .exact("GET"), pattern: "/server/resources/extensions/:id", handler: .builtInPlugin),
        Route(transport: .http, method: .exact("PUT"), pattern: "/server/resources/extensions/:id/enabled", handler: .builtInPlugin),
        Route(transport: .http, method: .any, pattern: "/provider-auth/*", handler: .devicePi),
        Route(transport: .http, method: .exact("GET"), pattern: "/models", handler: .devicePi),
        Route(transport: .http, method: .any, pattern: "/model-jobs/*", handler: .devicePi),
        Route(transport: .http, method: .exact("GET"), pattern: "/model-endpoints", handler: .devicePi),
        Route(transport: .http, method: .exact("POST"), pattern: "/model-endpoints/probe", handler: .devicePi),
        Route(transport: .http, method: .exact("PUT"), pattern: "/model-endpoints/:id", handler: .devicePi),
        Route(transport: .http, method: .exact("DELETE"), pattern: "/model-endpoints/:id", handler: .devicePi),
        Route(transport: .webSocket, method: .any, pattern: "/app/events/stream", handler: .appEventsStream),
        Route(transport: .webSocket, method: .any, pattern: "/workspaces/:wid/sessions/:sid/stream", handler: .sessionStream),
    ]

    static func matchRoute(transport: Route.Transport, method: String?, segments: [String]) -> Route? {
        routeTable.first { $0.transport == transport && $0.matches(method: method, segments: segments) }
    }

}
