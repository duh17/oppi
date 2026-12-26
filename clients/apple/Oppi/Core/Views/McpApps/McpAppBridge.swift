import Foundation

/// The host's half of MCP Apps (SEP-1865, 2026-01-26) with one running view. What the view says comes in by `heard`, already
/// known to be its frame's; what it gets goes out by `post`. The view is a stranger's: what isn't here is refused, nothing it
/// says is more than data, and nothing it asks of the person happens without their own touch.
@MainActor
final class McpAppBridge {
    /// What the view is told of where it stands.
    struct Surroundings: Equatable {
        var isDark: Bool
        var isFullScreen = false
        var width: CGFloat
        /// Its room: all of it in full screen, the most it may ask for in the chat.
        var height: CGFloat
        var isDesktop = false
        /// The protocol's names for a host's colours, as CSS.
        var colors: [String: String] = [:]
    }

    /// Everything the view can bring about. Each is the app's to do, or not.
    struct Ways {
        /// One request passed on to the view's MCP server, or its state to keep.
        var ask: (McpAppRequest) async throws -> McpAppAnswer
        /// The view would like to be this tall.
        var height: (CGFloat) -> Void
        /// Asks the person about a link; whether they opened it.
        var open: (URL) async -> Bool
        /// Puts words into the message field, unsent; whether there was one.
        var draft: (String) -> Bool
        /// Shows the view over the whole screen, or in the chat again; whether it did.
        var fullScreen: (Bool) async -> Bool
    }

    private enum State { case new, greeted, running, over }

    var post: ((JSONValue) -> Void)?
    var ways: Ways?

    private let opened: McpAppOpened
    private let viewStateBytes: Int?
    /// False in a chat the person may only read, and in an archived one: the server would refuse all of it.
    private var mayAsk: Bool { opened.mayAsk ?? true }
    private let ownHost: String?
    private var surroundings: Surroundings
    private var state = State.new
    private var underWay = 0
    private var asked = 0
    private var declaredModes: [String]?

    private static let mostUnderWay = 20
    private static let longestMessage = 2 * 1024 * 1024
    private static let longestDraft = 4000
    private static let passed: Set<String> = ["tools/call", "resources/read"]

    init(opened: McpAppOpened, viewStateBytes: Int?, ownHost: String?, surroundings: Surroundings) {
        self.ownHost = ownHost
        self.opened = opened
        self.viewStateBytes = viewStateBytes
        self.surroundings = surroundings
    }

    /// Something the view posted, as JSON. `isTouched`: the person touched the view just before.
    func heard(_ text: String, isTouched: Bool) async {
        guard state != .over, text.utf8.count <= Self.longestMessage,
              let message = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).objectValue,
              message["jsonrpc"] == .string("2.0"), let method = message["method"]?.stringValue else { return }
        let params = message["params"]?.objectValue ?? [:]
        guard let id = message["id"] else { return told(method, params) }
        switch id {
        case .string, .number: break
        default: return
        }
        guard underWay < Self.mostUnderWay else { return refuse(id, -32000, "Too many requests at once.") }
        underWay += 1
        defer { underWay -= 1 }
        switch await answer(method, params, isTouched: isTouched) {
        case .success(let result): send(["jsonrpc": .string("2.0"), "id": id, "result": result])
        case .failure(let failure): refuse(id, failure.code, failure.message)
        }
    }

    /// The look, the size or the place is another.
    func stand(_ change: (inout Surroundings) -> Void) {
        var next = surroundings
        change(&next)
        guard next != surroundings else { return }
        let before = context(surroundings), now = context(next)
        surroundings = next
        let changed = now.filter { before[$0.key] != $0.value }
        guard state == .running, !changed.isEmpty else { return }
        tell("ui/notifications/host-context-changed", changed)
    }

    /// Tells the view that it ends, so that it can keep what it has. It has a moment, and no answer is waited for.
    func end() {
        if state == .running {
            send(["jsonrpc": .string("2.0"), "id": .string("teardown"), "method": .string("ui/resource-teardown"), "params": .object(["reason": .string("It is out of sight.")])])
        }
        state = .over
        ways = nil
    }

    private func told(_ method: String, _ params: [String: JSONValue]) {
        switch method {
        case "ui/notifications/initialized" where state == .greeted:
            state = .running
            tell("ui/notifications/tool-input", ["arguments": opened.arguments])
            tell("ui/notifications/tool-result", opened.result.objectValue ?? [:])
        case "ui/notifications/size-changed":
            if let height = params["height"]?.numberValue, height.isFinite, height > 0 { ways?.height(CGFloat(height)) }
        default: break
        }
    }

    private typealias Answer = Result<JSONValue, McpAppAnswer.Failure>
    private func no(_ code: Int, _ message: String) -> Answer { .failure(.init(code: code, message: message)) }
    private static let done = JSONValue.object([:])

    private func answer(_ method: String, _ params: [String: JSONValue], isTouched: Bool) async -> Answer {
        if method == "ping" { return .success(Self.done) }
        if method == "ui/initialize" {
            if state == .new { state = .greeted }
            declaredModes = params["appCapabilities"]?.objectValue?["availableDisplayModes"]?.arrayValue?.compactMap(\.stringValue)
            return .success(greeting)
        }
        guard state == .running, let ways else { return no(-32000, "This view hasn't said that it is ready.") }
        if mayAsk, Self.passed.contains(method) || (method == "ui/set-view-state" && viewStateBytes != nil) {
            asked += 1
            do {
                return try await ways.ask(McpAppRequest(id: asked, method: method, params: .object(params))).result
            } catch {
                return no(-32603, "This didn't work. Try again.")
            }
        }
        switch method {
        case "ui/open-link":
            // Short enough that the person reads it whole.
            guard let text = params["url"]?.stringValue, text.utf8.count <= 1000, let url = URL(string: text),
                  ["https", "http"].contains(url.scheme?.lowercased()), url.user() == nil, url.password() == nil,
                  let host = url.host(), McpAppReach.isPublic(host, ownHost: ownHost) else {
                return no(-32602, "Invalid URL")
            }
            guard isTouched else { return no(-32000, "A link opens only when the person taps it.") }
            return await ways.open(url) ? .success(Self.done) : no(-32000, "Link opening denied by user")
        case "ui/message":
            guard isTouched else { return no(-32000, "A message starts only with a tap.") }
            guard let words = Self.words(params["content"]) else { return no(-32602, "Only text can be put into a message here.") }
            return ways.draft(words) ? .success(Self.done) : no(-32000, "Message sending denied")
        case "ui/request-display-mode":
            let asked = params["mode"]?.stringValue
            let isAllowed = declaredModes?.contains(asked ?? "") ?? true
            if isAllowed, asked == "fullscreen" || asked == "inline", (asked == "fullscreen") != surroundings.isFullScreen, isTouched {
                if await ways.fullScreen(asked == "fullscreen") { return .success(.object(["mode": .string(asked ?? "")])) }
            }
            return .success(.object(["mode": .string(mode(surroundings))]))
        default:
            return no(-32601, "This host doesn't do that.")
        }
    }

    /// The text of a message's content, one block or a list of them; nil when there is anything else, nothing or too much.
    private static func words(_ content: JSONValue?) -> String? {
        let blocks = content?.arrayValue ?? content.map { [$0] } ?? []
        let texts = blocks.compactMap { $0.objectValue?["type"] == .string("text") ? $0.objectValue?["text"]?.stringValue : nil }
        let text = texts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return texts.count == blocks.count && !text.isEmpty && text.count <= longestDraft ? text : nil
    }

    // MARK: What it is told

    private func mode(_ now: Surroundings) -> String { now.isFullScreen ? "fullscreen" : "inline" }

    private func context(_ now: Surroundings) -> [String: JSONValue] {
        let width = JSONValue.number(now.width.rounded()), height = JSONValue.number(now.height.rounded())
        return [
            "theme": .string(now.isDark ? "dark" : "light"),
            "displayMode": .string(mode(now)),
            "containerDimensions": .object(now.isFullScreen ? ["width": width, "height": height] : ["width": width, "maxHeight": height]),
            "styles": .object(["variables": .object(now.colors.mapValues(JSONValue.string))]),
        ]
    }

    private var greeting: JSONValue {
        var capabilities: [String: JSONValue] = [
            "openLinks": Self.done, "message": .object(["text": Self.done]),
        ]
        var context = context(surroundings)
        context["toolInfo"] = .object(["tool": opened.tool])
        context["availableDisplayModes"] = .array([.string("inline"), .string("fullscreen")])
        context["locale"] = .string(Locale.current.identifier(.bcp47))
        context["timeZone"] = .string(TimeZone.current.identifier)
        context["platform"] = .string(surroundings.isDesktop ? "desktop" : "mobile")
        context["deviceCapabilities"] = .object(["touch": .bool(!surroundings.isDesktop), "hover": .bool(surroundings.isDesktop)])
        if mayAsk {
            capabilities["serverTools"] = Self.done
            capabilities["serverResources"] = Self.done
        }
        if let viewStateBytes {
            capabilities["viewState"] = .object(mayAsk ? ["maxBytes": .number(Double(viewStateBytes))] : ["readOnly": .bool(true)])
            context["viewState"] = opened.viewState
        }
        return .object([
            "protocolVersion": .string(McpAppsCapability.hosted),
            "hostInfo": .object(["name": .string("Oppi"), "version": .string("1")]),
            "hostCapabilities": .object(capabilities),
            "hostContext": .object(context),
        ])
    }

    private func tell(_ method: String, _ params: [String: JSONValue]) {
        send(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)])
    }
    private func refuse(_ id: JSONValue, _ code: Int, _ message: String) {
        send(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
    }
    private func send(_ message: [String: JSONValue]) {
        guard state != .over else { return }
        post?(.object(message))
    }
}
