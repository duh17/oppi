import Foundation

struct ExtensionSurfaceLinkContext: Equatable {
    var serverID: String? = nil
    var workspaceID: String? = nil
    var sessionID: String? = nil

    static let empty = Self()

    /// Markdown a surface paints binds the session/workspace identity so wiki
    /// links become the same resource references assistant prose produces.
    var markdownResourceAccess: MarkdownResourceAccess {
        MarkdownResourceAccess(identity: .init(
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID
        ))
    }
}

/// What an extension surface's link tap does: open a request through the app
/// opener, or consume a link to the current chat. `nil` is unhandled.
enum ExtensionSurfaceLinkOutcome: Equatable {
    case open(AppOpenRequest)
    case ignore

    var request: AppOpenRequest? {
        guard case .open(let request) = self else { return nil }
        return request
    }
}

@MainActor
enum ExtensionSurfaceLinkRouting {
    static func outcome(
        for url: URL,
        serverID: String?,
        workspaceID: String?,
        currentSessionId: String
    ) -> ExtensionSurfaceLinkOutcome? {
        guard var request = MarkdownLinkInteractionSupport.classify(
            url,
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: currentSessionId
        ) else {
            // A non-HTTP scheme (mailto:, tel:, another app's URL) has no
            // in-app destination, but the surface still consumes the tap, so it
            // goes to the system through the opener. A scheme-less path stays
            // unhandled.
            if let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
                return .open(.system(url))
            }
            return nil
        }
        guard case .session(var open) = request else {
            return .open(request)
        }
        if open.workspaceId == nil {
            open.workspaceId = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            request = .session(open)
        }
        // A link to the chat it appears in changes nothing.
        if open.sessionId == currentSessionId {
            return .ignore
        }
        return .open(request)
    }

    static func accessibilityHint(for outcome: ExtensionSurfaceLinkOutcome?) -> String? {
        guard let outcome else { return nil }
        switch outcome {
        case .ignore:
            return nil
        case .open(let request):
            switch request {
            case .session, .sessionPrefix:
                return "Opens the related session"
            case .thread:
                return "Opens the session's thread"
            case .webLink:
                return "Opens the web page"
            case .consentLink:
                return "Opens the page in your browser"
            case .fileLink, .resourceReference, .sessionFile:
                return "Opens the file"
            case .invite, .createWorkspace, .terminal, .pane, .pinned:
                return "Opens the link"
            case .invalidLink, .unsupportedLink:
                return nil
            case .quickSession, .pairing, .serverExtensions, .serverModelProviders, .system:
                return nil
            }
        }
    }
}
