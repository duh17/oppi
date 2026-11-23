import Foundation
import Testing
@testable import Oppi

/// The server's feature switches (`features` in `/server/info`) as each surface that hides a
/// feature reads them. Plain Pi is every switch off.
@Suite("Server feature switches")
@MainActor
struct ServerFeatureTests {
    private static let plainPi = Dictionary(uniqueKeysWithValues: ServerFeature.allCases.map { ($0.rawValue, false) })

    private static func capabilities(features: [String: Bool]?) -> ServerInfo.Capabilities {
        var capabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1), dictationStream: nil, appEventStream: .init(version: 1), extensionNativeUI: nil
        )
        capabilities.features = features
        return capabilities
    }

    @Test("A server without switches offers everything")
    func serversWithoutSwitchesOfferEverything() {
        let older = Self.capabilities(features: nil)
        #expect(ServerFeature.allCases.allSatisfy(older.offers))
        // A switch this app does not know about changes nothing it reads.
        #expect(Self.capabilities(features: ["voice": false]).offers(.terminal))
    }

    @Test("Plain Pi turns every feature off, and one switch brings back exactly that feature")
    func plainPiAndOneBack() {
        let plain = Self.capabilities(features: Self.plainPi)
        #expect(!ServerFeature.allCases.contains(where: plain.offers))
        var mcp = Self.plainPi
        mcp[ServerFeature.mcp.rawValue] = true
        let one = Self.capabilities(features: mcp)
        #expect(ServerFeature.allCases.filter(one.offers) == [.mcp])
    }

    @Test("The sidebar lists All Sessions first, then the places the server offers and its plugin entries by order")
    func sidebarFollowsTheSwitches() {
        let plugins = [
            PluginScreenSidebarEntry(id: "acme.things", title: "Things", icon: "network", order: 50, scopes: ["server", "workspace"]),
            // An entry ordered before every built-in place still comes after All Sessions.
            PluginScreenSidebarEntry(id: "acme.early", title: "Early", icon: "network", order: -5, scopes: ["server"]),
            // A workspace-only entry opens from Workspace Settings, never the sidebar.
            PluginScreenSidebarEntry(id: "acme.local", title: "Local", icon: "network", order: 15, scopes: ["workspace"]),
        ]
        let all = WorkspaceSidebarPlaces.items(plugins: plugins, pinsAvailable: true, layout: .defaultValue) { _ in true }
        #expect(all.map(\.place) == [
            .allSessions, .utility(.pluginScreen("acme.early")), .utility(.pinned), .utility(.agents), .utility(.schedules),
            .utility(.extensions), .utility(.pluginScreen("acme.things")), .utility(.sshTerminal), .utility(.rex),
        ])
        #expect(all.first { $0.place == .utility(.pluginScreen("acme.things")) }?.title == "Things")
        // Every switch off leaves home; a server without pins has no Pinned.
        let plain = WorkspaceSidebarPlaces.items(plugins: [], pinsAvailable: false, layout: .defaultValue) { _ in false }
        #expect(plain.map(\.place) == [.allSessions])
        let terminalOnly = WorkspaceSidebarPlaces.items(plugins: [], pinsAvailable: false, layout: .defaultValue) { $0 == .terminal }
        #expect(terminalOnly.map(\.place) == [.allSessions, .utility(.sshTerminal)])
        // Rex stands alone: a server with Terminal off and Rex on lists Rex without Terminal.
        let rexServer = Self.capabilities(features: ["terminal": false])
        let rexOnly = WorkspaceSidebarPlaces.items(plugins: [], pinsAvailable: false, layout: .defaultValue, offers: rexServer.offers)
        #expect(rexOnly.map(\.place) == [.allSessions, .utility(.agents), .utility(.schedules), .utility(.extensions), .utility(.rex)])
    }

    @Test("A new pane offers Terminal, Rex, Web Page and Godot only where the server does")
    func paneLauncherFollowsTheSwitches() {
        typealias Choice = PaneLauncherViewController.Choice
        #expect(Choice.offered { _ in false } == [.sessions, .files])
        #expect(Choice.offered { $0 == .terminal } == [.sessions, .files, .terminal])
        #expect(Choice.offered { $0 == .browserPane } == [.sessions, .files, .web])
        #expect(Choice.offered { $0 == .rex } == [.sessions, .files, .rex])
    }

    @Test("Open Terminal Here on a Herdr host opens a plain shell in the folder while the server turns Herdr off")
    func folderTerminalFollowsTheServersHerdrSwitch() {
        let herdr = SSHTerminalProfile(host: "mac-studio.local", username: "alex", startupCommand: "herdr")
        let session = SSHTerminalConnectSession()
        let on = SSHTerminalFolderTarget(serverHost: "mac-studio.local", folder: "/Users/alex/app", label: "app")
        SSHTerminalFolderEntry.prepare(session: session, profile: herdr, target: on)
        #expect(session.multiplexerFolder == on)
        #expect(session.folder == nil)

        let off = SSHTerminalFolderTarget(
            serverHost: "mac-studio.local", folder: "/Users/alex/app", label: "app",
            serverOffers: SSHTerminalMultiplexerAccess(rex: true, herdr: false)
        )
        SSHTerminalFolderEntry.prepare(session: session, profile: herdr, target: off)
        #expect(session.multiplexerFolder == nil)
        #expect(session.folder == "/Users/alex/app")
    }

    @Test("Plain Pi saves every switch in one request, and each row settles to what the server stored")
    func plainPiIsOneSave() async throws {
        let allOn = Dictionary(uniqueKeysWithValues: ServerFeature.allCases.map { ($0.rawValue, JSONValue.bool(true)) })
        let transport = FakeSettingsTransport(fields: allOn, revision: nil)
        let store = SettingsStore(serverId: "server-1", server: ServerAdapter { _ in transport })
        let switches = ServerFeature.allCases.map(SettingsCatalog.feature)
        _ = await store.reload(SettingsCatalog.feature(.agents))

        await store.set(switches, to: false).value

        #expect(transport.saves.count == 1)
        #expect(transport.saves.first?.fields == allOn.mapValues { _ in .bool(false) })
        #expect(switches.allSatisfy { store.read($0).current == false })
    }

    @Test("The Features list has a Godot Pane switch, and its Experiment sentence, only in a build with the game engine")
    func featuresListFollowsTheGameEngine() throws {
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "features.test", port: 7749, token: "sk_test", name: "features",
                scheme: .https, serverFingerprint: "features-server"
            ),
            sortOrder: 0
        ))
        let transport = FakeSettingsTransport(fields: Self.plainPi.mapValues { JSONValue.bool($0) }, revision: nil)
        let store = SettingsStore(serverId: server.id, server: ServerAdapter { _ in transport })

        func page(godotPane: Bool) -> ServerFeaturesViewController {
            ServerFeaturesViewController(server: server, settings: store, godotPane: godotPane)
        }
        func rows(godotPane: Bool) -> [ServerFeaturesViewController.Item] {
            page(godotPane: godotPane).sections().flatMap(\.items)
        }
        func panesFooter(godotPane: Bool) -> String? {
            page(godotPane: godotPane).sections().first { $0.id == .panes }?.footer
        }

        // Every other switch, in the same order: only the Godot Pane row differs.
        #expect(rows(godotPane: true).contains(.feature(.godotPane)))
        #expect(rows(godotPane: true).filter { $0 != .feature(.godotPane) } == rows(godotPane: false))
        // Its footer points at Settings > Experiments, which such a build has not.
        #expect(panesFooter(godotPane: true)?.contains("Experiment") == true)
        #expect(panesFooter(godotPane: false)?.contains("Experiment") == false)
        #expect(panesFooter(godotPane: false)?.contains("With Web Pages in Panes off") == true)
        // The Godot Pane row is in the same group as Web Pages in Panes, which every build has.
        #expect(rows(godotPane: false).contains(.feature(.browserPane)))
    }

    @Test("The Features row's count covers only the switches the screen lists, so a build without the engine counts nine")
    func summaryFollowsTheEngine() async {
        let allOn = Dictionary(uniqueKeysWithValues: ServerFeature.allCases.map { ($0.rawValue, JSONValue.bool(true)) })
        var rexOff = allOn
        rexOff[ServerFeature.rex.rawValue] = .bool(false)
        func store(_ fields: [String: JSONValue]) async -> SettingsStore {
            let store = SettingsStore(serverId: "server-1", server: ServerAdapter { _ in FakeSettingsTransport(fields: fields, revision: nil) })
            _ = await store.reload(SettingsCatalog.feature(.agents))
            return store
        }

        // Every switch on reads the same either way.
        let everySwitchOn = await store(allOn)
        #expect(ServerFeaturesViewController.summary(everySwitchOn, godotPane: true) == "All On")
        #expect(ServerFeaturesViewController.summary(everySwitchOn, godotPane: false) == "All On")
        // One switch off: the numbers follow the nine rows a build without the engine lists,
        // and the switch it does not list never counts either way.
        let oneOff = await store(rexOff)
        #expect(ServerFeaturesViewController.summary(oneOff, godotPane: true) == "9 of 10 On")
        #expect(ServerFeaturesViewController.summary(oneOff, godotPane: false) == "8 of 9 On")
    }

    @Test("Herdr is part of Terminal and goes off with it; Rex stands alone")
    func herdrNeedsTerminalRexDoesNot() {
        let terminalOff = Self.capabilities(features: ["terminal": false])
        #expect(!terminalOff.offers(.herdr))
        #expect(terminalOff.offers(.rex))
        #expect(Self.capabilities(features: ["rex": false]).offers(.herdr))
    }

    @Test("With the server's Rex off, a Rex pane's reconnect, a Rex screen, and a Rex on the tailnet say so instead of dialing")
    func rexConnectWhileServerOffSaysSo() {
        let profile = SSHTerminalProfile(host: "mac-studio.local", username: "alex", rexTailnet: URL(string: "https://rex.tail.ts.net"))
        let pane = RexPaneTarget(sessionID: "session:1", blockID: "block:1", label: "shell")
        let off = SSHTerminalMultiplexerAccess(rex: false, herdr: true)
        for ask in ["pane", "list", "tailnet"] {
            let session = SSHTerminalConnectSession(registry: SSHTerminalRegistry(), access: { off })
            switch ask {
            case "pane": session.rexPane = pane
            case "list": session.listsRexSessions = true
            default: break
            }
            session.connect(profile: profile)
            #expect(session.failure == "Rex is off for this server in Server Settings › Features.", "\(ask)")
            #expect(!session.connecting, "\(ask) must not dial")
            #expect(session.channel == nil && session.rexSessions == nil, "\(ask)")
        }
    }

    @Test("A switch saved from this device applies to the connection's capabilities at once")
    func aSaveUpdatesTheConnection() {
        let connection = ServerConnection()
        // Before capabilities load everything reads on, so a restored pane waits for them.
        #expect(ServerFeature.allCases.allSatisfy(connection.offers))
        connection.setSplitStreamCapabilitiesForTesting()
        #expect(connection.offers(.agents))
        connection.noteFeature(.agents, on: false)
        #expect(!connection.offers(.agents))
        #expect(connection.offers(.schedules))
    }
}
