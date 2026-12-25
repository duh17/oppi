import Foundation
import Testing
@testable import Oppi

/// A server's tree of places on a connection's screens stream: each page's value as JSON, sent to the
/// watch that asks for it and again when a test changes it.
@MainActor
final class ScriptedPlaces {
    /// The pages by `entry/page`.
    private var pages: [String: JSONValue] = [:]
    private var watches: [String: String] = [:]
    /// What the last watch of each page said it draws.
    private(set) var draws: [String: [String]] = [:]
    /// The actions asked for, as `entry/page action row`; each succeeds.
    private(set) var acts: [String] = []
    private var socket: ScriptedStreamSocket?
    /// The server is gone: the open socket ends, and so does each new one until it is back.
    var isDown = false { didSet { if isDown { socket?.close() } } }
    private var stream: PluginScreenStream?

    /// Pages by `entry/page` whose watch isn't answered yet.
    var silent: Set<String> = []

    /// The pages somebody watches now.
    var watched: Set<String> { Set(watches.values) }

    init(on connection: ServerConnection) {
        let endpoint = PluginScreenStream.Endpoint(
            url: URL(fileURLWithPath: "/"), token: { "test" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct
        )
        let stream = PluginScreenStream(endpoint: { endpoint }, aiSharing: { AISharingGate(serverId: "sha256:places") }, webSocketFactory: { [weak self] _ in
            let socket = ScriptedStreamSocket()
            socket.onText = { [weak self] in self?.answer($0) }
            self?.socket = socket
            self?.watches = [:]
            if self?.isDown == true { socket.close() }
            return socket.transport
        })
        self.stream = stream
        PluginScreenStream._installForTesting(stream, for: connection)
        connection.serverCapabilities?.places = .init(version: ServerPlaces.placeEntryVersion)
    }

    /// The page's value from now on; its watch gets it at once.
    func set(_ entry: String, _ page: String, _ json: String) throws {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        pages["\(entry)/\(page)"] = value
        for (watch, key) in watches where key == "\(entry)/\(page)" { send(["type": .string("value"), "watch": .string(watch), "value": value]) }
    }

    func end(_ entry: String, _ page: String, reason: String = "gone") {
        let key = "\(entry)/\(page)"
        pages[key] = nil
        for (watch, watched) in watches where watched == key {
            watches[watch] = nil
            send(["type": .string("ended"), "watch": .string(watch), "reason": .string(reason)])
        }
    }

    /// The server refuses the page's value now; its watch stays, and one that asks later is answered.
    func refuse(_ entry: String, _ page: String, _ message: String) {
        for (watch, key) in watches where key == "\(entry)/\(page)" {
            send(["type": .string("failed"), "watch": .string(watch), "message": .string(message)])
        }
    }

    private func answer(_ text: String) {
        guard case .object(let frame)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              case .string(let watch)? = frame["watch"] else { return }
        if frame["type"] == .string("act"), case .string(let call)? = frame["call"], case .string(let action)? = frame["action"] {
            var row = ""
            if case .string(let id)? = frame["row"] { row = id }
            acts.append("\(watches[watch] ?? "nothing") \(action) \(row)")
            return send(["type": .string("result"), "call": .string(call), "ok": .bool(true)])
        }
        guard frame["type"] == .string("watch"), case .string(let entry)? = frame["entry"], case .string(let page)? = frame["page"] else {
            watches[watch] = nil
            return
        }
        let key = "\(entry)/\(page)"
        watches[watch] = key
        draws[key] = if case .array(let steps)? = frame["draws"] {
            steps.compactMap { if case .string(let step) = $0 { step } else { nil } }
        } else {
            nil
        }
        guard !silent.contains(key) else { return }
        guard let value = pages[key] else { return end(entry, page) }
        send(["type": .string("value"), "watch": .string(watch), "value": value])
    }

    private func send(_ frame: [String: JSONValue]) {
        guard let data = try? JSONEncoder().encode(frame) else { return }
        socket?.yield(String(decoding: data, as: UTF8.self))
    }
}
