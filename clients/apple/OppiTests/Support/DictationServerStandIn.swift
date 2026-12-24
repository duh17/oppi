import CryptoKit
import Foundation
import Network
import Synchronization
@testable import Oppi

/// A stand-in transcription server on this device's loopback, written from OpenAI's documented
/// API: `/v1/models`, `/v1/audio/transcriptions` and a transcription session on `/v1/realtime`.
/// It answers what a test says and keeps every request and session event, so a test reads what
/// really went over the wire.
final class DictationServerStandIn: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
        var key: String? { headers["authorization"] }
    }

    struct Answer: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = "{}"

        static func refusal(_ status: Int, _ message: String, code: String = "", param: String = "") -> Self {
            Self(status: status, body: DictationServerStandIn.errorEvent(message, code: code, param: param))
        }
    }

    struct Setup: Sendable {
        var models: [String]? = ["made-up-live", "made-up-whole"]
        var needsModel = false
        var recordingNeedsModel = false
        var refusesKeywords = false
        /// Seconds until a live session is taken or refused, as on a slow link.
        var answersAfter = 0.0
        /// Answers instead of the server: an answer, or `.hangUp`.
        var instead: @Sendable (Request) -> Override? = { _ in nil }
    }

    enum Override: Sendable { case answer(Answer), hangUp }

    static let key = "made-up-key"
    static let recordingsPath = "/v1/audio/transcriptions"
    static let livePath = "/v1/realtime"

    private struct State {
        var setup: Setup
        var requests: [Request] = []
        var events: [String] = []
        var sessions: [NWConnection] = []
    }

    private let listener: NWListener
    private let state: Mutex<State>

    var requests: [Request] { state.withLock { $0.requests } }
    /// The events the app sent on its live sessions, oldest first.
    var events: [[String: Any]] {
        state.withLock { $0.events }.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    var url: URL { testUnwrap(URL(string: "http://127.0.0.1:\(testUnwrap(listener.port).rawValue)")) }
    var entry: DictationServerEntry { testUnwrap(try? DictationServerEntry(address: url.absoluteString, key: Self.key)) }

    func change(_ change: @Sendable (inout Setup) -> Void) { state.withLock { change(&$0.setup) } }

    /// Cuts every live session.
    func cut() {
        for session in state.withLock({ state in defer { state.sessions = [] }; return state.sessions }) { session.cancel() }
    }

    func stop() {
        listener.cancel()
        cut()
    }

    static func start(_ setup: Setup = Setup()) async throws -> DictationServerStandIn {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let standIn = DictationServerStandIn(listener: try NWListener(using: parameters), setup: setup)
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        standIn.listener.stateUpdateHandler = { continuation.yield($0) }
        standIn.listener.newConnectionHandler = { [weak standIn] connection in
            guard let standIn else { return connection.cancel() }
            connection.start(queue: DispatchQueue(label: "oppi.tests.dictationServer.connection"))
            standIn.receive(connection, Data())
        }
        standIn.listener.start(queue: DispatchQueue(label: "oppi.tests.dictationServer"))
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        return standIn
    }

    private init(listener: NWListener, setup: Setup) {
        self.listener = listener
        state = Mutex(State(setup: setup))
    }

    static func errorEvent(_ message: String, code: String, param: String) -> String {
        #"{"type":"error","error":{"type":"invalid_request_error","message":"\#(message)","code":"\#(code)","param":"\#(param)"}}"#
    }

    // MARK: - HTTP

    private func answer(_ request: Request, _ setup: Setup) -> Answer {
        guard request.key == "Bearer \(Self.key)" else {
            return .refusal(401, "Incorrect API key provided.", code: "invalid_api_key")
        }
        switch (request.method, request.path) {
        case ("GET", "/v1/models"):
            guard let models = setup.models else { return .refusal(404, "No such route.") }
            return Answer(body: #"{"object":"list","data":[\#(models.map { #"{"id":"\#($0)"}"# }.joined(separator: ","))]}"#)
        case ("POST", Self.recordingsPath):
            if setup.recordingNeedsModel, request.body.range(of: Data(#"name="model""#.utf8)) == nil {
                return .refusal(400, "you must provide a model parameter", param: "model")
            }
            if setup.refusesKeywords, request.body.range(of: Data(#"name="keywords[]""#.utf8)) != nil {
                return .refusal(400, "Unknown parameter: keywords", param: "keywords")
            }
            return Answer(body: #"{"text":"whole recording"}"#)
        case ("GET", Self.livePath):
            return Answer(status: 101)
        default:
            return .refusal(404, "No such route.")
        }
    }

    private func receive(_ connection: NWConnection, _ buffered: Data) {
        guard let request = Self.parse(buffered) else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, _, error in
                guard let self, error == nil, let data, !data.isEmpty else { return connection.cancel() }
                receive(connection, buffered + data)
            }
            return
        }
        let setup = state.withLock { $0.requests.append(request); return $0.setup }
        let answer: Answer
        switch setup.instead(request) {
        case .hangUp: return connection.cancel()
        case .answer(let given): answer = given
        case nil: answer = self.answer(request, setup)
        }
        if answer.status == 101 {
            let accept = Data(Insecure.SHA1.hash(
                data: Data(((request.headers["sec-websocket-key"] ?? "") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
            )).base64EncodedString()
            state.withLock { $0.sessions.append(connection) }
            connection.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8), completion: .idempotent)
            receiveFrames(connection, Data(), phrase: 1, spoke: false)
            return
        }
        var head = "HTTP/1.1 \(answer.status) Answer\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: \(answer.body.utf8.count)\r\n"
        for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
        connection.send(content: Data((head + "\r\n" + answer.body).utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// The request, once its whole body is here.
    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].components(separatedBy: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[end.upperBound...]
        guard start.count == 3, body.count >= Int(headers["content-length"] ?? "0") ?? 0,
              let target = URLComponents(string: start[1]) else { return nil }
        return Request(method: start[0], path: target.path, headers: headers, body: Data(body))
    }

    // MARK: - Live session

    /// Says "hello" once a phrase has sound, and "hello world" when it is committed.
    private func receiveFrames(_ connection: NWConnection, _ buffered: Data, phrase: Int, spoke: Bool) {
        var rest = buffered
        var phrase = phrase
        var spoke = spoke
        while let (opcode, payload, next) = Self.frame(rest) {
            rest = next
            switch opcode {
            case 8: return connection.cancel()
            case 9: Self.send(payload, opcode: 10, to: connection)
            case 1:
                let text = String(decoding: payload, as: UTF8.self)
                let setup = state.withLock { $0.events.append(text); return $0.setup }
                let event = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
                switch event?["type"] as? String {
                case "session.update":
                    if setup.needsModel, !text.contains(#""model""#) {
                        reply(Self.errorEvent("A model is required.", code: "missing_required_parameter", param: "session.audio.input.transcription.model"), to: connection)
                    } else if setup.refusesKeywords, text.contains(#""keywords""#) {
                        reply(Self.errorEvent("This model takes no keywords.", code: "unknown_parameter", param: "session.audio.input.transcription.keywords"), to: connection, after: setup.answersAfter)
                    } else {
                        reply(#"{"type":"session.updated","session":{"type":"transcription"}}"#, to: connection, after: setup.answersAfter)
                    }
                case "input_audio_buffer.append" where !spoke:
                    spoke = true
                    reply(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_\#(phrase)","delta":"hello"}"#, to: connection)
                case "input_audio_buffer.commit":
                    reply(#"{"type":"input_audio_buffer.committed","item_id":"item_\#(phrase)"}"#, to: connection)
                    reply(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_\#(phrase)","transcript":"hello world"}"#, to: connection)
                    phrase += 1
                    spoke = false
                default: break
                }
            default: break
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, rest, phrase, spoke] data, _, _, error in
            guard let self, error == nil, let data, !data.isEmpty else { return connection.cancel() }
            receiveFrames(connection, rest + data, phrase: phrase, spoke: spoke)
        }
    }

    private func reply(_ text: String, to connection: NWConnection, after seconds: Double = 0) {
        guard seconds > 0 else { return Self.send(Data(text.utf8), opcode: 1, to: connection) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            Self.send(Data(text.utf8), opcode: 1, to: connection)
        }
    }

    private static func send(_ payload: Data, opcode: UInt8, to connection: NWConnection) {
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else {
            frame.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        }
        connection.send(content: frame + payload, completion: .idempotent)
    }

    /// One whole masked frame and what follows it.
    private static func frame(_ data: Data) -> (opcode: UInt8, payload: Data, rest: Data)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        var length = Int(bytes[1] & 0x7F)
        var at = 2
        if length >= 126 {
            let size = length == 126 ? 2 : 8
            guard bytes.count >= at + size else { return nil }
            length = bytes[at ..< at + size].reduce(0) { $0 << 8 | Int($1) }
            at += size
        }
        guard bytes.count >= at + 4 + length else { return nil }
        let mask = Array(bytes[at ..< at + 4])
        at += 4
        let payload = Data((0 ..< length).map { bytes[at + $0] ^ mask[$0 % 4] })
        return (bytes[0] & 0x0F, payload, Data(bytes[(at + length)...]))
    }
}

/// The key's home in memory.
final class DictationServerTestKeys {
    var key: String?
    init(_ key: String? = nil) { self.key = key }
    var storage: DictationServerKeyStorage {
        DictationServerKeyStorage(load: { self.key }, save: { self.key = $0 }, delete: { self.key = nil })
    }
}

/// A store whose settings, key and consent are this test's own.
@MainActor
func makeDictationServerStore(
    keys: DictationServerKeyStorage = DictationServerTestKeys().storage,
    defaults: UserDefaults? = nil,
    words: DictationWordsStore? = nil,
    tailnet: RexTailnetGate = .fixed(false)
) -> DictationServerStore {
    let defaults = defaults ?? testUnwrap(UserDefaults(suiteName: "DictationServerTests.\(UUID().uuidString)"))
    return DictationServerStore(
        defaults: defaults, keys: keys, consent: AISharingConsent(defaults: defaults),
        words: words ?? DictationWordsStore(defaults: defaults), tailnet: tailnet
    )
}
