import Foundation
import Network

/// A minimal HTTP/1.1 listener on a loopback address, for OAuth sign-in callbacks (`node:http`'s `createServer`
/// in the bundle, and the host app's own sign-ins). It reads each request's head, hands its method and target to
/// `onRequest`, and closes the connection after the one response. Every callback runs on `queue`, the runtime's JS
/// queue or the app's.
public final class PiLoopbackHTTPServer: @unchecked Sendable {
    public struct Failure: Error {
        public let code: String
        public let message: String
    }

    private static let maxHeadBytes = 16 * 1024
    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    private let listener: NWListener
    private let queue: DispatchQueue
    private let onRequest: (_ connection: NWConnection, _ method: String, _ target: String) -> Void
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var reported = false

    /// Starts listening; `onReady` runs once, with nil when the port is open or the failure (EADDRINUSE when taken).
    /// `localOnly` (`acceptLocalOnly`) is off only for a test whose client is its own process, which iOS refuses.
    public init(
        port: Int,
        host: String,
        localOnly: Bool = true,
        queue: DispatchQueue,
        onRequest: @escaping (_ connection: NWConnection, _ method: String, _ target: String) -> Void,
        onReady: @escaping @Sendable (Failure?) -> Void
    ) throws {
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        guard Self.loopbackHosts.contains(normalizedHost) else {
            throw Failure(code: "EACCES", message: "only loopback addresses can be listened on, not \(host)")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0, port <= 65535 else {
            throw Failure(code: "EINVAL", message: "invalid port \(port)")
        }
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = localOnly
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(normalizedHost == "localhost" ? "127.0.0.1" : normalizedHost),
            port: nwPort
        )
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Failure(code: "EADDRINUSE", message: "could not listen on \(host):\(port): \(error)")
        }
        self.queue = queue
        self.onRequest = onRequest

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !reported else { return }
                reported = true
                onReady(nil)
            case .failed(let error):
                guard !reported else { return }
                reported = true
                let inUse = if case .posix(let code) = error { code == .EADDRINUSE } else { false }
                onReady(Failure(
                    code: inUse ? "EADDRINUSE" : "ELISTEN",
                    message: inUse ? "port \(port) is in use" : "could not listen on \(host):\(port): \(error)"
                ))
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    public func close() {
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    /// Sends the one response and closes the connection.
    public static func respond(_ connection: NWConnection, status: Int, headers: [String], body: String) {
        let bodyData = Data(body.utf8)
        var head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)\r\n"
        var index = 0
        while index + 1 < headers.count {
            let name = headers[index]
            if name.lowercased() != "content-length", name.lowercased() != "connection" {
                head += "\(name): \(headers[index + 1])\r\n"
            }
            index += 2
        }
        head += "Content-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections.removeValue(forKey: key)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxHeadBytes) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var received = buffer
            if let data { received.append(data) }
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
                let parts = head.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
                guard parts.count >= 2 else {
                    return Self.respond(connection, status: 400, headers: [], body: "Bad request")
                }
                onRequest(connection, String(parts[0]), String(parts[1]))
                return
            }
            if error != nil || isComplete || received.count >= Self.maxHeadBytes {
                connection.cancel()
                return
            }
            receiveHead(connection, buffer: received)
        }
    }
}
