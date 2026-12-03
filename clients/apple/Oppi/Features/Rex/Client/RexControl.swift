import Foundation
import Synchronization

/// Rex's control connection (`/api/control`, `rex.control.v1`) over a
/// `RexSocket`: one hello, then JSON requests matched to their responses by
/// id. Events go to `onEvent` when one is set, and are skipped otherwise.
///
/// Thread-safe: `receive` runs on the socket's thread, requests on any task.
final class RexControl: Sendable {
    /// The newest API revision this client is written for. Rex answers with
    /// the newest revision both sides speak (`negotiatedRevision`), down to
    /// `minimumRevision`, and translates every message to that revision's
    /// shapes. Every change from 7 to 24 adds a method, a field, or an event,
    /// so nothing this client reads changes shape across them; what it uses
    /// from later revisions fails soft on an older Rex (`method_not_found`,
    /// an event that never comes). `dev/rex.md` says how to check a new Rex.
    static let apiRevision = 24
    /// The oldest revision this client still works with.
    static let minimumRevision = 7
    /// The revision that added terminal uploads (`upload_begin`).
    static let uploadRevision = 11
    /// No Rex request this client makes takes long; one with no answer by
    /// then is abandoned, and a late answer is dropped.
    static let requestTimeout: Duration = .seconds(15)

    private struct State {
        var socket: (any RexSocket)?
        var nextID = 0
        /// A result that arrived before its caller waited for it.
        var early: [String: Result<Data, any Error>] = [:]
        var waiting: [String: CheckedContinuation<Data, any Error>] = [:]
        /// Requests given up on, and why; an answer that comes later is dropped.
        var abandoned: [String: any Error] = [:]
        var ended: (any Error)?
        var onEnd: (@Sendable (any Error) -> Void)?
        var onEvent: (@Sendable ([String: Any]) -> Void)?
        var reconnectToken: String?
        var resumed = false
        var negotiatedRevision: Int?
        var serverRevision: Int?
    }

    private static let welcomeID = "welcome"
    private let state = Mutex(State())
    private let timeout: Duration

    init(requestTimeout: Duration = RexControl.requestTimeout) {
        timeout = requestTimeout
    }

    /// Where requests go: the socket whose events reach `receive`.
    func attach(_ socket: any RexSocket) { state.withLock { $0.socket = socket } }

    /// Closes the socket; the connection ends when it reports its end.
    func close() { state.withLock { $0.socket }?.close() }

    /// Called once when the connection ends, with why.
    func onEnd(_ handler: @escaping @Sendable (any Error) -> Void) {
        let ended = state.withLock { state -> (any Error)? in
            state.onEnd = handler
            return state.ended
        }
        if let ended { handler(ended) }
    }

    /// Called for every server event, as Rex framed it (`{"type":"event","seq":…,"payload":{…}}`),
    /// on the socket's thread and in the order Rex sent them. A single pane
    /// does not set one: the connection only receives events once it has
    /// attached to a session or to the whole server.
    func onEvent(_ handler: @escaping @Sendable ([String: Any]) -> Void) {
        state.withLock { $0.onEvent = handler }
    }

    /// Says hello on the attached socket. Returns once Rex welcomed this
    /// client, within `timeout` (the request timeout by default).
    /// `reconnectToken`, the newest one an earlier welcome gave, asks Rex to
    /// continue that client (`resumed`): Rex keeps a client whose connection
    /// dropped without a close frame for a grace period, still attached to its
    /// sessions and owning its panes. The token is a secret, never logged.
    func open(timeout: Duration? = nil, reconnectToken: String? = nil) async throws {
        var hello: [String: Any] = [
            "type": "hello",
            "api_revision": Self.apiRevision,
            "api_min_revision": Self.minimumRevision,
            "client": ["kind": "app", "platform": "ios", "name": "Oppi"],
        ]
        if let reconnectToken { hello["reconnect_token"] = reconnectToken }
        _ = try await exchange(id: Self.welcomeID, message: try Self.json(hello), timeout: timeout ?? self.timeout)
    }

    /// The token a later hello continues this client with: the newest welcome's.
    var reconnectToken: String? { state.withLock { $0.reconnectToken } }
    /// Rex continued an earlier client (`open(reconnectToken:)`): its sessions,
    /// panes, and ownership are as that client left them; only the events sent
    /// while it was away are lost.
    var resumed: Bool { state.withLock { $0.resumed } }
    /// The API revision Rex chose for this connection in its welcome; nil
    /// before the welcome, or from a Rex that does not say.
    var negotiatedRevision: Int? { state.withLock { $0.negotiatedRevision } }
    /// The newest API revision the Rex server speaks, from its welcome
    /// (`api_server_revision`); nil from a Rex that does not say.
    var serverRevision: Int? { state.withLock { $0.serverRevision } }

    /// Requests Rex sends to one client to do something for another: show a
    /// script's question (`rex.ui`, revision 17 and later), perform one of its
    /// actions, or make a call on another server. Oppi does none of them, and
    /// says so at once, as Rex asks: unanswered, the asker would wait out its
    /// timeout, up to an hour for a question.
    static let declinedRequests: Set<String> = [
        "client_prompt_requested", "client_perform_requested", "client_call_requested",
    ]

    /// Calls a method and returns its result's JSON.
    func call(_ method: String, _ payload: [String: Any]) async throws -> Data {
        let id = state.withLock { state -> String in
            state.nextID += 1
            return String(state.nextID)
        }
        let request = try Self.json(["type": "request", "id": id, "method": method, "payload": payload])
        return try await exchange(id: id, message: request, timeout: timeout)
    }

    /// `block.close`: ends one pane's program and takes the pane out of its
    /// session, as the Rex screen's Close Pane does. A session that loses its
    /// last pane stays, with no panes.
    func closeBlock(_ blockID: String, in sessionID: String) async throws {
        _ = try await call("block.close", ["session_id": sessionID, "block_id": blockID])
    }

    /// Feeds what the socket reports. Its end ends the connection, with its reason.
    func receive(_ event: RexSocketEvent) {
        switch event {
        case .message(let message): handle(message)
        case .ended(let error): end(error)
        case .writable: break
        }
    }

    private func handle(_ message: RexSocketMessage) {
        switch message {
        case .text(let text):
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let type = object["type"] as? String else { return }
            switch type {
            case "welcome":
                let client = object["client"] as? [String: Any]
                state.withLock { state in
                    state.reconnectToken = client?["reconnect_token"] as? String
                    state.resumed = client?["resumed"] as? Bool ?? false
                    state.negotiatedRevision = object["api_revision"] as? Int
                    state.serverRevision = object["api_server_revision"] as? Int
                }
                resolve(Self.welcomeID, .success(Data()))
            case "response":
                guard let id = object["id"] as? String else { return }
                if let error = object["error"] as? [String: Any] {
                    resolve(id, .failure(RexClientError.refused(
                        code: error["code"] as? String ?? "",
                        message: error["message"] as? String ?? "an unexplained error"
                    )))
                } else {
                    let payload = object["payload"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
                    resolve(id, .success(payload ?? Data("{}".utf8)))
                }
            case "event":
                if let event = object["payload"] as? [String: Any], let type = event["type"] as? String,
                   Self.declinedRequests.contains(type) {
                    decline(event["payload"] as? [String: Any])
                    return
                }
                state.withLock { $0.onEvent }?(object)
            default:
                break
            }
        case .close(let code, let reason):
            // Rex closes a hello it shares no revision with by 1008, naming the
            // side to update.
            if code == 1008, reason.hasPrefix("no common API revision") {
                end(RexClientError.incompatible(reason))
            } else {
                end(RexClientError.connectionClosed)
            }
        case .binary:
            break
        }
    }

    /// Answers a request in `declinedRequests` with `not_supported`, which takes
    /// this client out of a question other apps may still show.
    private func decline(_ request: [String: Any]?) {
        guard let callID = request?["call_id"] as? String else { return }
        Task { [weak self] in
            _ = try? await self?.call("client.reply", [
                "call_id": callID,
                "error": ["code": "not_supported", "message": "Oppi does not show Rex prompts or perform Rex actions."],
            ])
        }
    }

    /// Sends `message`, then waits for the result filed under `id`, at most
    /// `timeout`.
    private func exchange(id: String, message: Data, timeout: Duration) async throws -> Data {
        let socket = try state.withLock { state -> any RexSocket in
            if let ended = state.ended { throw ended }
            guard let socket = state.socket else { throw RexClientError.connectionClosed }
            return socket
        }
        try await socket.send(.text(String(decoding: message, as: UTF8.self)))
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.abandon(id, RexClientError.timedOut)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<Data, any Error>? in
                if let result = state.early.removeValue(forKey: id) { return result }
                // Kept until the late answer arrives, so `resolve` drops it.
                if let reason = state.abandoned[id] { return .failure(reason) }
                if let ended = state.ended { return .failure(ended) }
                state.waiting[id] = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    private func resolve(_ id: String, _ result: Result<Data, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
            if let waiter = state.waiting.removeValue(forKey: id) { return waiter }
            // Given up on: the caller already has its answer.
            if state.abandoned.removeValue(forKey: id) == nil { state.early[id] = result }
            return nil
        }
        waiter?.resume(with: result)
    }

    /// Gives up on one request, whether or not its caller is waiting yet. Its
    /// answer, should it come, is dropped (`resolve`).
    private func abandon(_ id: String, _ reason: any Error) {
        let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
            guard state.early[id] == nil else { return nil }
            state.abandoned[id] = reason
            return state.waiting.removeValue(forKey: id)
        }
        waiter?.resume(throwing: reason)
    }

    private func end(_ error: any Error) {
        let (waiters, handler) = state.withLock { state -> ([CheckedContinuation<Data, any Error>], (@Sendable (any Error) -> Void)?) in
            guard state.ended == nil else { return ([], nil) }
            state.ended = error
            defer { state.waiting.removeAll() }
            return (Array(state.waiting.values), state.onEnd)
        }
        for waiter in waiters { waiter.resume(throwing: error) }
        handler?(error)
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}
