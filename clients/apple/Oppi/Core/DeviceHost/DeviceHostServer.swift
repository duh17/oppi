import Foundation
import OSLog
import PiDeviceKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DeviceHost")

/// In-process HTTP request envelope handled by `DeviceHostServer`.
struct DeviceHostHTTPRequest: Sendable {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data?

    func header(_ name: String) -> String? {
        let needle = name.lowercased()
        return headers.first { $0.key.lowercased() == needle }?.value
    }
}

/// In-process HTTP response produced by `DeviceHostServer`.
struct DeviceHostHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    static func json(_ statusCode: Int, data: Data, extraHeaders: [String: String] = [:]) -> Self {
        var headers = extraHeaders
        headers["Content-Type"] = "application/json; charset=utf-8"
        headers["Content-Length"] = String(data.count)
        return Self(statusCode: statusCode, headers: headers, body: data)
    }

    static func json<T: Encodable>(_ statusCode: Int, value: T, extraHeaders: [String: String] = [:]) -> Self {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        return json(statusCode, data: data, extraHeaders: extraHeaders)
    }

    static func error(_ statusCode: Int, message: String) -> Self {
        struct ErrorBody: Encodable { let error: String }
        return json(statusCode, value: ErrorBody(error: message))
    }
}

/// In-process Oppi server answering the protocol subset required for on-device sessions:
/// - `/health`, `/server/info` (capabilities & features hiding unsupported server features),
///   `/server/provider-quotas` (empty snapshot so connected providers report no usage cleanly),
///   `/models` (through `DeviceModelCatalog`) and `/provider-auth/*` (forwarded to the JS provider host,
///   `DeviceProviderHost`)
/// - `/model-jobs` (the Models page's jobs that live on the device, `DeviceModelJobsHandler`)
/// - `/workspaces`, `/skills` (empty), `/workspaces/:wid/worktrees` (empty)
/// - `/host/directories`, `/host/path/status` (candidate folders directly inside `Documents/`)
/// - `/sessions/recent`, `/workspaces/:wid/sessions`, `/workspaces/:wid/session-buckets`,
///   `/workspaces/:wid/attention`, `POST /workspaces/:wid/sessions`, `/sessions/:sid`,
///   `/sessions/:sid/dialogs`, `/workspaces/:wid/sessions/:sid{,/trace-page,/events,/stop,/command}`
/// - Workspace file routes: `/workspaces/:wid/contents/...`, `/workspaces/:wid/paths`,
///   `/files/current?origin=workspace|session&...`, `/files/current/sidecars`
/// - WebSockets: `/app/events/stream`, `/workspaces/:wid/sessions/:sid/stream`
/// - `/server/resources/extensions{,/:id,/:id/enabled}` for the built-in on-device plugins
///   (`DeviceHostServer+LocalAssist.swift`)
///
/// Unknown and server-only routes (saved Agents, schedules, MCP, server dictation, push,
/// pairing approvals, Git, host files) are refused with 404.
actor DeviceHostServer {
    typealias FrameSink = @Sendable (String) -> Void

    struct LocalWorkspace: Sendable {
        var workspace: Workspace
        var folderName: String
        var folderURL: URL
        var sessionsDirectoryURL: URL
    }

    private struct PersistedWorkspace: Codable, Sendable {
        let id: String
        let name: String
        let description: String?
        let icon: IconChoice?
        var systemPrompt: String?
        let folderName: String
        let createdAt: Double
        let updatedAt: Double
    }

    private struct WorkspacesRegistryFile: Codable, Sendable {
        var workspaces: [PersistedWorkspace] = []
    }

    private struct PersistedDefaultModel: Codable, Sendable {
        let provider: String
        let modelId: String
    }

    private final class DefaultModelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DeviceDefaultModelRef?

        init(_ initial: DeviceDefaultModelRef?) {
            value = initial
        }

        var current: DeviceDefaultModelRef? {
            lock.withLock { value }
        }

        func set(_ next: DeviceDefaultModelRef?) {
            lock.withLock { value = next }
        }
    }

    struct SessionSocket: Sendable {
        let id: UUID
        let sessionId: String
        let workspaceId: String
        let send: FrameSink
        /// Ends the socket from the host's side; its client reconnects.
        let close: @Sendable () -> Void
        var attached = false
        /// The socket's latest `attach`: the runtime tags each conversation frame with the attach it belongs to.
        var generation = 0
        /// Conversation frames the runtime sent while its `attach` was answering; they follow its first frame.
        var attaching: [JSONValue]?
    }

    struct AppEventSocket: Sendable {
        let id: UUID
        let send: FrameSink
    }

    let displayName: String
    let storage: DeviceHostStorage
    let runtime: any DeviceSessionRuntime
    private let defaultModelBox: DefaultModelBox
    private let endpointStore: any DeviceModelEndpointStoring
    private let modelCatalog: DeviceModelCatalog
    let providerHost: DeviceProviderHost
    private let modelEndpointsHandler: DeviceModelEndpointsHandler
    private let startedAt = Date()
    let runtimeEpoch = "device-host-\(UUID().uuidString.lowercased().prefix(8))"

    var workspaces: [String: LocalWorkspace] = [:]
    private var workspaceOrder: [String] = []
    var localAssist: DeviceHostLocalAssist
    var sessionSockets: [UUID: SessionSocket] = [:]
    var appEventSockets: [UUID: AppEventSocket] = [:]
    private var eventPumpTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Error>?
    /// Set once by `stop()`: the host never prepares, opens or resumes anything again.
    private(set) var isStopped = false

    init(
        displayName: String = "This iPhone",
        storage: DeviceHostStorage,
        runtime: any DeviceSessionRuntime,
        providerCredentialStore: any DeviceProviderCredentialStoring = KeychainDeviceProviderCredentialStore.app,
        /// The runtimes' credentials over `providerCredentialStore`: the one store every runtime of the app
        /// shares (`.app`), so its per-provider write lock covers them all.
        credentials: PiCredentialStore,
        installationId: @escaping @Sendable () throws -> String = DeviceHostInstallationID.current,
        endpointStore: (any DeviceModelEndpointStoring)? = nil,
        modelCatalogSource: (any DeviceModelCatalogSource)? = nil,
        modelCatalogPersonalizer: (any DeviceModelCatalogPersonalizing)? = nil,
        proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)? = nil,
        endpointProbeFetcher: DeviceModelEndpointsHandler.ProbeFetcher? = nil,
        localAssistBackend: any LocalAssistBackend = LocalAssist.systemBackend()
    ) {
        self.displayName = displayName
        self.storage = storage
        self.runtime = runtime
        self.localAssist = DeviceHostLocalAssist(backend: localAssistBackend, settingsURL: storage.builtInPluginsURL)
        let defaultModelBox = DefaultModelBox(Self.loadPersistedDefaultModel(from: storage.defaultModelURL))
        self.defaultModelBox = defaultModelBox
        let resolvedEndpointStore: any DeviceModelEndpointStoring = endpointStore
            ?? FileDeviceModelEndpointStore(fileURL: storage.modelEndpointsURL)
        self.endpointStore = resolvedEndpointStore
        let resolvedCatalogSource: any DeviceModelCatalogSource = modelCatalogSource
            ?? PiDeviceCatalogModelSource(endpointStore: resolvedEndpointStore)
        let personalizer: any DeviceModelCatalogPersonalizing = modelCatalogPersonalizer
            ?? OpenRouterModelPersonalizer(
                credentialStore: providerCredentialStore,
                cacheURL: storage.openRouterAllowedModelsURL
            )
        self.modelCatalog = DeviceModelCatalog(
            source: resolvedCatalogSource,
            credentialStore: providerCredentialStore,
            defaultModel: { defaultModelBox.current },
            personalizer: personalizer
        )
        let providerHost = DeviceProviderHost(
            configuration: .init(
                directoryURL: storage.providerHostURL,
                credentials: credentials,
                installationId: installationId,
                customEndpointsProvider: { resolvedEndpointStore.list() },
                proxyRouteProvider: proxyRouteProvider
            ),
            onCredentialChanged: { providerId in
                await personalizer.clearCache(for: providerId)
                let hasCredential = (try? providerCredentialStore.list().contains { $0.providerId == providerId }) ?? false
                if hasCredential {
                    Task.detached(priority: .utility) {
                        _ = await personalizer.allowedModelIds(for: providerId)
                    }
                }
            }
        )
        self.providerHost = providerHost
        self.modelEndpointsHandler = DeviceModelEndpointsHandler(
            endpointStore: resolvedEndpointStore,
            credentialStore: providerCredentialStore,
            proxyRouteProvider: proxyRouteProvider,
            probeFetcher: endpointProbeFetcher,
            onEndpointsChanged: { [runtime] endpoints in
                await runtime.setCustomEndpoints(endpoints)
                await providerHost.setCustomEndpoints(endpoints)
            }
        )
    }

    deinit {
        eventPumpTask?.cancel()
    }

    /// Ensure persisted + default workspaces exist, start pumping runtime events, and resume any
    /// interrupted turns. Clears `prepareTask` on failure so subsequent calls can retry.
    func prepareIfNeeded() async {
        guard !isStopped else { return }
        if let existing = prepareTask {
            do {
                try await existing.value
                return
            } catch {
                // Previous attempt failed and cleared `prepareTask`; fall through to retry.
            }
        }
        let task = Task<Void, Error> { [weak self] in
            guard let self else { return }
            try await self.prepare()
        }
        prepareTask = task
        do {
            try await task.value
        } catch {
            logger.error("Failed to prepare device host: \(error.localizedDescription, privacy: .public)")
            prepareTask = nil
        }
    }

    /// Checks `isStopped` after every `await`: a host stopped meanwhile opens and resumes
    /// nothing more, so a closed runtime is never refilled.
    private func prepare() async throws {
        guard !isStopped else { return }
        // Start pumping runtime events before opening/resuming so revived events are never dropped.
        if eventPumpTask == nil {
            let stream = runtime.events()
            eventPumpTask = Task { [weak self] in
                for await event in stream {
                    guard let self else { break }
                    await self.handleRuntimeEvent(event)
                }
            }
        }

        let persisted = try Self.loadPersistedWorkspaces(from: storage.workspacesRegistryURL)
        var records = persisted.workspaces
        let defaultId = DeviceHostIdentity.defaultWorkspaceId
        let defaultName = DeviceHostIdentity.defaultWorkspaceName
        var needsRegistryWrite = false

        if records.isEmpty {
            let now = Date().timeIntervalSince1970
            records.insert(PersistedWorkspace(
                id: defaultId,
                name: defaultName,
                description: String(localized: "Files stored on this device in Files › Oppi"),
                icon: .symbol("folder"),
                folderName: DeviceHostStorage.sanitizedFolderName(defaultName),
                createdAt: now,
                updatedAt: now
            ), at: 0)
            needsRegistryWrite = true
        }

        var loadedWorkspaces: [String: LocalWorkspace] = [:]
        var loadedOrder: [String] = []

        for item in records {
            let folderURL = storage.workspaceURL(folderName: item.folderName)
            let sessionsDir = storage.workspaceStoreDirectoryURL(workspaceId: item.id)
            _ = try storage.ensureDirectories(workspaceFolderName: item.folderName)
            try await runtime.openWorkspace(DeviceRuntimeWorkspaceConfig(
                workspaceId: item.id,
                workspaceURL: folderURL,
                sessionsDirectoryURL: sessionsDir,
                systemPrompt: item.systemPrompt
            ))
            guard !isStopped else { return }
            let workspace = Self.makeWorkspaceModel(from: item, folderURL: folderURL)
            loadedWorkspaces[item.id] = LocalWorkspace(
                workspace: workspace,
                folderName: item.folderName,
                folderURL: folderURL,
                sessionsDirectoryURL: sessionsDir
            )
            loadedOrder.append(item.id)
        }

        workspaces = loadedWorkspaces
        workspaceOrder = loadedOrder

        if needsRegistryWrite {
            try persistWorkspaces()
        }

        for workspaceId in loadedOrder {
            guard !isStopped else { return }
            try await runtime.resumeInterruptedSessions(workspaceId: workspaceId)
        }
    }

    /// Stops the host for good: sockets and side calls end, and a prepare in flight is
    /// awaited, so once this returns nothing opens or resumes on the runtime again and the
    /// caller can close it.
    func stop() async {
        isStopped = true
        eventPumpTask?.cancel()
        eventPumpTask = nil
        localAssist.cancelAll()
        sessionSockets.removeAll()
        appEventSockets.removeAll()
        await providerHost.close()
        _ = try? await prepareTask?.value
    }

    /// Workspace folder URL for `workspaceId` (for Files visibility & tests).
    func workspaceFolderURL(for workspaceId: String = DeviceHostIdentity.defaultWorkspaceId) async -> URL? {
        await prepareIfNeeded()
        return workspaces[workspaceId]?.folderURL
    }

    /// Per-workspace session store directory URL (always outside the workspace folder).
    func sessionStoreURL(for workspaceId: String = DeviceHostIdentity.defaultWorkspaceId) async -> URL? {
        await prepareIfNeeded()
        return workspaces[workspaceId]?.sessionsDirectoryURL
    }

    // MARK: - HTTP Routing

    func handleHTTP(_ request: DeviceHostHTTPRequest) async -> DeviceHostHTTPResponse {
        await prepareIfNeeded()
        guard !isStopped else { return .error(503, message: "This device's host is off") }

        let method = request.method.uppercased()
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        let rawPath = components?.path ?? request.url.path
        let percentEncodedPath = components?.percentEncodedPath ?? request.url.path
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let queryItems = components?.queryItems ?? []

        func query(_ name: String) -> String? {
            queryItems.first { $0.name == name }?.value
        }

        switch (method, segments) {
        case ("GET", ["health"]):
            return .json(200, value: ["ok": true])

        case ("GET", ["server", "info"]):
            return await handleServerInfo()

        case ("GET", ["server", "provider-quotas"]):
            return .json(200, value: ProviderQuotasInfo(providers: [], fetchedAt: Int(Date.nowMs())))

        case ("GET", ["workspaces"]):
            return await handleListWorkspaces()

        case ("POST", ["workspaces"]):
            return await handleCreateWorkspace(body: request.body)

        case ("PUT", let parts) where parts.count == 2 && parts[0] == "workspaces":
            return await handleUpdateWorkspace(workspaceId: parts[1], body: request.body)

        case ("DELETE", let parts) where parts.count == 2 && parts[0] == "workspaces":
            return await handleDeleteWorkspace(workspaceId: parts[1])

        case ("PUT", ["server", "resources", "pi", "default-model"]):
            return await handleSetDefaultModel(body: request.body)

        case ("GET", ["skills"]):
            return .json(200, data: Data("{\"skills\":[]}".utf8))

        case ("GET", ["host", "directories"]):
            return handleListHostDirectories()

        case ("GET", ["host", "path", "status"]):
            return handleGetHostPathStatus(path: query("path"))

        case ("GET", ["sessions", "recent"]):
            return await handleListRecentSessions()

        case ("GET", let parts) where parts.count == 2 && parts[0] == "sessions":
            return await handleGetSessionRecord(sessionId: parts[1])

        case ("GET", let parts) where parts.count == 3 && parts[0] == "sessions" && parts[2] == "dialogs":
            return await handleGetSessionDialogs(sessionId: parts[1])

        case ("GET", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "worktrees":
            guard workspaces[parts[1]] != nil else { return .error(404, message: "Workspace not found") }
            return .json(200, data: Data("{\"worktrees\":[]}".utf8))

        case ("GET", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "attention":
            return handleWorkspaceAttention(workspaceId: parts[1])

        case ("GET", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "session-buckets":
            return handleWorkspaceSessionBuckets(workspaceId: parts[1], beforeMs: query("beforeMs"))

        case ("GET", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "sessions":
            return await handleListWorkspaceSessions(
                workspaceId: parts[1],
                sinceMs: query("sinceMs").flatMap(Int64.init),
                untilMs: query("untilMs").flatMap(Int64.init)
            )

        case ("POST", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "sessions":
            return await handleCreateSession(workspaceId: parts[1], body: request.body)

        case ("GET", let parts) where parts.count == 4 && parts[0] == "workspaces" && parts[2] == "sessions":
            return await handleGetWorkspaceSession(workspaceId: parts[1], sessionId: parts[3])

        case ("DELETE", let parts) where parts.count == 4 && parts[0] == "workspaces" && parts[2] == "sessions":
            return await handleDeleteSession(workspaceId: parts[1], sessionId: parts[3])

        case ("GET", let parts) where parts.count == 5 && parts[0] == "workspaces" && parts[2] == "sessions" && parts[4] == "trace-page":
            return await handleGetTracePage(workspaceId: parts[1], sessionId: parts[3])

        case ("GET", let parts) where parts.count == 5 && parts[0] == "workspaces" && parts[2] == "sessions" && parts[4] == "events":
            return await handleGetSessionEvents(workspaceId: parts[1], sessionId: parts[3])

        case ("POST", let parts) where parts.count == 5 && parts[0] == "workspaces" && parts[2] == "sessions" && parts[4] == "stop":
            return await handleStopSession(workspaceId: parts[1], sessionId: parts[3])

        case ("POST", let parts) where parts.count == 5 && parts[0] == "workspaces" && parts[2] == "sessions" && parts[4] == "command":
            return await handleHTTPCommand(workspaceId: parts[1], sessionId: parts[3], body: request.body)

        case ("GET", let parts) where parts.count >= 3 && parts[0] == "workspaces" && parts[2] == "contents":
            let relPath = parts.dropFirst(3).joined(separator: "/")
            return handleListDirectory(workspaceId: parts[1], relativePath: relPath, after: query("after"))

        case ("GET", let parts) where parts.count == 3 && parts[0] == "workspaces" && parts[2] == "paths":
            return handleFileIndex(workspaceId: parts[1], ifNoneMatch: request.header("If-None-Match"))

        case ("GET", ["files", "current"]), ("HEAD", ["files", "current"]):
            return await handleCurrentFile(
                headOnly: method == "HEAD",
                origin: query("origin"),
                workspaceId: query("workspaceId"),
                sessionId: query("sessionId"),
                path: query("path"),
                ifNoneMatch: request.header("If-None-Match")
            )

        case ("GET", ["files", "current", "sidecars"]):
            guard let origin = query("origin"), origin == "workspace" || origin == "session" else {
                return .error(404, message: "Route not supported on this device")
            }
            return .json(200, data: Data("{\"names\":[]}".utf8))

        default:
            if let handled = handleBuiltInPluginRoute(
                method: method, segments: segments, plugins: query("plugins") == "true", body: request.body
            ) {
                return handled
            }
            if let handled = await handleDevicePiRoute(method: method, path: percentEncodedPath, body: request.body) {
                return handled
            }
            // Unknown and server-only routes are explicitly refused, never stubbed.
            return .error(404, message: "Route not supported on this device")
        }
    }

    // MARK: - HTTP Handlers

    private func handleServerInfo() async -> DeviceHostHTTPResponse {
        let allSessions = (try? await runtime.listSessions(workspaceId: nil)) ?? []
        let activeCount = allSessions.filter { $0.status == .busy || $0.status == .starting || $0.status == .ready }.count
        let modelCount = (try? await modelCatalog.listModelsResponse().models.count) ?? 0
        let uptime = max(1, Int(Date().timeIntervalSince(startedAt)))

        let capabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1),
            agentCapabilities: nil,
            workspaceFileEditing: nil,
            skillFileEditing: nil,
            piFileEditing: nil,
            oppiFileEditing: nil,
            fileEditOrigins: nil,
            sessionEngines: .init(
                version: 1,
                default: SessionEngine.durable.rawValue,
                engines: [SessionEngine.durable.rawValue]
            ),
            durableSessions: nil,
            speech: nil,
            liveVoice: nil,
            pushNotifications: nil,
            conversationStream: .init(version: 3),
            promptContext: nil,
            // Its sidebar lists views the app draws natively (`deviceHostSidebar`); it serves no plugin page.
            screens: .init(v: PluginScreens.version),
            pins: nil,
            internalUrlViews: nil,
            renderPreview: nil,
            host: .init(version: 1, sandbox: false, shell: false),
            sessionDismiss: nil,
            surfaces: .init(
                version: 1,
                agents: false,
                extensions: true,
                pairingApprovals: false,
                git: false,
                serverSettings: false,
                piExtensions: false,
                reload: false,
                sessionSearch: false
            ),
            customEndpoints: .init(
                version: 1,
                apis: CustomEndpointApi.allCases.map(\.rawValue)
            ),
            modelJobs: .init(version: 1),
            sessionCommands: .init(
                version: 1,
                commands: Self.hostSessionCommands.union(runtime.runtimeCommands).sorted()
            )
        )

        let info = ServerInfo(
            name: displayName,
            version: "1.0.0-device",
            uptime: uptime,
            os: "ios",
            arch: "arm64",
            hostname: DeviceHostIdentity.host,
            nodeVersion: "in-process",
            piVersion: "1.10.0",
            configVersion: 1,
            identity: .init(fingerprint: DeviceHostIdentity.serverId, keyId: "device-local", algorithm: "in-process"),
            uploadProtocol: nil,
            images: nil,
            capabilities: capabilities,
            stats: .init(
                workspaceCount: workspaces.count,
                activeSessionCount: activeCount,
                totalSessionCount: allSessions.count,
                skillCount: 0,
                modelCount: modelCount
            ),
            sidebar: Self.deviceHostSidebar,
            serverMenu: [],
            chat: nil,
            places: [],
            features: Self.deviceHostFeatures
        )
        return .json(200, value: info)
    }

    private func handleDevicePiRoute(method: String, path: String, body: Data?) async -> DeviceHostHTTPResponse? {
        if let auth = await providerHost.handle(method: method, path: path, body: body) {
            return auth
        }
        let handled: DeviceHostRouteResponse?
        if let endpoints = await modelEndpointsHandler.handle(method: method, path: path, body: body) {
            handled = endpoints
        } else if let jobs = await modelJobsHandler.handle(method: method, path: path, body: body) {
            handled = jobs
        } else {
            handled = await modelCatalog.handle(method: method, path: path)
        }
        guard let response = handled else { return nil }
        return DeviceHostHTTPResponse(
            statusCode: response.statusCode,
            headers: [
                "Content-Type": response.contentType,
                "Content-Length": String(response.body.count),
            ],
            body: response.body
        )
    }

    /// The id of This iPhone's MCP Servers view. The host serves no plugin page (`/screens/stream`): the app draws
    /// the view itself.
    static let mcpServersViewId = "device.mcpServers"

    /// The host's sidebar views: MCP Servers while its experiment is on, the page the app draws for any host's
    /// `ServerFeature.mcp` view (`McpServersRouteViewController`), so This iPhone's sidebar has the row a server's has.
    static var deviceHostSidebar: [PluginScreenSidebarEntry] {
        guard PlatformCapabilities.deviceMcp else { return [] }
        return [PluginScreenSidebarEntry(
            id: mcpServersViewId, title: String(localized: "MCP Servers"), icon: IconRole.entityMcpServer.appleName,
            order: 50, scopes: ["server"], feature: ServerFeature.mcp.rawValue, at: "sidebar"
        )]
    }

    /// Feature switches advertised by the in-process device host (strictly the shared `ServerFeature` keys).
    static var deviceHostFeatures: [String: Bool] { [
        ServerFeature.schedules.rawValue: false,
        // On while its MCP Servers view is listed (`deviceHostSidebar`).
        ServerFeature.mcp.rawValue: PlatformCapabilities.deviceMcp,
        ServerFeature.liveStreams.rawValue: false,
        ServerFeature.providerAuth.rawValue: true,
    ] }

    private func handleListWorkspaces() async -> DeviceHostHTTPResponse {
        struct Response: Encodable {
            let serverNow: Int64
            let workspaces: [Workspace]
            let summaries: [WorkspaceListSummary]
        }

        let sessions = (try? await runtime.listSessions(workspaceId: nil)) ?? []
        let ordered = workspaceOrder.compactMap { workspaces[$0]?.workspace }
        let summaries: [WorkspaceListSummary] = ordered.map { ws in
            let wsSessions = sessions.filter { $0.workspaceId == ws.id }
            let activeCount = wsSessions.filter { $0.status != .stopped }.count
            let stoppedCount = wsSessions.filter { $0.status == .stopped }.count
            let latest = wsSessions.map(\.lastActivity).max()
            return WorkspaceListSummary(
                workspaceId: ws.id,
                activeCount: activeCount,
                stoppedCount: stoppedCount,
                hasAttention: false,
                hasErrorRoot: false,
                latestActivity: latest,
                gitSummary: WorkspaceGitSummary(isGitRepo: false, changedCount: 0, ahead: nil, behind: nil),
                hasGitSummarySnapshot: true
            )
        }
        return .json(200, value: Response(
            serverNow: Date.nowMs(),
            workspaces: ordered,
            summaries: summaries
        ))
    }

    private func handleListHostDirectories() -> DeviceHostHTTPResponse {
        struct Response: Encodable { let directories: [HostDirectory] }
        let existingFolders = Set(workspaces.values.map(\.folderName))
        let directories = storage.listCandidateWorkspaceDirectories(excludingFolderNames: existingFolders)
        return .json(200, value: Response(directories: directories))
    }

    private func handleGetHostPathStatus(path: String?) -> DeviceHostHTTPResponse {
        struct Response: Encodable { let status: HostPathStatus }
        let status = storage.hostPathStatus(rawPath: path ?? "")
        return .json(200, value: Response(status: status))
    }

    private func isFolderAlreadyWorkspace(_ folderName: String) -> Bool {
        let targetLower = folderName.lowercased()
        let targetReal = DeviceHostStorage.realpath(storage.workspaceURL(folderName: folderName).path)
        return workspaces.values.contains { existing in
            if existing.folderName.lowercased() == targetLower { return true }
            if let targetReal, let existingReal = DeviceHostStorage.realpath(existing.folderURL.path) {
                return existingReal == targetReal
            }
            return false
        }
    }

    private func handleCreateWorkspace(body: Data?) async -> DeviceHostHTTPResponse {
        struct Body: Decodable {
            let name: String
            let description: String?
            let icon: IconChoice?
            let systemPrompt: String?
            let hostMount: String?
        }
        struct Response: Encodable { let workspace: Workspace }

        guard let body, let decoded = try? JSONDecoder().decode(Body.self, from: body) else {
            return .error(400, message: "Invalid workspace body")
        }
        let trimmed = decoded.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .error(400, message: "Workspace name is required")
        }

        let id = "local-\(UUID().uuidString.lowercased().prefix(8))"
        let trimmedHostMount = decoded.hostMount?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let folderName: String
        if trimmedHostMount.isEmpty {
            let existingFolders = Set(workspaces.values.map(\.folderName))
            folderName = storage.uniqueWorkspaceFolderName(
                desired: trimmed,
                existingFolderNames: existingFolders
            )
        } else {
            do {
                folderName = try storage.resolveExistingWorkspaceFolderName(forHostMount: trimmedHostMount)
            } catch let error as DeviceHostStorage.PathError {
                return mapPathError(error)
            } catch {
                return .error(400, message: error.localizedDescription)
            }
            if isFolderAlreadyWorkspace(folderName) {
                return .error(409, message: "A workspace already uses this folder")
            }
        }
        let folderURL = storage.workspaceURL(folderName: folderName)
        let sessionsDir = storage.workspaceStoreDirectoryURL(workspaceId: id)
        let systemPrompt = decoded.systemPrompt?.isEmpty == false ? decoded.systemPrompt : nil
        do {
            _ = try storage.ensureDirectories(workspaceFolderName: folderName)
            try await runtime.openWorkspace(DeviceRuntimeWorkspaceConfig(
                workspaceId: id,
                workspaceURL: folderURL,
                sessionsDirectoryURL: sessionsDir,
                systemPrompt: systemPrompt
            ))
        } catch let error as DeviceHostStorage.PathError {
            return mapPathError(error)
        } catch {
            return .error(500, message: error.localizedDescription)
        }

        let now = Date()
        let persisted = PersistedWorkspace(
            id: id,
            name: trimmed,
            description: decoded.description,
            icon: decoded.icon ?? .symbol("folder"),
            systemPrompt: systemPrompt,
            folderName: folderName,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        let workspace = Self.makeWorkspaceModel(from: persisted, folderURL: folderURL)
        workspaces[id] = LocalWorkspace(
            workspace: workspace,
            folderName: folderName,
            folderURL: folderURL,
            sessionsDirectoryURL: sessionsDir
        )
        workspaceOrder.append(id)
        do {
            try persistWorkspaces()
        } catch {
            workspaces.removeValue(forKey: id)
            workspaceOrder.removeAll { $0 == id }
            return .error(500, message: error.localizedDescription)
        }
        broadcastAppEvent(.object([
            "type": .string("workspaces_changed"),
            "emittedAt": .number(Double(Date.nowMs())),
        ]))
        return .json(201, value: Response(workspace: workspace))
    }

    private func handleUpdateWorkspace(workspaceId: String, body: Data?) async -> DeviceHostHTTPResponse {
        struct Response: Encodable { let workspace: Workspace }

        guard let existing = workspaces[workspaceId] else {
            return .error(404, message: "Workspace not found")
        }
        guard let body,
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: body),
              let object = decoded.objectValue else {
            return .error(400, message: "Invalid workspace update body")
        }
        // Settings this device cannot honor are refused rather than dropped with a success.
        let unsupported = ["hostMount", "gitStatusEnabled", "tools", "sandboxConfig", "defaultModel", "runtime"]
        if let field = unsupported.first(where: { object[$0] != nil }) {
            return .error(400, message: "\(field) is not available for workspaces on this device")
        }

        var updated = existing
        if let rawName = object["name"] {
            guard let name = rawName.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                return .error(400, message: "Workspace name cannot be empty")
            }
            updated.workspace.name = name
        }
        if let rawDescription = object["description"] {
            switch rawDescription {
            case .null:
                updated.workspace.description = nil
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.workspace.description = trimmed.isEmpty ? nil : trimmed
            default:
                return .error(400, message: "Invalid workspace description")
            }
        }
        if let rawIcon = object["icon"] {
            switch rawIcon {
            case .null:
                updated.workspace.icon = .symbol("folder")
            default:
                // `IconChoice` decodes anything that is not an icon as the default icon.
                guard rawIcon.objectValue != nil,
                      let iconData = try? JSONEncoder().encode(rawIcon),
                      let icon = try? JSONDecoder().decode(IconChoice.self, from: iconData) else {
                    return .error(400, message: "Invalid workspace icon")
                }
                updated.workspace.icon = icon
            }
        }
        if let rawMode = object["systemPromptMode"], rawMode.stringValue != WorkspaceSystemPromptMode.append.rawValue {
            return .error(400, message: "systemPromptMode must be append")
        }
        if let rawPrompt = object["systemPrompt"] {
            switch rawPrompt {
            case .null:
                updated.workspace.systemPrompt = nil
            case .string(let text):
                updated.workspace.systemPrompt = text.isEmpty ? nil : text
            default:
                return .error(400, message: "Invalid workspace systemPrompt")
            }
        }
        updated.workspace.updatedAt = Date()

        workspaces[workspaceId] = updated
        do {
            try persistWorkspaces()
        } catch {
            workspaces[workspaceId] = existing
            return .error(500, message: error.localizedDescription)
        }
        if updated.workspace.systemPrompt != existing.workspace.systemPrompt {
            await runtime.setWorkspaceSystemPrompt(
                workspaceId: workspaceId,
                systemPrompt: updated.workspace.systemPrompt
            )
        }
        broadcastAppEvent(.object([
            "type": .string("workspaces_changed"),
            "emittedAt": .number(Double(Date.nowMs())),
        ]))
        return .json(200, value: Response(workspace: updated.workspace))
    }

    private func handleDeleteWorkspace(workspaceId: String) async -> DeviceHostHTTPResponse {
        guard let existing = workspaces[workspaceId],
              let orderIndex = workspaceOrder.firstIndex(of: workspaceId) else {
            return .error(404, message: "Workspace not found")
        }

        // Unlist it before the first await so a request that interleaves cannot add a session
        // whose store this delete would then remove.
        workspaces.removeValue(forKey: workspaceId)
        workspaceOrder.remove(at: orderIndex)
        func restore() {
            workspaces[workspaceId] = existing
            workspaceOrder.insert(workspaceId, at: min(orderIndex, workspaceOrder.count))
        }

        // Delete every session in this workspace first so runtimes/stores/sockets clean up cleanly.
        let sessions = (try? await runtime.listSessions(workspaceId: workspaceId)) ?? []
        for summary in sessions {
            do {
                _ = try await runtime.deleteSession(id: summary.id)
            } catch {
                restore()
                return .error(500, message: error.localizedDescription)
            }
            forgetSession(summary.id)
            broadcastAppEvent(.object([
                "type": .string("session_deleted"),
                "sessionId": .string(summary.id),
                "workspaceId": .string(workspaceId),
                "emittedAt": .number(Double(Date.nowMs())),
            ]))
        }

        // Close it in the runtime before removing its store directory, so a turn still settling
        // cannot write `sessions.json` back. Leave the user's Documents/<folder> intact so
        // Files.app data is never destroyed.
        await runtime.closeWorkspace(workspaceId: workspaceId)
        do {
            if FileManager.default.fileExists(atPath: existing.sessionsDirectoryURL.path) {
                try FileManager.default.removeItem(at: existing.sessionsDirectoryURL)
            }
            try persistWorkspaces()
        } catch {
            // Reopen it so a retry finds the workspace as it was.
            try? await runtime.openWorkspace(DeviceRuntimeWorkspaceConfig(
                workspaceId: workspaceId,
                workspaceURL: existing.folderURL,
                sessionsDirectoryURL: existing.sessionsDirectoryURL,
                systemPrompt: existing.workspace.systemPrompt
            ))
            restore()
            return .error(500, message: error.localizedDescription)
        }
        broadcastAppEvent(.object([
            "type": .string("workspaces_changed"),
            "emittedAt": .number(Double(Date.nowMs())),
        ]))
        return .json(200, value: ["ok": true])
    }

    private func handleSetDefaultModel(body: Data?) async -> DeviceHostHTTPResponse {
        struct Body: Decodable { let model: String }

        guard let body, let decoded = try? JSONDecoder().decode(Body.self, from: body) else {
            return .error(400, message: "Request body must be { model: string }")
        }
        switch await saveDefaultModel(decoded.model) {
        case .success(let model): return .json(200, value: ["model": model])
        case .failure(let refusal): return .error(refusal.status, message: refusal.message)
        }
    }

    /// Makes `requested` the default model once the device's catalog has it: `default-model.json`
    /// and the catalog's default. The one check behind the default-model route and the Models
    /// page's Default Model job; answers the model's full id, or why not.
    private func saveDefaultModel(_ requested: String) async -> Result<String, DeviceModelJobsHandler.Refusal> {
        let requested = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else {
            return .failure(.init(status: 400, message: "Model is required"))
        }

        let catalogModels: [ModelInfo]
        do {
            catalogModels = try await modelCatalog.listModelsResponse().models
        } catch {
            return .failure(.init(status: 500, message: error.localizedDescription))
        }
        guard let candidate = catalogModels.first(where: { $0.id == requested }) else {
            return .failure(.init(status: 400, message: "Model is not available in this device's catalog"))
        }
        let prefix = "\(candidate.provider)/"
        let shortModelId = candidate.id.hasPrefix(prefix)
            ? String(candidate.id.dropFirst(prefix.count))
            : candidate.id
        let persisted = PersistedDefaultModel(provider: candidate.provider, modelId: shortModelId)
        do {
            try Self.persistDefaultModel(persisted, to: storage.defaultModelURL)
        } catch {
            return .failure(.init(status: 500, message: error.localizedDescription))
        }
        defaultModelBox.set(DeviceDefaultModelRef(provider: candidate.provider, modelId: shortModelId))
        return .success("\(candidate.provider)/\(shortModelId)")
    }

    /// The Models page of this device, over the same default-model store and check.
    private var modelJobsHandler: DeviceModelJobsHandler {
        let catalog = modelCatalog
        let box = defaultModelBox
        let endpoints = endpointStore
        let backend = localAssist.backend
        let deviceName = displayName.prefix(1).lowercased() + displayName.dropFirst()
        return DeviceModelJobsHandler(
            localDestination: String(localized: "On \(deviceName)"),
            models: { try await catalog.listModelsResponse().models },
            savedDefaultModel: {
                box.current.map { ref in
                    ref.modelId.hasPrefix("\(ref.provider)/") ? ref.modelId : "\(ref.provider)/\(ref.modelId)"
                }
            },
            saveDefaultModel: { [self] model in await saveDefaultModel(model) },
            providerNames: {
                Dictionary(endpoints.list().map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            },
            onDeviceModel: { backend.availability }
        )
    }

    private func handleListRecentSessions() async -> DeviceHostHTTPResponse {
        struct Response: Encodable { let sessions: [SessionSummary] }
        let records = (try? await runtime.listSessions(workspaceId: nil)) ?? []
        let summaries = records.map { record in
            record.makeSummary(workspaceName: workspaceName(for: record.workspaceId))
        }
        return .json(200, value: Response(sessions: summaries))
    }

    private func handleGetSessionRecord(sessionId: String) async -> DeviceHostHTTPResponse {
        struct Response: Encodable { let session: Session }
        guard let record = try? await runtime.sessionSummary(id: sessionId) else {
            return .error(404, message: "Session not found")
        }
        return .json(200, value: Response(session: record.makeSession(workspaceName: workspaceName(for: record.workspaceId))))
    }

    private func handleGetSessionDialogs(sessionId: String) async -> DeviceHostHTTPResponse {
        guard (try? await runtime.sessionSummary(id: sessionId)) != nil else {
            return .error(404, message: "Session not found")
        }
        let body: [String: JSONValue] = [
            "dialogs": .array([]),
            "serverNow": .number(Double(Date.nowMs())),
        ]
        return .json(200, value: JSONValue.object(body))
    }

    private func handleWorkspaceAttention(workspaceId: String) -> DeviceHostHTTPResponse {
        guard workspaces[workspaceId] != nil else {
            return .error(404, message: "Workspace not found")
        }
        let body: [String: JSONValue] = [
            "workspaceId": .string(workspaceId),
            "serverNow": .number(Double(Date.nowMs())),
            "attention": .object(["asks": .array([])]),
        ]
        return .json(200, value: JSONValue.object(body))
    }

    private func handleWorkspaceSessionBuckets(workspaceId: String, beforeMs: String?) -> DeviceHostHTTPResponse {
        guard workspaces[workspaceId] != nil else {
            return .error(404, message: "Workspace not found")
        }
        let now = Date.nowMs()
        let body: [String: JSONValue] = [
            "workspaceId": .string(workspaceId),
            "status": .string("stopped"),
            "beforeMs": .number(Double(beforeMs.flatMap(Int64.init) ?? now)),
            "serverNow": .number(Double(now)),
            "buckets": .array([]),
        ]
        return .json(200, value: JSONValue.object(body))
    }

    private func handleListWorkspaceSessions(
        workspaceId: String,
        sinceMs: Int64?,
        untilMs: Int64?
    ) async -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId] else {
            return .error(404, message: "Workspace not found")
        }
        let records = (try? await runtime.listSessions(workspaceId: workspaceId)) ?? []
        let filtered = records.filter { record in
            let activityMs = Int64((record.lastActivity.timeIntervalSince1970 * 1000).rounded())
            if let sinceMs, activityMs < sinceMs { return false }
            if let untilMs, activityMs > untilMs { return false }
            return true
        }
        let summaries = filtered.map { $0.makeSummary(workspaceName: local.workspace.name) }
        let active = summaries.filter { $0.status != .stopped }
        let stopped = summaries.filter { $0.status == .stopped }

        struct Response: Encodable {
            let workspaceId: String
            let sinceMs: Int64?
            let untilMs: Int64?
            let serverNow: Int64
            let active: [SessionSummary]
            let stopped: [SessionSummary]
        }
        return .json(200, value: Response(
            workspaceId: workspaceId,
            sinceMs: sinceMs,
            untilMs: untilMs,
            serverNow: Date.nowMs(),
            active: active,
            stopped: stopped
        ))
    }

    private func handleCreateSession(workspaceId: String, body: Data?) async -> DeviceHostHTTPResponse {
        struct Body: Decodable {
            let name: String?
            let model: String?
            let prompt: String?
            let engine: SessionEngine?
        }
        struct Response: Encodable {
            let session: Session
            let prompted: Bool?
        }

        guard let local = workspaces[workspaceId] else {
            return .error(404, message: "Workspace not found")
        }
        let decoded = body.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
        if decoded?.engine == .classic {
            return .error(409, message: "Classic sessions are not available on this device")
        }

        do {
            var effectiveModel = decoded?.model ?? defaultModelBox.current.map { "\($0.provider)/\($0.modelId)" }
            if effectiveModel == nil {
                effectiveModel = try? await modelCatalog.defaultModelIdForNewSession()
            }
            var summary = try await runtime.createSession(
                workspaceId: workspaceId,
                name: decoded?.name,
                model: effectiveModel
            )
            var prompted: Bool?
            if let prompt = decoded?.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                try await submitPrompt(sessionId: summary.id, text: prompt, requestId: "create-\(UUID().uuidString)")
                if let refreshed = try? await runtime.sessionSummary(id: summary.id) {
                    summary = refreshed
                }
                prompted = true
            }

            let session = summary.makeSession(workspaceName: local.workspace.name)
            broadcastAppEvent(Self.appSessionSummaryFrame(
                type: "session_created",
                session: session,
                emittedAt: Date.nowMs()
            ))
            return .json(201, value: Response(session: session, prompted: prompted))
        } catch {
            return .error(500, message: error.localizedDescription)
        }
    }

    private func handleGetWorkspaceSession(workspaceId: String, sessionId: String) async -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId],
              let transcript = try? await runtime.sessionTranscript(id: sessionId),
              transcript.summary.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        let session = transcript.summary.makeSession(workspaceName: local.workspace.name)
        let trace = ConversationTraceProjector.traceEvents(from: transcript.entries)
        struct Response: Encodable {
            let session: Session
            let trace: [TraceEvent]
        }
        return .json(200, value: Response(session: session, trace: trace))
    }

    private func handleGetTracePage(workspaceId: String, sessionId: String) async -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId],
              let transcript = try? await runtime.sessionTranscript(id: sessionId),
              transcript.summary.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        let session = transcript.summary.makeSession(workspaceName: local.workspace.name)
        let trace = ConversationTraceProjector.traceEvents(from: transcript.entries)
        let body: [String: JSONValue] = [
            "session": Self.jsonValue(session) ?? .object([:]),
            "trace": Self.jsonValue(trace) ?? .array([]),
            "page": .object([
                "hasOlder": .bool(false),
                "traceVersion": .string("device-host-v1"),
                "previewBytes": .number(0),
                "staleCursor": .bool(false),
            ]),
            "metrics": .object([
                "rawEntryCount": .number(Double(transcript.entries.count)),
                "traceEventCount": .number(Double(trace.count)),
                "selectedRawEntryCount": .number(Double(transcript.entries.count)),
                "jsonlBytes": .number(0),
                "scannedBytes": .number(0),
                "readMs": .number(0),
                "parseMs": .number(0),
                "selectMs": .number(0),
                "formatMs": .number(0),
                "previewMs": .number(0),
            ]),
        ]
        return .json(200, value: JSONValue.object(body))
    }

    private func handleGetSessionEvents(workspaceId: String, sessionId: String) async -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId],
              let record = try? await runtime.sessionSummary(id: sessionId),
              record.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        let session = record.makeSession(workspaceName: local.workspace.name)
        let body: [String: JSONValue] = [
            "events": .array([]),
            "currentSeq": .number(0),
            "runtimeEpoch": .string(runtimeEpoch),
            "catchUpComplete": .bool(true),
            "live": .bool(true),
            "session": Self.jsonValue(session) ?? .object([:]),
        ]
        return .json(200, value: JSONValue.object(body))
    }

    /// On-device durable sessions stay ready after aborting an active turn (unlike classic server
    /// sessions that terminate an external child process).
    private func handleStopSession(workspaceId: String, sessionId: String) async -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId],
              let existing = try? await runtime.sessionSummary(id: sessionId),
              existing.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        try? await runtime.abort(sessionId: sessionId)
        let updated = (try? await runtime.sessionSummary(id: sessionId)) ?? existing
        struct Response: Encodable { let session: Session }
        return .json(200, value: Response(session: updated.makeSession(workspaceName: local.workspace.name)))
    }

    private func handleDeleteSession(workspaceId: String, sessionId: String) async -> DeviceHostHTTPResponse {
        guard workspaces[workspaceId] != nil,
              let existing = try? await runtime.sessionSummary(id: sessionId),
              existing.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        do {
            let deleted = try await runtime.deleteSession(id: sessionId)
            guard deleted else {
                return .error(404, message: "Session not found")
            }
        } catch {
            return .error(500, message: error.localizedDescription)
        }
        forgetSession(sessionId)
        broadcastAppEvent(.object([
            "type": .string("session_deleted"),
            "sessionId": .string(sessionId),
            "workspaceId": .string(workspaceId),
            "emittedAt": .number(Double(Date.nowMs())),
        ]))
        return .json(200, value: ["ok": true])
    }

    private func handleHTTPCommand(workspaceId: String, sessionId: String, body: Data?) async -> DeviceHostHTTPResponse {
        guard workspaces[workspaceId] != nil,
              let record = try? await runtime.sessionSummary(id: sessionId),
              record.workspaceId == workspaceId else {
            return .error(404, message: "Session not found")
        }
        guard let body, let text = String(data: body, encoding: .utf8) else {
            return .error(400, message: "Invalid command body")
        }
        let responses = await processSessionCommand(
            text: text,
            workspaceId: workspaceId,
            sessionId: sessionId,
            socketId: nil
        )
        return .json(200, value: JSONValue.object([
            "messages": .array(responses.map { addingSessionId($0, sessionId: sessionId) }),
        ]))
    }

    // MARK: - File Routes (Strictly Confined to Workspace Folder)

    private func handleListDirectory(
        workspaceId: String,
        relativePath: String,
        after: String?
    ) -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId] else {
            return .error(404, message: "Workspace not found")
        }
        do {
            let listing = try DeviceHostStorage.listDirectory(
                relativePath: relativePath,
                within: local.folderURL,
                after: after
            )
            return .json(200, value: listing)
        } catch let error as DeviceHostStorage.PathError {
            return mapPathError(error)
        } catch {
            return .error(500, message: error.localizedDescription)
        }
    }

    private func handleFileIndex(workspaceId: String, ifNoneMatch: String?) -> DeviceHostHTTPResponse {
        guard let local = workspaces[workspaceId] else {
            return .error(404, message: "Workspace not found")
        }
        do {
            let index = try DeviceHostStorage.buildFileIndex(within: local.folderURL)
            struct Body: Encodable {
                let paths: [String]
                let truncated: Bool
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(Body(paths: index.paths, truncated: index.truncated))
            let etag = DeviceHostStorage.sha256ETag(for: data)
            if let ifNoneMatch, ifNoneMatch == etag {
                return DeviceHostHTTPResponse(statusCode: 304, headers: ["ETag": etag], body: Data())
            }
            return .json(200, data: data, extraHeaders: ["ETag": etag])
        } catch {
            return .error(500, message: error.localizedDescription)
        }
    }

    private func handleCurrentFile(
        headOnly: Bool,
        origin: String?,
        workspaceId: String?,
        sessionId: String?,
        path: String?,
        ifNoneMatch: String?
    ) async -> DeviceHostHTTPResponse {
        guard let origin, let path else {
            return .error(400, message: "Missing origin or path")
        }

        let targetWorkspaceId: String
        switch origin {
        case "workspace":
            guard let workspaceId else { return .error(400, message: "Missing workspaceId") }
            targetWorkspaceId = workspaceId
        case "session":
            guard let sessionId, let record = try? await runtime.sessionSummary(id: sessionId) else {
                return .error(404, message: "Session not found")
            }
            targetWorkspaceId = record.workspaceId
        default:
            // Host, skill, pi, and oppi file origins do not exist on device.
            return .error(404, message: "File origin not supported on this device")
        }

        guard let local = workspaces[targetWorkspaceId] else {
            return .error(404, message: "Workspace not found")
        }

        do {
            let file = try DeviceHostStorage.readFile(relativePath: path, within: local.folderURL)
            if let ifNoneMatch, ifNoneMatch == file.etag {
                return DeviceHostHTTPResponse(statusCode: 304, headers: ["ETag": file.etag], body: Data())
            }
            let headers: [String: String] = [
                "Content-Type": file.mimeType,
                "Content-Length": String(file.data.count),
                "ETag": file.etag,
            ]
            return DeviceHostHTTPResponse(
                statusCode: 200,
                headers: headers,
                body: headOnly ? Data() : file.data
            )
        } catch let error as DeviceHostStorage.PathError {
            return mapPathError(error)
        } catch {
            return .error(500, message: error.localizedDescription)
        }
    }

    private func mapPathError(_ error: DeviceHostStorage.PathError) -> DeviceHostHTTPResponse {
        switch error {
        case .outsideWorkspace: .error(403, message: error.localizedDescription)
        case .notFound: .error(404, message: error.localizedDescription)
        case .invalidPath, .isDirectory: .error(400, message: error.localizedDescription)
        case .fileTooLarge: .error(413, message: error.localizedDescription)
        }
    }

    func workspaceName(for workspaceId: String) -> String {
        workspaces[workspaceId]?.workspace.name ?? DeviceHostIdentity.defaultWorkspaceName
    }

    private func persistWorkspaces() throws {
        let items: [PersistedWorkspace] = workspaceOrder.compactMap { id in
            guard let local = workspaces[id] else { return nil }
            return PersistedWorkspace(
                id: local.workspace.id,
                name: local.workspace.name,
                description: local.workspace.description,
                icon: local.workspace.icon,
                systemPrompt: local.workspace.systemPrompt,
                folderName: local.folderName,
                createdAt: local.workspace.createdAt.timeIntervalSince1970,
                updatedAt: local.workspace.updatedAt.timeIntervalSince1970
            )
        }
        let file = WorkspacesRegistryFile(workspaces: items)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try FileManager.default.createDirectory(
            at: storage.workspacesRegistryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: storage.workspacesRegistryURL, options: .atomic)
    }

    private static func loadPersistedWorkspaces(from url: URL) throws -> WorkspacesRegistryFile {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return WorkspacesRegistryFile()
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(WorkspacesRegistryFile.self, from: data)
    }

    private static func loadPersistedDefaultModel(from url: URL) -> DeviceDefaultModelRef? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedDefaultModel.self, from: data),
              !decoded.provider.isEmpty,
              !decoded.modelId.isEmpty else {
            return nil
        }
        return DeviceDefaultModelRef(provider: decoded.provider, modelId: decoded.modelId)
    }

    private static func persistDefaultModel(_ model: PersistedDefaultModel, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(model)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private static func makeWorkspaceModel(from persisted: PersistedWorkspace, folderURL: URL) -> Workspace {
        Workspace(
            id: persisted.id,
            name: persisted.name,
            description: persisted.description,
            icon: persisted.icon ?? .symbol("folder"),
            systemPrompt: persisted.systemPrompt,
            systemPromptMode: .append,
            hostMount: folderURL.path,
            tools: ["read", "write", "edit", "ls", "find", "grep"],
            gitStatusEnabled: false,
            runtime: .host,
            sandboxConfig: nil,
            createdAt: Date(timeIntervalSince1970: persisted.createdAt),
            updatedAt: Date(timeIntervalSince1970: persisted.updatedAt)
        )
    }
}

/// Model catalog source backed by the pinned `@earendil-works/pi-ai` built-in provider catalogs
/// bundled inside `PiDeviceKit` (`anthropic-models.json`, `openai-models.json`, `openrouter-models.json`) plus
/// user-configured custom model endpoints from `DeviceModelEndpointStoring`.
struct PiDeviceCatalogModelSource: DeviceModelCatalogSource {
    private static let builtInProviders: [DeviceProviderDescriptor] = [
        .anthropicDefault,
        .openAIDefault,
        .openRouterDefault,
    ]

    private let endpointStore: (any DeviceModelEndpointStoring)?

    init(endpointStore: (any DeviceModelEndpointStoring)? = nil) {
        self.endpointStore = endpointStore
    }

    func supportedProviders() async throws -> [DeviceProviderDescriptor] {
        var providers = Self.builtInProviders
        if let endpointStore {
            for endpoint in endpointStore.list() {
                providers.append(DeviceProviderDescriptor(
                    id: endpoint.id,
                    destination: endpoint.destination,
                    defaultModelId: endpoint.models.first?.id,
                    requiresCredential: false
                ))
            }
        }
        return providers
    }

    func catalogModels() async throws -> [ModelInfo] {
        let destinationsByProvider = Dictionary(
            Self.builtInProviders.compactMap { descriptor in
                descriptor.destination.map { (descriptor.id, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let bundled = try PiDeviceCatalog.allModels(forProviders: Self.builtInProviders.map(\.id))
        var models: [ModelInfo] = bundled.map { model in
            let levels = model.thinkingLevels?.compactMap(ThinkingLevel.init(rawValue:))
            return ModelInfo(
                id: model.id,
                name: model.name,
                provider: model.provider,
                contextWindow: model.contextWindow,
                thinkingLevels: (levels?.isEmpty == false) ? levels : nil,
                isDefault: Self.builtInProviders.contains { $0.id == model.provider && $0.defaultModelId == model.id },
                destination: destinationsByProvider[model.provider]
            )
        }
        if let endpointStore {
            for endpoint in endpointStore.list() {
                let destination = endpoint.destination
                for entry in endpoint.models {
                    let levels: [ThinkingLevel]? = endpoint.supportsReasoning(for: entry)
                        ? [.off, .minimal, .low, .medium, .high]
                        : nil
                    models.append(ModelInfo(
                        id: entry.id,
                        name: entry.name ?? entry.id,
                        provider: endpoint.id,
                        contextWindow: entry.contextWindow ?? 128_000,
                        thinkingLevels: levels,
                        isDefault: false,
                        destination: destination
                    ))
                }
            }
        }
        return models
    }
}
