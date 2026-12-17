import Foundation
import OSLog
import PiDeviceKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DeviceProviderHost")

/// The device host's `/provider-auth/*`: one JavaScript runtime running the server's provider sign-in
/// (`server/src/provider-auth`, bundled in `PiDeviceKit`) over the app's credentials. Swift only forwards
/// requests; status, API keys, sign-out and sign-in flows (Sign in with ChatGPT, its loopback callback, and
/// pi-ai's refresh) all run in JS. The runtime starts on the first request and lives until `close()`.
actor DeviceProviderHost {
    struct Configuration: Sendable {
        /// An empty folder the runtime is confined to; it reads and writes no files.
        var directoryURL: URL
        var credentials: PiCredentialStore
        /// This installation's id for sign-in flows that need one (`DeviceHostInstallationID`).
        var installationId: @Sendable () throws -> String
        var customEndpointsProvider: @Sendable () -> [StoredModelEndpoint]
        var proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?
        /// Tests: every built-in provider's base URL.
        var baseURL: String?
    }

    private let configuration: Configuration
    private let onCredentialChanged: @Sendable (_ providerId: String) async -> Void
    private var opening: Task<PiRuntime, Error>?
    /// Set once by `close()`: no runtime starts again.
    private var isClosed = false

    init(
        configuration: Configuration,
        onCredentialChanged: @escaping @Sendable (_ providerId: String) async -> Void = { _ in }
    ) {
        self.configuration = configuration
        self.onCredentialChanged = onCredentialChanged
    }

    /// Answers a `/provider-auth/*` request; nil for any other path.
    func handle(method: String, path: String, body: Data?) async -> DeviceHostHTTPResponse? {
        let cleanPath = DeviceHostRoutePath.stripQuery(from: path)
        guard cleanPath == "/provider-auth" || cleanPath.hasPrefix("/provider-auth/") else { return nil }
        struct Request: Encodable {
            let method: String
            let path: String
            let body: String?
        }
        struct Answer: Decodable {
            let status: Int
            let body: JSONValue
        }
        do {
            let runtime = try await runtime()
            let request = Request(method: method, path: cleanPath, body: body.map { String(decoding: $0, as: UTF8.self) })
            let raw = try await runtime.call("hostRequest", String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            let answer = try JSONDecoder().decode(Answer.self, from: Data(raw.utf8))
            return .json(answer.status, value: answer.body)
        } catch {
            logger.error("provider-auth request failed: \(String(describing: error), privacy: .public)")
            return .error(500, message: "Internal error")
        }
    }

    /// Hands the host's custom endpoints to the runtime, when it is running.
    func setCustomEndpoints(_ endpoints: [StoredModelEndpoint]) async {
        guard let opening, let runtime = try? await opening.value else { return }
        do {
            _ = try await runtime.call("hostSetCustomEndpoints", try Self.endpointsJSON(endpoints))
        } catch {
            logger.error("provider host endpoints update failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Ends the runtime for good, as the host stops: a sign-in in progress stops listening on its loopback port,
    /// its timers end, and the JavaScript context is freed.
    func close() async {
        isClosed = true
        guard let opening else { return }
        self.opening = nil
        guard let runtime = try? await opening.value else { return }
        await runtime.tearDown(retainDatabase: false)
    }

    func runtime() async throws -> PiRuntime {
        guard !isClosed else { throw CancellationError() }
        if let opening {
            do {
                return try await opening.value
            } catch {
                self.opening = nil
                throw error
            }
        }
        let configuration = configuration
        let onCredentialChanged = onCredentialChanged
        let task = Task<PiRuntime, Error> {
            let directory = configuration.directoryURL
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let runtime = try await PiRuntime(
                configuration: PiRuntime.Configuration(
                    workspace: directory,
                    store: directory.deletingLastPathComponent().appendingPathComponent("provider-host.sqlite"),
                    credentials: configuration.credentials,
                    proxyRouteProvider: configuration.proxyRouteProvider
                ),
                onLog: { level, message in
                    if level >= 3 { logger.error("\(message, privacy: .private)") }
                },
                onEvent: { name, json in
                    guard name == "credential-changed",
                          let providerId = (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)))?["providerId"]
                    else { return }
                    Task { await onCredentialChanged(providerId) }
                }
            )
            struct Open: Encodable {
                let deviceId: String
                let customEndpoints: JSONValue
                let baseUrl: String?
            }
            let endpoints = try JSONDecoder().decode(
                JSONValue.self,
                from: Data(try Self.endpointsJSON(configuration.customEndpointsProvider()).utf8)
            )
            let open = Open(
                deviceId: try configuration.installationId(),
                customEndpoints: endpoints,
                baseUrl: configuration.baseURL
            )
            _ = try await runtime.call("hostOpen", String(decoding: try JSONEncoder().encode(open), as: UTF8.self))
            return runtime
        }
        opening = task
        do {
            return try await task.value
        } catch {
            opening = nil
            throw error
        }
    }

    /// The endpoints as the runtime takes them: their stored config plus the destination worked out here.
    private static func endpointsJSON(_ endpoints: [StoredModelEndpoint]) throws -> String {
        struct HostEndpoint: Encodable {
            let endpoint: StoredModelEndpoint
            private enum Key: String, CodingKey { case destination }

            func encode(to encoder: any Encoder) throws {
                try endpoint.encode(to: encoder)
                var container = encoder.container(keyedBy: Key.self)
                try container.encodeIfPresent(endpoint.destination, forKey: .destination)
            }
        }
        return String(decoding: try JSONEncoder().encode(endpoints.map(HostEndpoint.init)), as: UTF8.self)
    }
}
