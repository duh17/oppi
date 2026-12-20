import CryptoKit
import Foundation
import JavaScriptCore
import Network
import os
import SQLite3

/// Optional per-host proxy configuration applied to a `PiRuntime` fetch `URLSession`
/// (for example, Oppi's embedded Tailscale SOCKS5 proxy).
public struct PiRuntimeProxyRoute: @unchecked Sendable {
    public let cacheKey: String
    public let proxyConfigurations: [ProxyConfiguration]
    /// True when this route tunnels requests through Oppi's embedded Tailscale node.
    public let routesOverTailscale: Bool

    public init(
        cacheKey: String,
        proxyConfigurations: [ProxyConfiguration],
        routesOverTailscale: Bool = false
    ) {
        self.cacheKey = cacheKey
        self.proxyConfigurations = proxyConfigurations
        self.routesOverTailscale = routesOverTailscale
    }
}

/// One JavaScriptCore context running the pinned Pi bundle on one serial queue. The queue owns the context and
/// everything the context reaches: timers, the URLSession delegate, the SQLite connection and open files.
public final class PiRuntime: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// The only folder the agent's tools can read or write.
        public var workspace: URL
        /// The SQLite store file; it sits outside the workspace.
        public var store: URL
        /// The provider credentials, shared by every runtime of the app: pi-ai reads them per request, and signs
        /// in, signs out and refreshes OAuth through them, one write per provider at a time.
        public var credentials: PiCredentialStore
        /// Optional per-host proxy route provider (e.g. Oppi's embedded Tailscale SOCKS5 proxy).
        /// Return `nil` or empty configurations to route directly through the system network stack.
        public var proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?
        /// System network interface snapshot provider used at request time to verify Tailscale
        /// connectivity for plain `http://` requests to Tailscale IP literals. Injectable for tests.
        public var networkInterfacesProvider: @Sendable () -> [PiNetworkInterfaceAddress]
        /// Codemode limits; nil leaves the `codemode` tool out of the session.
        public var codemode: CodemodeLimits?
        /// MCP servers the host app runs in process, whose tools scripts call beside code mode (`js/mcp.ts`).
        public var mcpServers: [PiMCPServer]
        /// MCP servers on the network the owner added, reached over Streamable HTTP beside code mode (`js/mcp.ts`);
        /// `fetch` adds each one's credentials to requests for its own origin.
        public var remoteMCPServers: [PiRemoteMCPServer]
        /// The host's name for this session, read at each MCP tool call: servers learn it as the caller.
        public var sessionName: (@Sendable () async -> String?)?

        public init(
            workspace: URL,
            store: URL,
            credentials: PiCredentialStore = PiCredentialStore(backing: PiMemoryCredentialBacking()),
            proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)? = nil,
            networkInterfacesProvider: @escaping @Sendable () -> [PiNetworkInterfaceAddress] = PiEndpointURLPolicy.currentNetworkInterfaces,
            codemode: CodemodeLimits? = nil,
            mcpServers: [PiMCPServer] = [],
            remoteMCPServers: [PiRemoteMCPServer] = [],
            sessionName: (@Sendable () async -> String?)? = nil
        ) {
            self.mcpServers = mcpServers
            self.remoteMCPServers = remoteMCPServers
            self.sessionName = sessionName
            self.workspace = workspace
            self.store = store
            self.credentials = credentials
            self.proxyRouteProvider = proxyRouteProvider
            self.networkInterfacesProvider = networkInterfacesProvider
            self.codemode = codemode
        }
    }

    public enum Failure: Error, CustomStringConvertible {
        case script(String)
        case tornDown
        case missingBundle
        case storeInsideWorkspace

        public var description: String {
            switch self {
            case let .script(message): "JavaScript error: \(message)"
            case .tornDown: "the runtime was torn down"
            case .missingBundle: "pi-device.js is missing from the package resources"
            case .storeInsideWorkspace: "the store must sit outside the workspace"
            }
        }
    }

    /// Log levels of `console`: 0 debug, 1 log and info, 2 warn, 3 error.
    public typealias LogHandler = @Sendable (_ level: Int, _ message: String) -> Void
    public typealias EventHandler = @Sendable (_ name: String, _ json: String) -> Void

    private static let logger = Logger(subsystem: "PiDeviceKit", category: "js")
    private static let retainedLock = NSLock()
    nonisolated(unsafe) private static var retainedDatabases: [NativeSQLite] = []

    let queue = DispatchQueue(label: "PiDeviceKit.js", qos: .userInitiated)
    private let configuration: Configuration
    private let onLog: LogHandler?
    private let onEvent: EventHandler?
    private let files: ConfinedFileSystem
    private let started = ContinuousClock.now

    private var context: JSContext?
    private var timers: [Int: JSValue] = [:]
    private var nextTimer = 1
    private var fetches: [Int: Fetch] = [:]
    private var rejectedRedirects: Set<Int> = []
    private var session: URLSession?
    private var delegateQueue: OperationQueue?
    private var proxiedSessions: [String: URLSession] = [:]
    private var nextFetchId = 1
    private var taskToFetchId: [ObjectIdentifier: Int] = [:]
    private var database: NativeSQLite?
    private var descriptors: Set<Int32> = []
    private var calls: [Int: CheckedContinuation<String, Error>] = [:]
    private var nextCall = 1
    private var codemodeWorkers: [Int: CodemodeWorker] = [:]
    private var nextCodemodeWorker = 1
    /// Host-side waits on JS functions' promises (a credential update), failed when the context goes.
    private var jsAwaits: [Int: CheckedContinuation<String?, Error>] = [:]
    private var credentialModifies: [Int: Task<Void, Never>] = [:]
    private var nextCredentialModify = 1
    private var httpServers: [Int: PiLoopbackHTTPServer] = [:]
    private var nextHTTPServer = 1
    private var httpRequests: [Int: NWConnection] = [:]
    private var nextHTTPRequest = 1
    private var mcpConnections: [Int: PiMCPServer.Connection] = [:]
    private var nextMCPConnection = 1
    /// Remote MCP tool calls waiting for the host's answer (`mcpApprove`).
    private var mcpApprovals: [Int: Task<Void, Never>] = [:]
    private var nextMCPApproval = 1

    deinit {
        session?.invalidateAndCancel()
        for proxied in proxiedSessions.values {
            proxied.invalidateAndCancel()
        }
    }

    /// Time from the start of `init` until the bundle finished evaluating.
    public private(set) var coldStart: Duration = .zero

    /// Exact byte size of the bundled `pi-device.js` resource.
    public static func bundleBytes() throws -> Int {
        guard let bundleURL = Bundle.module.url(forResource: "pi-device", withExtension: "js") else {
            throw Failure.missingBundle
        }
        return try Data(contentsOf: bundleURL, options: .mappedIfSafe).count
    }

    public init(configuration: Configuration, onLog: LogHandler? = nil, onEvent: EventHandler? = nil) async throws {
        self.configuration = configuration
        self.onLog = onLog
        self.onEvent = onEvent
        files = try ConfinedFileSystem(workspace: configuration.workspace)
        let storePath = Self.resolvedPath(configuration.store)
        let root = files.root
        if root == "/" ? storePath.hasPrefix("/") : storePath == root || storePath.hasPrefix(root + "/") {
            throw Failure.storeInsideWorkspace
        }
        guard let bundleURL = Bundle.module.url(forResource: "pi-device", withExtension: "js") else {
            throw Failure.missingBundle
        }
        let source = try String(contentsOf: bundleURL, encoding: .utf8)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.start(source: source, sourceURL: bundleURL)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Calls `PiDevice[name](...arguments)` and waits for the promise it returns.
    public func call(_ name: String, _ arguments: String...) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let context = self.context else { return continuation.resume(throwing: Failure.tornDown) }
                let id = self.nextCall
                self.nextCall += 1
                self.calls[id] = continuation
                let function = context.objectForKeyedSubscript("PiDevice")?.objectForKeyedSubscript(name)
                guard let function, !function.isUndefined, !function.isNull else {
                    self.calls.removeValue(forKey: id)
                    return continuation.resume(throwing: Failure.script("PiDevice.\(name) is not defined"))
                }
                let promise = function.call(withArguments: arguments)
                if let exception = context.exception {
                    context.exception = nil
                    self.calls.removeValue(forKey: id)
                    return continuation.resume(throwing: Failure.script(Self.describe(exception)))
                }
                self.attachPromise(promise, id: id, context: context, continuation: continuation)
            }
        }
    }

    /// Evaluates a script returning a value or promise and resolves it to a string.
    func evaluateAsync(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let context = self.context else { return continuation.resume(throwing: Failure.tornDown) }
                let id = self.nextCall
                self.nextCall += 1
                self.calls[id] = continuation
                let result = context.evaluateScript(script)
                if let exception = context.exception {
                    context.exception = nil
                    self.calls.removeValue(forKey: id)
                    return continuation.resume(throwing: Failure.script(Self.describe(exception)))
                }
                self.attachPromise(result, id: id, context: context, continuation: continuation)
            }
        }
    }

    private func attachPromise(_ value: JSValue?, id: Int, context: JSContext, continuation: CheckedContinuation<String, Error>) {
        let settle: @convention(block) (JSValue, Bool) -> Void = { [weak self] resolved, ok in
            guard let self, let continuation = self.calls.removeValue(forKey: id) else { return }
            if ok {
                continuation.resume(returning: resolved.toString() ?? "")
            } else {
                continuation.resume(throwing: Failure.script(Self.describe(resolved)))
            }
        }
        let settleValue = JSValue(object: settle, in: context)
        let resolver = context.evaluateScript("(value, settle) => Promise.resolve(value).then((v) => settle(v, true), (e) => settle(e, false))")
        _ = resolver?.call(withArguments: [value as Any, settleValue as Any])
    }

    /// Evaluates a script in the context and returns its value as a string; for tests and diagnostics.
    func evaluate(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let context = self.context else { return continuation.resume(throwing: Failure.tornDown) }
                let value = context.evaluateScript(script)
                if let exception = context.exception {
                    context.exception = nil
                    return continuation.resume(throwing: Failure.script(Self.describe(exception)))
                }
                continuation.resume(returning: value?.toString() ?? "")
            }
        }
    }

    /// Drops the context at once. When `retainDatabase` is true (default, simulating an abrupt OS kill),
    /// any still-open SQLite connection stays open in a static list so its WAL survives; pass `false`
    /// during normal shutdown/delete cleanup so an unclosed connection closes its file descriptor.
    public func tearDown(retainDatabase: Bool = true) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.timers.removeAll()
                for worker in self.codemodeWorkers.values { worker.stop() }
                self.codemodeWorkers.removeAll()
                for fetch in self.fetches.values { fetch.task?.cancel() }
                self.fetches.removeAll()
                self.taskToFetchId.removeAll()
                self.rejectedRedirects.removeAll()
                self.session?.invalidateAndCancel()
                self.session = nil
                for proxied in self.proxiedSessions.values {
                    proxied.invalidateAndCancel()
                }
                self.proxiedSessions.removeAll()
                self.delegateQueue = nil
                for descriptor in self.descriptors { close(descriptor) }
                self.descriptors.removeAll()
                if let database = self.database {
                    if retainDatabase {
                        Self.retainedLock.withLock { Self.retainedDatabases.append(database) }
                    } else {
                        database.close()
                    }
                }
                self.database = nil
                let calls = self.calls
                self.calls.removeAll()
                for continuation in calls.values { continuation.resume(throwing: Failure.tornDown) }
                let jsAwaits = self.jsAwaits
                self.jsAwaits.removeAll()
                for continuation in jsAwaits.values { continuation.resume(throwing: Failure.tornDown) }
                for modify in self.credentialModifies.values { modify.cancel() }
                self.credentialModifies.removeAll()
                for server in self.httpServers.values { server.close() }
                self.httpServers.removeAll()
                for connection in self.httpRequests.values { connection.cancel() }
                self.httpRequests.removeAll()
                for connection in self.mcpConnections.values { connection.close() }
                self.mcpConnections.removeAll()
                for approval in self.mcpApprovals.values { approval.cancel() }
                self.mcpApprovals.removeAll()
                self.context = nil
                continuation.resume()
            }
        }
    }

    /// The path with every existing ancestor's symbolic links resolved and the missing tail appended.
    private static func resolvedPath(_ url: URL) -> String {
        var current = url.standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: current.path) {
            let name = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if name.isEmpty || parent.path == current.path { break }
            suffix.insert(name, at: 0)
            current = parent
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved: String = current.path.withCString { source in
            realpath(source, &buffer).map { String(cString: $0) } ?? current.standardizedFileURL.path
        }
        var path = resolved
        for component in suffix where !component.isEmpty {
            path = path == "/" ? "/\(component)" : "\(path)/\(component)"
        }
        return path
    }

    // MARK: Start

    private func start(source: String, sourceURL: URL) throws {
        guard let context = JSContext() else { throw Failure.script("JSContext could not be created") }
        context.name = "PiDeviceKit"
        context.exceptionHandler = { context, exception in
            context?.exception = exception
        }
        self.context = context
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        self.delegateQueue = delegateQueue
        session = makeURLSession(proxyConfigurations: [], delegateQueue: delegateQueue)

        let native = JSValue(newObjectIn: context)!
        installCore(native, context: context)
        installFetch(native, context: context)
        installSQLite(native, context: context)
        installFiles(native, context: context)
        installCodemode(native, context: context)
        installLoopbackHTTP(native, context: context)
        installMCP(native)
        context.setObject(native, forKeyedSubscript: "__native" as NSString)

        context.evaluateScript(source, withSourceURL: sourceURL)
        if let exception = context.exception {
            context.exception = nil
            throw Failure.script(Self.describe(exception))
        }
        coldStart = ContinuousClock.now - started
    }

    private func define(_ native: JSValue, _ name: String, _ block: Any) {
        native.setObject(block, forKeyedSubscript: name as NSString)
    }

    /// Runs a native function body; a thrown failure becomes a JS `Error` with `code`.
    private func throwing(_ body: () throws -> Any?) -> Any? {
        do {
            return try body()
        } catch {
            guard let context = JSContext.current() else { return nil }
            let (code, message): (String, String) = switch error {
            case let failure as ConfinedFileSystem.Failure: (failure.code, failure.message)
            case let failure as NativeSQLite.Failure: ("sqlite", failure.message)
            default: ("unknown", "\(error)")
            }
            let exception = JSValue(newErrorFromMessage: message, in: context)
            exception?.setValue(code, forProperty: "code")
            context.exception = exception
            return nil
        }
    }

    // MARK: Core

    private func installCore(_ native: JSValue, context: JSContext) {
        let onLog = onLog
        define(native, "log", { (level: Int, message: String) in
            switch level {
            case 0: Self.logger.debug("\(message)")
            case 2: Self.logger.warning("\(message)")
            case 3: Self.logger.error("\(message)")
            default: Self.logger.info("\(message)")
            }
            onLog?(level, message)
        } as @convention(block) (Int, String) -> Void)

        let onEvent = onEvent
        define(native, "emit", { (name: String, json: String) in
            onEvent?(name, json)
        } as @convention(block) (String, String) -> Void)

        installCredentials(native)

        let origin = ContinuousClock.now
        define(native, "now", {
            let elapsed = ContinuousClock.now - origin
            return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        } as @convention(block) () -> Double)
        native.setValue(Date().timeIntervalSince1970 * 1000, forProperty: "timeOrigin")

        define(native, "setTimer", { [weak self] (milliseconds: Double, callback: JSValue) -> Int in
            guard let self else { return 0 }
            let id = nextTimer
            nextTimer += 1
            timers[id] = callback
            let clampedMs = milliseconds.isFinite ? min(max(milliseconds, 0), 2_147_483_647) : 0
            let microseconds = Int(clamping: Int64((clampedMs * 1000).rounded()))
            queue.asyncAfter(deadline: .now() + .microseconds(microseconds)) { [weak self] in
                guard let self, let callback = timers.removeValue(forKey: id) else { return }
                callback.call(withArguments: [])
                reportUncaught()
            }
            return id
        } as @convention(block) (Double, JSValue) -> Int)

        define(native, "clearTimer", { [weak self] (id: Int) in
            self?.timers.removeValue(forKey: id)
        } as @convention(block) (Int) -> Void)

        define(native, "sha256", { (bytes: JSValue) -> JSValue? in
            guard let context = JSContext.current() else { return nil }
            var digest = Data()
            do {
                try Self.withBytes(of: bytes) { digest = Data(SHA256.hash(data: $0)) }
            } catch {
                return nil
            }
            return digest.withUnsafeBytes { Self.makeBytes($0, in: context) }
        } as @convention(block) (JSValue) -> JSValue?)

        define(native, "randomBytes", { [weak self] (target: JSValue) in
            guard let self else { return }
            _ = throwing {
                try Self.withBytes(of: target) { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0 else { return }
                    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, UnsafeMutableRawPointer(mutating: base))
                }
                return nil
            }
        } as @convention(block) (JSValue) -> Void)
    }

    // MARK: Credentials

    private func installCredentials(_ native: JSValue) {
        let credentials = configuration.credentials
        define(native, "credentialRead", { [weak self] (providerId: String, callback: JSValue) in
            let callback = Unchecked(value: callback)
            Task {
                let result: (String?, String?)
                do {
                    let json = try await credentials.read(providerId: providerId)
                    result = (nil, json.map { String(decoding: $0, as: UTF8.self) })
                } catch {
                    result = ("credential store failed", nil)
                }
                self?.answer(callback, result.0, result.1)
            }
        } as @convention(block) (String, JSValue) -> Void)

        define(native, "credentialList", { [weak self] (callback: JSValue) in
            let callback = Unchecked(value: callback)
            Task {
                let result: (String?, String?)
                do {
                    let data = try JSONEncoder().encode(try await credentials.list())
                    result = (nil, String(decoding: data, as: UTF8.self))
                } catch {
                    result = ("credential store failed", nil)
                }
                self?.answer(callback, result.0, result.1)
            }
        } as @convention(block) (JSValue) -> Void)

        define(native, "credentialModify", { [weak self] (providerId: String, update: JSValue, callback: JSValue) -> Int in
            guard let self else { return 0 }
            let update = Unchecked(value: update)
            let callback = Unchecked(value: callback)
            let id = nextCredentialModify
            nextCredentialModify += 1
            credentialModifies[id] = Task {
                defer { self.queue.async { self.credentialModifies.removeValue(forKey: id) } }
                let result: (String?, String?)
                do {
                    let stored = try await credentials.modify(providerId: providerId) { [weak self] current in
                        guard let self else { throw Failure.tornDown }
                        let argument = current.map { String(decoding: $0, as: UTF8.self) }
                        switch try await self.awaitJS(update, argument) {
                        case nil: return .keep
                        case ""?: return .delete
                        case let json?: return .set(Data(json.utf8))
                        }
                    }
                    result = (nil, stored.map { String(decoding: $0, as: UTF8.self) })
                } catch {
                    result = ("credential update failed: \(error)", nil)
                }
                self.answer(callback, result.0, result.1)
            }
            return id
        } as @convention(block) (String, JSValue, JSValue) -> Int)

        // Cancelling stops only the wait for the lock (`PiCredentialStore.modify`); an update already running finishes.
        define(native, "credentialModifyCancel", { [weak self] (id: Int) in
            self?.credentialModifies[id]?.cancel()
        } as @convention(block) (Int) -> Void)

        define(native, "credentialDelete", { [weak self] (providerId: String, callback: JSValue) in
            let callback = Unchecked(value: callback)
            Task {
                var failure: String?
                do {
                    try await credentials.delete(providerId: providerId)
                } catch {
                    failure = "credential store failed"
                }
                self?.answer(callback, failure, nil)
            }
        } as @convention(block) (String, JSValue) -> Void)
    }

    /// Calls a node-style `(error, value)` callback on the JS queue.
    private func answer(_ callback: Unchecked<JSValue>, _ error: String?, _ value: String?) {
        queue.async {
            guard self.context != nil else { return }
            callback.value.call(withArguments: [error as Any? ?? NSNull(), value as Any? ?? NSNull()])
            self.reportUncaught()
        }
    }

    /// Calls a JS function with one string-or-null argument and waits for the promise it returns: its string, or
    /// nil for null or undefined; a rejection throws.
    private func awaitJS(_ function: Unchecked<JSValue>, _ argument: String?) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let context else { return continuation.resume(throwing: Failure.tornDown) }
                let id = nextCall
                nextCall += 1
                jsAwaits[id] = continuation
                let settle: @convention(block) (JSValue, Bool) -> Void = { [weak self] value, ok in
                    guard let self, let continuation = self.jsAwaits.removeValue(forKey: id) else { return }
                    if !ok {
                        continuation.resume(throwing: Failure.script(Self.describe(value)))
                    } else if value.isNull || value.isUndefined {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: value.toString() ?? "")
                    }
                }
                let result = function.value.call(withArguments: [argument as Any? ?? NSNull()])
                if let exception = context.exception {
                    context.exception = nil
                    jsAwaits.removeValue(forKey: id)
                    return continuation.resume(throwing: Failure.script(Self.describe(exception)))
                }
                let resolver = context.evaluateScript("(value, settle) => Promise.resolve(value).then((v) => settle(v, true), (e) => settle(e, false))")
                _ = resolver?.call(withArguments: [result as Any, JSValue(object: settle, in: context) as Any])
            }
        }
    }

    // MARK: Loopback HTTP

    private func installLoopbackHTTP(_ native: JSValue, context: JSContext) {
        define(native, "httpListen", { [weak self] (port: Int, host: String, onRequest: JSValue, callback: JSValue) in
            guard let self else { return }
            let serverId = nextHTTPServer
            nextHTTPServer += 1
            let callback = Unchecked(value: callback)
            let onRequest = Unchecked(value: onRequest)
            let fail: @Sendable (PiLoopbackHTTPServer.Failure) -> Void = { failure in
                guard let context = self.context else { return }
                let error = JSValue(newObjectIn: context)
                error?.setValue(failure.message, forProperty: "message")
                error?.setValue(failure.code, forProperty: "code")
                callback.value.call(withArguments: [error as Any, 0])
                self.reportUncaught()
            }
            do {
                httpServers[serverId] = try PiLoopbackHTTPServer(
                    port: port,
                    host: host,
                    queue: queue,
                    onRequest: { [weak self] connection, method, target in
                        guard let self, self.context != nil else { return connection.cancel() }
                        let requestId = self.nextHTTPRequest
                        self.nextHTTPRequest += 1
                        self.httpRequests[requestId] = connection
                        onRequest.value.call(withArguments: [requestId, method, target])
                        self.reportUncaught()
                    },
                    onReady: { [weak self] failure in
                        guard let self else { return }
                        self.queue.async {
                            guard self.context != nil else { return }
                            if let failure {
                                self.httpServers.removeValue(forKey: serverId)?.close()
                                fail(failure)
                            } else {
                                callback.value.call(withArguments: [NSNull(), serverId])
                                self.reportUncaught()
                            }
                        }
                    }
                )
            } catch let failure as PiLoopbackHTTPServer.Failure {
                queue.async { fail(failure) }
            } catch {
                queue.async { fail(.init(code: "ELISTEN", message: "\(error)")) }
            }
        } as @convention(block) (Int, String, JSValue, JSValue) -> Void)

        define(native, "httpRespond", { [weak self] (requestId: Int, status: Int, headers: JSValue, body: String) in
            guard let self, let connection = httpRequests.removeValue(forKey: requestId) else { return }
            PiLoopbackHTTPServer.respond(connection, status: status, headers: headers.toArray() as? [String] ?? [], body: body)
        } as @convention(block) (Int, Int, JSValue, String) -> Void)

        define(native, "httpClose", { [weak self] (serverId: Int) in
            self?.httpServers.removeValue(forKey: serverId)?.close()
        } as @convention(block) (Int) -> Void)
    }

    private func reportUncaught() {
        guard let context, let exception = context.exception else { return }
        context.exception = nil
        let message = "uncaught: \(Self.describe(exception))"
        Self.logger.error("\(message)")
        onLog?(3, message)
    }

    // MARK: Fetch

    private func makeURLSession(
        proxyConfigurations: [ProxyConfiguration],
        delegateQueue: OperationQueue
    ) -> URLSession {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 600
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.urlCache = nil
        if !proxyConfigurations.isEmpty {
            sessionConfiguration.proxyConfigurations = proxyConfigurations
        }
        return URLSession(
            configuration: sessionConfiguration,
            delegate: FetchDelegate(runtime: self),
            delegateQueue: delegateQueue
        )
    }

    private func sessionForHost(_ host: String) -> (session: URLSession, proxyCacheKey: String?, routesOverTailscale: Bool)? {
        guard let directSession = session else { return nil }
        guard let route = configuration.proxyRouteProvider?(host),
              !route.proxyConfigurations.isEmpty,
              let delegateQueue else {
            return (directSession, nil, false)
        }
        if let cached = proxiedSessions[route.cacheKey] {
            return (cached, route.cacheKey, route.routesOverTailscale)
        }
        // Keep the proxied session cache small; invalidate stale entries when generation rotates.
        if proxiedSessions.count >= 8 {
            for (key, oldSession) in proxiedSessions where key != route.cacheKey {
                oldSession.finishTasksAndInvalidate()
                proxiedSessions.removeValue(forKey: key)
            }
        }
        let proxied = makeURLSession(proxyConfigurations: route.proxyConfigurations, delegateQueue: delegateQueue)
        proxiedSessions[route.cacheKey] = proxied
        return (proxied, route.cacheKey, route.routesOverTailscale)
    }

    private func installFetch(_ native: JSValue, context: JSContext) {
        define(native, "fetchStart", { [weak self] (method: String, url: String, headers: JSValue, body: JSValue, callbacks: JSValue) -> Int in
            guard let self else { return 0 }
            return throwing { () -> Any? in
                guard let target = URL(string: url) else {
                    throw ConfinedFileSystem.Failure(code: "invalid", message: "invalid URL \(url)")
                }
                let validation: PiEndpointURLValidation
                switch PiEndpointURLPolicy.validate(target) {
                case .success(let validated):
                    validation = validated
                case .failure(let failure):
                    throw ConfinedFileSystem.Failure(code: "invalid", message: failure.message)
                }
                guard let resolved = self.sessionForHost(validation.normalizedHost) else {
                    return 0
                }
                if let tailscaleRefusal = PiEndpointURLPolicy.verifyTailscaleTransport(
                    for: validation,
                    routedOverEmbeddedTailnet: resolved.routesOverTailscale,
                    interfaces: self.configuration.networkInterfacesProvider
                ) {
                    throw ConfinedFileSystem.Failure(code: "invalid", message: tailscaleRefusal)
                }
                var request = URLRequest(url: target)
                request.httpMethod = method
                let flat = headers.toArray() as? [String] ?? []
                var index = 0
                while index + 1 < flat.count {
                    request.setValue(flat[index + 1], forHTTPHeaderField: flat[index])
                    index += 2
                }
                if body.isString {
                    request.httpBody = Data((body.toString() ?? "").utf8)
                } else if !body.isNull, !body.isUndefined {
                    try Self.withBytes(of: body) { request.httpBody = Data($0) }
                }
                // A request that names its own credentials keeps them.
                let authorization = request.value(forHTTPHeaderField: "Authorization") == nil
                    ? Self.remoteMCPAuthorization(for: target, in: self.configuration.remoteMCPServers)
                    : nil
                let fetch = Fetch(
                    request: request,
                    session: resolved.session,
                    callbacks: callbacks,
                    proxyCacheKey: resolved.proxyCacheKey,
                    authorization: authorization
                )
                let fetchId = self.nextFetchId
                self.nextFetchId += 1
                self.fetches[fetchId] = fetch
                self.send(fetch, id: fetchId)
                return fetchId
            } as? Int ?? 0
        } as @convention(block) (String, String, JSValue, JSValue, JSValue) -> Int)

        define(native, "fetchCancel", { [weak self] (id: Int) in
            guard let self, let entry = self.fetches.removeValue(forKey: id) else { return }
            if let task = entry.task { self.taskToFetchId.removeValue(forKey: ObjectIdentifier(task)) }
            self.rejectedRedirects.remove(id)
            entry.task?.cancel()
        } as @convention(block) (Int) -> Void)
    }

    /// The credentials of the remote MCP server whose endpoint covers `url`: the same origin (scheme, host and port),
    /// and a path that is the endpoint's or under it by whole segments; the longest such endpoint when several do.
    /// A URL no server covers gets none.
    static func remoteMCPAuthorization(for url: URL, in servers: [PiRemoteMCPServer]) -> (any PiMCPAuthorization)? {
        let path = url.path(percentEncoded: true)
        var best: (length: Int, server: PiRemoteMCPServer)?
        for server in servers where sameOrigin(server.url, url) {
            var prefix = server.url.path(percentEncoded: true)
            while prefix.hasSuffix("/") { prefix.removeLast() }
            guard path == prefix || path.hasPrefix(prefix + "/"), prefix.count > best?.length ?? -1 else { continue }
            best = (prefix.count, server)
        }
        return best?.server.authorization
    }

    /// Starts `fetch`, first asking its server's credentials for their headers.
    private func send(_ fetch: Fetch, id: Int) {
        guard let authorization = fetch.authorization, let url = fetch.request.url else {
            return resume(fetch, id: id, headers: [:])
        }
        let method = fetch.request.httpMethod ?? "GET"
        let held = Unchecked(value: fetch)
        Task {
            // Without a usable credential the request goes out bare, and the server's 401 gets its one recovery.
            let headers = (try? await authorization.headers(for: url, method: method)) ?? [:]
            self.queue.async {
                guard self.fetches[id] === held.value else { return }
                self.resume(held.value, id: id, headers: headers)
            }
        }
    }

    /// Sends `fetch`'s request with `headers` added, on a new task.
    private func resume(_ fetch: Fetch, id: Int, headers: [String: String]) {
        var request = fetch.request
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        fetch.sentAuthorization = headers.first { $0.key.lowercased() == "authorization" }?.value
        let task = fetch.session.dataTask(with: request)
        fetch.task = task
        taskToFetchId[ObjectIdentifier(task)] = id
        task.resume()
    }

    private static func allowedFetchURL(_ url: URL) -> Bool {
        PiEndpointURLPolicy.isAllowedFetchURL(url)
    }

    private static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int?) {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
            return (scheme, url.host?.lowercased() ?? "", port)
        }
        let a = origin(first)
        let b = origin(second)
        return a.0 == b.0 && a.1 == b.1 && a.2 == b.2
    }

    fileprivate func fetchRedirect(_ task: URLSessionTask, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let fetchId = taskToFetchId[ObjectIdentifier(task)]
        guard let target = newRequest.url,
              case .success(let validated) = PiEndpointURLPolicy.validate(target) else {
            if let fetchId { rejectedRedirects.insert(fetchId) }
            completionHandler(nil)
            return
        }
        // Refuse redirects whenever the proxy route changes (including direct <-> proxied),
        // so neither a proxied session nor a direct session can bounce traffic across route boundaries.
        let nextRoute = configuration.proxyRouteProvider?(validated.normalizedHost)
        let nextProxyKey = (nextRoute?.proxyConfigurations.isEmpty == false) ? nextRoute?.cacheKey : nil
        if let fetchId, let entry = fetches[fetchId] {
            let activeProxyKey = entry.proxyCacheKey
            if nextProxyKey != activeProxyKey {
                rejectedRedirects.insert(fetchId)
                completionHandler(nil)
                return
            }
        }
        let nextRoutedOverTailscale = (nextRoute?.routesOverTailscale == true) && (nextRoute?.proxyConfigurations.isEmpty == false)
        if PiEndpointURLPolicy.verifyTailscaleTransport(
            for: validated,
            routedOverEmbeddedTailnet: nextRoutedOverTailscale,
            interfaces: configuration.networkInterfacesProvider
        ) != nil {
            if let fetchId { rejectedRedirects.insert(fetchId) }
            completionHandler(nil)
            return
        }
        var request = newRequest
        if let original = task.originalRequest?.url, !Self.sameOrigin(original, target) {
            for name in (request.allHTTPHeaderFields ?? [:]).keys {
                let lowered = name.lowercased()
                if lowered == "x-api-key" || lowered == "authorization" {
                    request.setValue(nil, forHTTPHeaderField: name)
                }
            }
        }
        completionHandler(request)
    }

    fileprivate func fetchResponse(
        _ task: URLSessionTask,
        response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let fetchId = taskToFetchId[ObjectIdentifier(task)],
              let fetch = fetches[fetchId] else { return completionHandler(.allow) }
        if rejectedRedirects.remove(fetchId) != nil {
            fetches.removeValue(forKey: fetchId)
            taskToFetchId.removeValue(forKey: ObjectIdentifier(task))
            completionHandler(.cancel)
            fetch.callbacks.invokeMethod("end", withArguments: ["redirect to an unsupported URL"])
            reportUncaught()
            return
        }
        // A remote MCP server refused its credentials: renew them once and send the request again, or else hand JS
        // the refusal.
        if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403,
           let authorization = fetch.authorization, !fetch.replayed, let url = fetch.request.url {
            fetch.replayed = true
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields { headers["\(name)"] = "\(value)" }
            let sent = fetch.sentAuthorization
            let method = fetch.request.httpMethod ?? "GET"
            let held = Unchecked(value: (fetch, completionHandler))
            Task {
                let again = await authorization.recover(status: http.statusCode, headers: headers, url: url, sentAuthorization: sent)
                let next: [String: String]? = again ? (try? await authorization.headers(for: url, method: method)) ?? [:] : nil
                self.queue.async {
                    let (fetch, completionHandler) = held.value
                    guard self.fetches[fetchId] === fetch else { return completionHandler(.cancel) }
                    guard let next else {
                        self.deliverResponse(fetch, response)
                        return completionHandler(.allow)
                    }
                    self.taskToFetchId.removeValue(forKey: ObjectIdentifier(task))
                    completionHandler(.cancel)
                    self.resume(fetch, id: fetchId, headers: next)
                }
            }
            return
        }
        deliverResponse(fetch, response)
        completionHandler(.allow)
    }

    private func deliverResponse(_ fetch: Fetch, _ response: URLResponse) {
        let http = response as? HTTPURLResponse
        var flat: [String] = []
        for (name, value) in http?.allHeaderFields ?? [:] {
            flat.append("\(name)".lowercased())
            flat.append("\(value)")
        }
        let status = http?.statusCode ?? 200
        fetch.callbacks.invokeMethod("response", withArguments: [
            status,
            HTTPURLResponse.localizedString(forStatusCode: status),
            flat,
            response.url?.absoluteString ?? "",
        ])
        reportUncaught()
    }

    fileprivate func fetchData(_ task: URLSessionTask, data: Data) {
        guard let context,
              let fetchId = taskToFetchId[ObjectIdentifier(task)],
              let fetch = fetches[fetchId] else { return }
        let chunk = data.withUnsafeBytes { Self.makeBytes($0, in: context) }
        fetch.callbacks.invokeMethod("chunk", withArguments: [chunk as Any])
        reportUncaught()
    }

    fileprivate func fetchComplete(_ task: URLSessionTask, error: Error?) {
        guard let fetchId = taskToFetchId.removeValue(forKey: ObjectIdentifier(task)) else { return }
        rejectedRedirects.remove(fetchId)
        guard let fetch = fetches.removeValue(forKey: fetchId) else { return }
        fetch.callbacks.invokeMethod("end", withArguments: [error.map { $0.localizedDescription as Any } ?? NSNull()])
        reportUncaught()
    }

    // MARK: SQLite

    private func installSQLite(_ native: JSValue, context: JSContext) {
        let storePath = configuration.store.path
        define(native, "sqliteOpen", { [weak self] in
            guard let self else { return }
            _ = throwing {
                guard database == nil else { throw NativeSQLite.Failure(message: "the store is already open") }
                try FileManager.default.createDirectory(at: configuration.store.deletingLastPathComponent(), withIntermediateDirectories: true)
                database = try NativeSQLite(path: storePath)
                return nil
            }
        } as @convention(block) () -> Void)

        define(native, "sqliteExec", { [weak self] (sql: String) in
            guard let self else { return }
            _ = throwing {
                try openDatabase().exec(sql)
                return nil
            }
        } as @convention(block) (String) -> Void)

        define(native, "sqliteQuery", { [weak self] (sql: String, params: JSValue, mode: Int) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing { try self.query(sql, params: params, mode: mode, context: context) } as? JSValue
        } as @convention(block) (String, JSValue, Int) -> JSValue?)

        define(native, "sqliteClose", { [weak self] in
            self?.database?.close()
            self?.database = nil
        } as @convention(block) () -> Void)
    }

    private func openDatabase() throws -> NativeSQLite {
        guard let database else { throw NativeSQLite.Failure(message: "the store is not open") }
        return database
    }

    /// Modes: 0 run, 1 run and count changes, 2 first row or null, 3 every row.
    private func query(_ sql: String, params: JSValue, mode: Int, context: JSContext) throws -> JSValue {
        let database = try openDatabase()
        var rows: [JSValue] = []
        var columns: [String] = []
        let changes = try database.query(sql, bind: { statement in
            let count = Int(params.forProperty("length")?.toInt32() ?? 0)
            for position in 0 ..< count {
                guard let value = params.atIndex(position) else { continue }
                let index = Int32(position + 1)
                if value.isNull || value.isUndefined {
                    try database.bind(statement, index: index, .null)
                } else if value.isNumber {
                    let number = value.toDouble()
                    if number.rounded() == number, abs(number) < 9.2e18 {
                        try database.bind(statement, index: index, .integer(Int64(number)))
                    } else {
                        try database.bind(statement, index: index, .real(number))
                    }
                } else if value.isBoolean {
                    try database.bind(statement, index: index, .integer(value.toBool() ? 1 : 0))
                } else if value.isString {
                    try database.bind(statement, index: index, .text(value.toString() ?? ""))
                } else {
                    var bound = false
                    try Self.withBytes(of: value) { bytes in
                        try database.bind(statement, index: index, .bytes(bytes))
                        bound = true
                    }
                    if !bound { throw NativeSQLite.Failure(message: "unsupported parameter \(position + 1)") }
                }
            }
        }, row: { statement in
            guard mode >= 2 else { return true }
            if columns.isEmpty {
                columns = (0 ..< sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
            }
            let row = JSValue(newObjectIn: context)!
            for (index, name) in columns.enumerated() {
                row.setValue(Self.column(statement, Int32(index), context: context), forProperty: name)
            }
            rows.append(row)
            return mode == 3
        })
        switch mode {
        case 1: return JSValue(int32: Int32(clamping: changes), in: context)
        case 2: return rows.first ?? JSValue(nullIn: context)
        case 3: return JSValue(object: rows, in: context)
        default: return JSValue(undefinedIn: context)
        }
    }

    private static func column(_ statement: OpaquePointer, _ index: Int32, context: JSContext) -> JSValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return JSValue(double: Double(sqlite3_column_int64(statement, index)), in: context)
        case SQLITE_FLOAT: return JSValue(double: sqlite3_column_double(statement, index), in: context)
        case SQLITE_TEXT:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let ptr = sqlite3_column_text(statement, index) else {
                return JSValue(object: "", in: context)
            }
            let text = String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self)
            return JSValue(object: text, in: context)
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            let bytes = UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, index), count: count)
            return makeBytes(bytes, in: context)
        default: return JSValue(nullIn: context)
        }
    }

    // MARK: Files

    private func installFiles(_ native: JSValue, context: JSContext) {
        let files = files
        define(native, "fsRoot", { files.root } as @convention(block) () -> String)

        define(native, "fsResolve", { [weak self] (cwd: String, path: String) -> String? in
            self?.throwing { try files.resolve(path, cwd: cwd).lexical } as? String
        } as @convention(block) (String, String) -> String?)

        define(native, "fsCanonical", { [weak self] (cwd: String, path: String) -> String? in
            self?.throwing { () -> Any? in
                let resolved = try files.resolve(path, cwd: cwd)
                guard FileManager.default.fileExists(atPath: resolved.real) else {
                    throw ConfinedFileSystem.Failure(code: "not_found", message: "\(path) does not exist")
                }
                return resolved.real
            } as? String
        } as @convention(block) (String, String) -> String?)

        define(native, "fsRead", { [weak self] (cwd: String, path: String) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing { try files.read(path, cwd: cwd).withUnsafeBytes { Self.makeBytes($0, in: context) } } as? JSValue
        } as @convention(block) (String, String) -> JSValue?)

        define(native, "fsWrite", { [weak self] (cwd: String, path: String, content: JSValue, append: Bool) in
            guard let self else { return }
            _ = throwing { () -> Any? in
                if content.isString {
                    var text = content.toString() ?? ""
                    try text.withUTF8 { try files.write(path, cwd: cwd, bytes: UnsafeRawBufferPointer($0), append: append) }
                } else {
                    var written = false
                    try Self.withBytes(of: content) { bytes in
                        try files.write(path, cwd: cwd, bytes: bytes, append: append)
                        written = true
                    }
                    if !written { throw ConfinedFileSystem.Failure(code: "invalid", message: "content must be text or bytes") }
                }
                return nil
            }
        } as @convention(block) (String, String, JSValue, Bool) -> Void)

        define(native, "fsTruncate", { [weak self] (cwd: String, path: String, size: Int) in
            _ = self?.throwing { try files.truncate(path, cwd: cwd, size: size) }
        } as @convention(block) (String, String, Int) -> Void)

        define(native, "fsFlush", { [weak self] (cwd: String, path: String) in
            _ = self?.throwing { try files.flush(path, cwd: cwd) }
        } as @convention(block) (String, String) -> Void)

        define(native, "fsRename", { [weak self] (cwd: String, source: String, destination: String) in
            _ = self?.throwing { try files.rename(source, to: destination, cwd: cwd) }
        } as @convention(block) (String, String, String) -> Void)

        define(native, "fsInfo", { [weak self] (cwd: String, path: String) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing { Self.infoValue(try files.info(path, cwd: cwd), in: context) } as? JSValue
        } as @convention(block) (String, String) -> JSValue?)

        define(native, "fsList", { [weak self] (cwd: String, path: String) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing {
                JSValue(object: try files.list(path, cwd: cwd).map { Self.infoValue($0, in: context) }, in: context)
            } as? JSValue
        } as @convention(block) (String, String) -> JSValue?)

        define(native, "fsExists", { [weak self] (cwd: String, path: String) -> Bool in
            (self?.throwing { try files.exists(path, cwd: cwd) } as? Bool) ?? false
        } as @convention(block) (String, String) -> Bool)

        define(native, "fsMkdir", { [weak self] (cwd: String, path: String, recursive: Bool) in
            _ = self?.throwing { try files.makeDirectory(path, cwd: cwd, recursive: recursive) }
        } as @convention(block) (String, String, Bool) -> Void)

        define(native, "fsRemove", { [weak self] (cwd: String, path: String, recursive: Bool, force: Bool) in
            _ = self?.throwing { try files.remove(path, cwd: cwd, recursive: recursive, force: force) }
        } as @convention(block) (String, String, Bool, Bool) -> Void)

        define(native, "fsTemp", { [weak self] (prefix: String, suffix: String, directory: Bool) -> String? in
            self?.throwing { try files.temporary(prefix: prefix, suffix: suffix, directory: directory) } as? String
        } as @convention(block) (String, String, Bool) -> String?)

        define(native, "fsOpen", { [weak self] (cwd: String, path: String, noFollow: Bool) -> Int32 in
            guard let self else { return -1 }
            return throwing { () -> Any? in
                let descriptor = try files.open(path, cwd: cwd, noFollow: noFollow)
                descriptors.insert(descriptor)
                return descriptor
            } as? Int32 ?? -1
        } as @convention(block) (String, String, Bool) -> Int32)

        define(native, "fsFdInfo", { [weak self] (descriptor: Int32) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing { () -> Any? in
                guard descriptors.contains(descriptor) else { throw ConfinedFileSystem.Failure(code: "invalid", message: "file is closed") }
                var info = stat()
                guard fstat(descriptor, &info) == 0 else { throw ConfinedFileSystem.posix("file") }
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                let path = fcntl(descriptor, F_GETPATH, &buffer) == 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : ""
                return Self.infoValue(ConfinedFileSystem.fileInfo(info, path: path), in: context)
            } as? JSValue
        } as @convention(block) (Int32) -> JSValue?)

        define(native, "fsFdRead", { [weak self] (descriptor: Int32, offset: Double, length: Int) -> JSValue? in
            guard let self, let context = JSContext.current() else { return nil }
            return throwing { () -> Any? in
                guard descriptors.contains(descriptor) else { throw ConfinedFileSystem.Failure(code: "invalid", message: "file is closed") }
                guard offset.isFinite, let position = Int64(exactly: offset), position >= 0 else {
                    throw ConfinedFileSystem.Failure(code: "invalid", message: "offset must be a finite non-negative number")
                }
                guard length > 0 else { return Self.makeBytes(UnsafeRawBufferPointer(start: nil, count: 0), in: context) }
                var data = Data(count: length)
                let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, length, off_t(position)) }
                guard count >= 0 else { throw ConfinedFileSystem.posix("file") }
                return data.withUnsafeBytes { Self.makeBytes(UnsafeRawBufferPointer(rebasing: $0.prefix(count)), in: context) }
            } as? JSValue
        } as @convention(block) (Int32, Double, Int) -> JSValue?)

        define(native, "fsFdClose", { [weak self] (descriptor: Int32) in
            guard let self, descriptors.remove(descriptor) != nil else { return }
            close(descriptor)
        } as @convention(block) (Int32) -> Void)
    }

    private static func infoValue(_ info: ConfinedFileSystem.FileInfo, in context: JSContext) -> JSValue {
        let value = JSValue(newObjectIn: context)!
        value.setValue(info.name, forProperty: "name")
        value.setValue(info.path, forProperty: "path")
        value.setValue(info.kind, forProperty: "kind")
        value.setValue(info.size, forProperty: "size")
        value.setValue(info.mtimeMs, forProperty: "mtimeMs")
        return value
    }

    // MARK: Codemode

    /// Codemode scripts this runtime is running now.
    public func runningCodemodeScripts() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.codemodeWorkers.count) }
        }
    }

    private func installCodemode(_ native: JSValue, context: JSContext) {
        let limits = configuration.codemode
        define(native, "codemodeConfig", {
            guard let limits else { return nil }
            func milliseconds(_ duration: Duration) -> Int64 {
                duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
            }
            return "{\"memoryLimitBytes\":\(limits.memoryLimitBytes),"
                + "\"computeBudgetMs\":\(milliseconds(limits.computeBudget)),"
                + "\"wallClockLimitMs\":\(milliseconds(limits.wallClockLimit)),"
                + "\"maxConcurrent\":\(CodemodeAdmission.maxConcurrent)}"
        } as @convention(block) () -> String?)

        define(native, "codemodeStart", { [weak self] (dataJSON: String, onMessage: JSValue, onFailure: JSValue) -> Int in
            guard let self else { return 0 }
            return (throwing {
                guard let limits else { throw CodemodeWorker.Failure.missingResource("codemode limits") }
                let id = nextCodemodeWorker
                nextCodemodeWorker += 1
                let message = Unchecked(value: onMessage)
                let failure = Unchecked(value: onFailure)
                let worker = try CodemodeWorker(limits: limits, callbacks: .init(
                    message: { [weak self] json in
                        self?.queue.async {
                            guard let self, self.codemodeWorkers[id] != nil else { return }
                            message.value.call(withArguments: [json])
                            self.reportUncaught()
                        }
                    },
                    failure: { [weak self] kind, text in
                        self?.queue.async {
                            guard let self, self.codemodeWorkers[id] != nil else { return }
                            failure.value.call(withArguments: [kind, text])
                            self.reportUncaught()
                        }
                    },
                    exit: { [weak self] in
                        self?.queue.async { self?.codemodeWorkers.removeValue(forKey: id) }
                    }
                ))
                codemodeWorkers[id] = worker
                worker.start(dataJSON: dataJSON)
                return id
            } as? Int) ?? 0
        } as @convention(block) (String, JSValue, JSValue) -> Int)

        define(native, "codemodePost", { [weak self] (id: Int, json: String) in
            self?.codemodeWorkers[id]?.post(json)
        } as @convention(block) (Int, String) -> Void)

        define(native, "codemodeStop", { [weak self] (id: Int) in
            self?.codemodeWorkers.removeValue(forKey: id)?.stop()
        } as @convention(block) (Int) -> Void)
    }

    // MARK: MCP servers in process

    private func installMCP(_ native: JSValue) {
        let servers = configuration.mcpServers
        let sessionName = configuration.sessionName
        define(native, "mcpServers", {
            let list: [[String: Any]] = servers.map { server in
                let timeout = server.requestTimeout.components
                return [
                    "name": server.name,
                    "timeoutMs": timeout.seconds * 1000 + timeout.attoseconds / 1_000_000_000_000_000,
                    "replayReadOnly": server.replayReadOnly,
                ]
            }
            guard let data = try? JSONSerialization.data(withJSONObject: list) else { return "[]" }
            return String(decoding: data, as: UTF8.self)
        } as @convention(block) () -> String)

        define(native, "mcpConnect", { [weak self] (name: String, onMessage: JSValue) -> Int in
            guard let self, let server = servers.first(where: { $0.name == name }) else { return 0 }
            let id = nextMCPConnection
            nextMCPConnection += 1
            let onMessage = Unchecked(value: onMessage)
            mcpConnections[id] = server.connect { [weak self] message in
                self?.queue.async {
                    guard let self, self.mcpConnections[id] != nil, self.context != nil else { return }
                    onMessage.value.call(withArguments: [message])
                    self.reportUncaught()
                }
            }
            return id
        } as @convention(block) (String, JSValue) -> Int)

        define(native, "mcpSend", { [weak self] (id: Int, message: String) in
            self?.mcpConnections[id]?.send(message)
        } as @convention(block) (Int, String) -> Void)

        define(native, "mcpClose", { [weak self] (id: Int) in
            self?.mcpConnections.removeValue(forKey: id)?.close()
        } as @convention(block) (Int) -> Void)

        let remotes = configuration.remoteMCPServers
        define(native, "mcpRemoteServers", {
            func milliseconds(_ duration: Duration) -> Int64 {
                duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
            }
            let list: [[String: Any]] = remotes.map { server in
                [
                    "name": server.name,
                    "url": server.url.absoluteString,
                    "timeoutMs": milliseconds(server.requestTimeout),
                    "connectTimeoutMs": milliseconds(server.connectTimeout),
                ]
            }
            guard let data = try? JSONSerialization.data(withJSONObject: list) else { return "[]" }
            return String(decoding: data, as: UTF8.self)
        } as @convention(block) () -> String)

        define(native, "mcpApprove", { [weak self] (server: String, tool: String, readOnly: Bool, argumentsJSON: String, callerJSON: String, callback: JSValue) -> Int in
            guard let self else { return 0 }
            let id = nextMCPApproval
            nextMCPApproval += 1
            let callback = Unchecked(value: callback)
            let caller = (try? JSONSerialization.jsonObject(with: Data(callerJSON.utf8))) as? [String: Any]
            let model = (caller?["model"] as? [String: Any]).flatMap { model -> String? in
                guard let provider = model["provider"] as? String, let modelId = model["id"] as? String else { return nil }
                return "\(provider)/\(modelId)"
            }
            let call = PiMCPToolCall(
                server: server,
                tool: tool,
                readOnly: readOnly,
                argumentsJSON: argumentsJSON,
                sessionName: caller?["sessionName"] as? String,
                model: model
            )
            let remote = remotes.first { $0.name == server }
            mcpApprovals[id] = Task {
                let refusal = if let remote { await remote.approve(call) } else { "No MCP server named \(server) was added on this device." }
                self.queue.async {
                    guard self.mcpApprovals.removeValue(forKey: id) != nil, self.context != nil else { return }
                    callback.value.call(withArguments: [refusal ?? NSNull()])
                    self.reportUncaught()
                }
            }
            return id
        } as @convention(block) (String, String, Bool, String, String, JSValue) -> Int)

        define(native, "mcpApproveCancel", { [weak self] (id: Int) in
            self?.mcpApprovals.removeValue(forKey: id)?.cancel()
        } as @convention(block) (Int) -> Void)

        define(native, "sessionName", { [weak self] (callback: JSValue) in
            let callback = Unchecked(value: callback)
            Task {
                let name = await sessionName?()
                self?.queue.async {
                    guard let self, self.context != nil else { return }
                    callback.value.call(withArguments: [name ?? NSNull()])
                    self.reportUncaught()
                }
            }
        } as @convention(block) (JSValue) -> Void)
    }

    // MARK: Bytes

    /// A new `Uint8Array` holding a copy of `bytes`.
    static func makeBytes(_ bytes: UnsafeRawBufferPointer, in context: JSContext) -> JSValue {
        let ref = context.jsGlobalContextRef
        let array = JSObjectMakeTypedArray(ref, kJSTypedArrayTypeUint8Array, bytes.count, nil)!
        if bytes.count > 0, let base = bytes.baseAddress, let target = JSObjectGetTypedArrayBytesPtr(ref, array, nil) {
            target.copyMemory(from: base, byteCount: bytes.count)
        }
        return JSValue(jsValueRef: array, in: context)
    }

    /// Calls `body` with the bytes of a typed array or ArrayBuffer; does nothing for other values. The pointer is
    /// valid only inside `body`, which must make no JavaScriptCore calls.
    private static func withBytes(of value: JSValue, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let context = value.context else { return }
        let ref = context.jsGlobalContextRef
        let type = JSValueGetTypedArrayType(ref, value.jsValueRef, nil)
        guard type != kJSTypedArrayTypeNone else { return }
        guard let object = JSValueToObject(ref, value.jsValueRef, nil) else { return }
        if type == kJSTypedArrayTypeArrayBuffer {
            let length = JSObjectGetArrayBufferByteLength(ref, object, nil)
            if length == 0 { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
            guard let base = JSObjectGetArrayBufferBytesPtr(ref, object, nil) else {
                throw ConfinedFileSystem.Failure(code: "invalid", message: "ArrayBuffer bytes are unavailable")
            }
            return try body(UnsafeRawBufferPointer(start: base, count: length))
        }
        let offset = JSObjectGetTypedArrayByteOffset(ref, object, nil)
        let length = JSObjectGetTypedArrayByteLength(ref, object, nil)
        if length == 0 { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
        guard let base = JSObjectGetTypedArrayBytesPtr(ref, object, nil) else {
            throw ConfinedFileSystem.Failure(code: "invalid", message: "typed array bytes are unavailable")
        }
        try body(UnsafeRawBufferPointer(start: base.advanced(by: offset), count: length))
    }

    private static func describe(_ value: JSValue) -> String {
        let message = value.forProperty("message")?.toString()
        let stack = value.forProperty("stack")?.toString()
        if let message, message != "undefined" {
            return stack.map { $0 == "undefined" ? message : "\(message)\n\($0)" } ?? message
        }
        return value.toString() ?? "unknown error"
    }
}

/// A JSValue that crosses from the credential provider's task back to the JS queue, which owns it.
private final class Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(value: Value) { self.value = value }
}

/// One `fetch` of the JS context: its request as JS built it, and the task carrying it now. Owned by the JS queue.
private final class Fetch {
    let request: URLRequest
    let session: URLSession
    let callbacks: JSValue
    let proxyCacheKey: String?
    /// The credentials of the remote MCP server on the request's origin, which the runtime adds.
    let authorization: (any PiMCPAuthorization)?
    var task: URLSessionDataTask?
    /// The `Authorization` the runtime added to the current task, which a refusal reports back.
    var sentAuthorization: String?
    /// The request was sent again after a refusal; it is never sent a third time.
    var replayed = false

    init(
        request: URLRequest,
        session: URLSession,
        callbacks: JSValue,
        proxyCacheKey: String?,
        authorization: (any PiMCPAuthorization)?
    ) {
        self.request = request
        self.session = session
        self.callbacks = callbacks
        self.proxyCacheKey = proxyCacheKey
        self.authorization = authorization
    }
}

/// URLSession delegate whose callbacks arrive on the runtime's queue (its delegate queue runs there).
private final class FetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var runtime: PiRuntime?

    init(runtime: PiRuntime) {
        self.runtime = runtime
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let runtime else { return completionHandler(nil) }
        runtime.fetchRedirect(task, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let runtime else { return completionHandler(.cancel) }
        runtime.fetchResponse(dataTask, response: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        runtime?.fetchData(dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        runtime?.fetchComplete(task, error: error)
    }
}
