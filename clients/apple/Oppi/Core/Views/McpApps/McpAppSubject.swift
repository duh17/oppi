import UIKit

/// How a chat reaches the views of its MCP servers' tools. Closures, so the view layer knows no connection.
struct McpAppAccess {
    /// The paired server's fingerprint: a person allows an MCP server on one paired server.
    let serverID: String
    let sessionID: String
    /// The paired server's host, which no page may name.
    let ownHost: String?
    let viewStateBytes: Int?
    let open: @MainActor (_ app: String) async throws -> McpAppOpened
    let send: @MainActor (_ app: String, _ request: McpAppRequest) async throws -> McpAppAnswer
}

/// The view of one call of a chat: its page, read anew at each start, behind the person's yes.
struct McpAppSubject: LivePageSubject {
    let ref: McpAppRef
    let access: McpAppAccess
    /// Puts words into the chat's message field.
    let draft: (String) -> Bool
    var consent = McpAppConsent.device

    var page: LivePageID { LivePageID(app: ref.id, session: access.sessionID, server: access.serverID) }
    var title: String { ref.server.name }
    var icon: IconRole { .entityMcpServer }
    var size: MarkdownEmbedSize? { nil }
    /// The page of a call is asked for again at each start, never compared.
    func currentRevision() async -> Int? { nil }

    func makeHost() async throws -> LivePageHost {
        let (opened, page) = try await loaded()
        let grant = McpAppConsent.Grant(serverID: access.serverID, mcpServer: opened.server.id, name: opened.server.name, hosts: page.reach.hosts)
        guard consent.allows(grant) else { throw Self.question(grant, host: opened.server.host, consent: consent) }
        let bridge = McpAppBridge(
            opened: opened, viewStateBytes: access.viewStateBytes, ownHost: access.ownHost,
            surroundings: .init(isDark: false, width: 320, height: LivePageHeight.most, isDesktop: ProcessInfo.processInfo.isMacCatalystApp)
        )
        let host = LivePageHost(app: page.html, reach: page.reach, bridge: bridge, title: title)
        let app = ref.id
        bridge.ways = .init(
            // Withdrawn meanwhile, or the lock closed: nothing more goes out.
            ask: { [access, consent] request in
                guard consent.allows(grant), !AppLockService.shared.isLocked else { throw LivePageRefusal(words: "") }
                return try await access.send(app, request)
            },
            height: { [weak host] in host?.onEvent?(.asked($0)) },
            open: { [weak host] in await host?.open($0) ?? false },
            draft: { [weak host] words in
                guard let host, host.onDraft?(words) == true else { return false }
                // The words wait in the chat, so that is where the person goes.
                Task { [weak host] in _ = await host?.onFullScreen?(false) }
                return true
            },
            fullScreen: { [weak host] in await host?.onFullScreen?($0) ?? false }
        )
        return host
    }

    func took(_ host: LivePageHost) { host.onDraft = draft }

    struct Page: Equatable {
        let html: String
        let reach: McpAppReach
    }

    private func loaded() async throws -> (McpAppOpened, Page) {
        let opened: McpAppOpened
        let answer: McpAppAnswer
        do {
            opened = try await access.open(ref.id)
            answer = try await access.send(ref.id, McpAppRequest(id: 0, method: "resources/read", params: .object(["uri": .string(ref.resourceUri)])))
        } catch let APIError.server(status, _) where status == 404 {
            throw LivePageRefusal(words: String(localized: "This view isn\u{2019}t there any more."))
        } catch let APIError.codedServer(status, _, _) where status == 404 {
            throw LivePageRefusal(words: String(localized: "This view isn\u{2019}t there any more."))
        }
        switch answer.result {
        case .success(let result): return (opened, try Self.page(result, ownHost: access.ownHost))
        case .failure(let failure): throw LivePageRefusal(words: String(failure.message.prefix(300)))
        }
    }

    /// The page in a `resources/read` result: one HTML document of this protocol's kind, as text or base64. It is the only
    /// entry there is, so that what is checked, asked about and shown can't be three different ones.
    static func page(_ result: JSONValue, ownHost: String?) throws -> Page {
        // A server that renamed its page answers with the one of now, so the address isn't compared.
        guard let contents = result.objectValue?["contents"]?.arrayValue, contents.count == 1, let content = contents[0].objectValue,
              content["mimeType"]?.stringValue?.replacingOccurrences(of: " ", with: "").lowercased() == McpAppsCapability.mimeType else {
            throw LivePageError.unreadable
        }
        let html = content["text"]?.stringValue
            ?? content["blob"]?.stringValue.flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
        guard let html else { throw LivePageError.unreadable }
        guard html.utf8.count <= LivePageContent.maxBytes else { throw LivePageError.tooLarge }
        let csp = content["_meta"]?.objectValue?["ui"]?.objectValue?["csp"]
        do {
            return Page(html: html, reach: try McpAppReach(csp: csp, ownHost: ownHost))
        } catch {
            let words = switch error {
            case .entry(let entry): String(localized: "This view asks to reach \u{201C}\(String(entry.prefix(80)))\u{201D}, which Oppi doesn\u{2019}t allow.")
            case .tooMany: String(localized: "This view asks to reach too many places.")
            case .frames: String(localized: "This view puts other websites into itself, which Oppi doesn\u{2019}t show.")
            case .malformed: String(localized: "This view doesn\u{2019}t say properly what it reaches.")
            }
            throw LivePageRefusal(words: words)
        }
    }

    /// `host`: the MCP server's own, since anybody can call a server what they like.
    private static func question(_ grant: McpAppConsent.Grant, host: String?, consent: McpAppConsent) -> LivePageQuestion {
        let gets = String(localized: "Its views get what the agent asked this server and its answer, your language, time zone and the app\u{2019}s look. They may ask that server for more, by what the server says only reads.")
        let reach = grant.hosts.isEmpty
            ? String(localized: "They may send nothing to any website.")
            : String(localized: "They may send it to \(grant.hosts.formatted(.list(type: .and))).")
        return LivePageQuestion(
            title: String(localized: "Show views of \u{201C}\(grant.name)\u{201D} in your chats?"),
            message: [host.map { String(localized: "The server is at \($0).") }, gets, reach].compactMap(\.self).joined(separator: " "),
            isAllowed: { consent.allows(grant) },
            allow: { consent.allow(grant) }
        )
    }
}

extension McpAppBridge {
    /// The app's look under the protocol's names for a host's colours.
    static func colors(_ palette: ThemeUIKitPalette) -> [String: String] {
        let named: [(String, UIColor)] = [
            ("--color-background-primary", palette.bgHighlight), ("--color-background-secondary", palette.bg),
            ("--color-text-primary", palette.fg), ("--color-text-secondary", palette.fgDim),
            ("--color-text-info", palette.blue), ("--color-ring-primary", palette.blue),
            ("--color-border-primary", palette.fgDim.withAlphaComponent(0.25)),
        ]
        var values = Dictionary(uniqueKeysWithValues: named.map { ($0.0, css($0.1)) })
        values["--font-sans"] = "-apple-system, system-ui, sans-serif"
        return values
    }

    private static func css(_ color: UIColor) -> String {
        var (red, green, blue, alpha) = (CGFloat.zero, CGFloat.zero, CGFloat.zero, CGFloat.zero)
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func byte(_ part: CGFloat) -> Int { Int((min(max(part, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x%02x", byte(red), byte(green), byte(blue), byte(alpha))
    }
}
