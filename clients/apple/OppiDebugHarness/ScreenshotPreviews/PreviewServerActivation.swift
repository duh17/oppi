#if DEBUG
import Foundation

extension ConnectionCoordinator {
    /// Make `server` the active server of a screenshot preview the way a cold
    /// launch does: its shell (stores, active selection) now, then its transport
    /// through `ensureConnectionReady`, with `/server/info` answered in process
    /// and no wait for Bonjour. `apiClient` becomes the connection's client and
    /// answers its requests; without one the connection gets a real client for
    /// `server.host`. Give preview servers a reserved `.invalid` host (RFC 6761):
    /// it never resolves, so those requests fail as unreachable instead of
    /// reaching a real machine, whose refusal would fail the route closed.
    /// `durableSessions` advertises Durable sessions in that `/server/info`, and `serverMenu` the
    /// views it lists in its server menu (nil: a server from before placements).
    @discardableResult
    func activatePreviewServer(
        _ server: PairedServer,
        apiClient: APIClient? = nil,
        durableSessions: Bool = false,
        serverMenu: [PluginScreenSidebarEntry]? = nil,
        customEndpoints: Bool = false,
        credentialVault: Bool = false,
        modelJobs: Bool = false
    ) -> ServerConnection {
        let info = Self.previewServerInfo(
            durableSessions: durableSessions,
            serverMenu: serverMenu,
            customEndpoints: customEndpoints,
            credentialVault: credentialVault,
            modelJobs: modelJobs
        )
        _serverInfoBootstrapForTesting = { _, _ in info }
        _initialLANEndpointForTesting = { _ in nil }
        if let apiClient {
            _apiClientFactoryForTesting = { _, _ in apiClient }
        }
        let connection = activatePairedServerShell(server)
        if let apiClient {
            connection.setAPIClientForTesting(apiClient)
        }
        Task { await self.ensureConnectionReady(for: server) }
        return connection
    }

    /// `SCREENSHOT_HOST_OFF=sandbox`: a server whose host lacks those facilities
    /// (`capabilities.host`); unset, the server does not say, which offers all of them.
    static func previewHostCapability() -> ServerInfo.HostCapability? {
        guard let value = ProcessInfo.processInfo.environment["SCREENSHOT_HOST_OFF"] else { return nil }
        let off = Set(value.split(separator: ",").map(String.init))
        return .init(version: 1, sandbox: !off.contains("sandbox"))
    }

    private static func previewServerInfo(
        durableSessions: Bool,
        serverMenu: [PluginScreenSidebarEntry]?,
        customEndpoints: Bool,
        credentialVault: Bool,
        modelJobs: Bool
    ) -> ServerInfo {
        var capabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: nil,
            sessionEngines: durableSessions ? .durable : nil
        )
        if customEndpoints {
            capabilities.customEndpoints = .init(
                version: 1,
                apis: ["openai-completions", "anthropic-messages"]
            )
        }
        if credentialVault {
            capabilities.credentialVault = .init(version: 1)
        }
        if modelJobs {
            capabilities.modelJobs = .init(version: 1)
        }
        // The pane-restore server keeps pins (`ChatRoutesURLProtocol` answers `/pins`), and lists
        // a view as the screen of the Pinned place (`PaneRestorePinned`). A preview fixture that
        // pins one of its sessions (`SCREENSHOT_PIN_ORCH`) keeps pins too, without a places view.
        let environment = ProcessInfo.processInfo.environment
        let pinned = environment["PANE_RESTORE_PINS"] == "1"
        let keepsPins = pinned || environment["SCREENSHOT_PIN_ORCH"] == "1"
        if keepsPins {
            capabilities.pins = .init(version: 3)
        }
        // A server that lists server-menu or place views speaks this app's view vocabulary.
        if serverMenu != nil || pinned { capabilities.screens = .init(v: PluginScreens.version) }
        // `SCREENSHOT_FEATURES_OFF=schedules,mcp`: the server's feature switches turned off;
        // `SCREENSHOT_FEATURES_ON=liveStreams`: ones that are off by default, turned on.
        let off = environment["SCREENSHOT_FEATURES_OFF"]?.split(separator: ",") ?? []
        let on = environment["SCREENSHOT_FEATURES_ON"]?.split(separator: ",") ?? []
        capabilities.host = previewHostCapability()
        var info = ServerInfo(
            name: "Preview",
            version: ServerReleaseVersion.minimumSupported,
            uptime: 1,
            os: "darwin",
            arch: "arm64",
            hostname: "preview.invalid",
            nodeVersion: "22",
            piVersion: "1",
            configVersion: 1,
            identity: nil,
            uploadProtocol: .init(version: 1, maxFileBytes: nil, maxTurnBytes: nil),
            images: nil,
            capabilities: capabilities,
            stats: .init(
                workspaceCount: 0,
                activeSessionCount: 0,
                totalSessionCount: 0,
                skillCount: 0,
                modelCount: 0
            )
        )
        if !off.isEmpty || !on.isEmpty {
            info.features = Dictionary(
                off.map { (String($0), false) } + on.map { (String($0), true) },
                uniquingKeysWith: { _, last in last }
            )
        }
        info.serverMenu = serverMenu
        if pinned { info.places = [PaneRestorePinned.entry] }
        return info
    }
}
#endif
