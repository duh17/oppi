import Foundation

/// The static capability set `DeviceHostServer` reports from `/server/info`, and seeds on its
/// staged `ServerConnection` before the first round trip so capability gates never evaluate
/// default-true for the in-process host.
extension DeviceHostServer {
    /// The capabilities `/server/info` answers, by the runtime commands the host's runtime runs
    /// (`DeviceSessionRuntime.runtimeCommands`). One source for the response and for a staged
    /// connection's snapshot before `/server/info` loads.
    static func makeCapabilities(runtimeCommands: Set<String>) -> ServerInfo.Capabilities {
        ServerInfo.Capabilities(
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
                sessionSearch: false,
                pluginScreens: false,
                serverPageFolders: false
            ),
            customEndpoints: .init(
                version: 1,
                apis: CustomEndpointApi.allCases.map(\.rawValue)
            ),
            modelJobs: .init(version: 1),
            sessionCommands: .init(
                version: 1,
                commands: Self.hostSessionCommands.union(runtimeCommands).sorted()
            )
        )
    }
}
