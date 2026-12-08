import Foundation
import Testing
@testable import Oppi

/// What the app offers from what a server says it has: whether its host can boot a sandbox VM
/// and has a shell a folder terminal can reach (`capabilities.host`), and its Provider Sign-In
/// switch. The sidebar's Terminal and Rex connect from this device to its own saved hosts, so
/// nothing about the server hides them; the folder terminals are gated separately.
@Suite("Server capability gates")
@MainActor
struct ServerCapabilityGateTests {
    private static func info(host: String?) throws -> ServerInfo {
        let hostField = host.map { #","host":\#($0)"# } ?? ""
        let json = #"{"name":"Test","version":"1","uptime":1,"os":"linux","arch":"x64","hostname":"test","nodeVersion":"22","piVersion":"1","configVersion":1,"capabilities":{"sessionStream":{"version":1}\#(hostField)},"stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}"#
        return try JSONDecoder().decode(ServerInfo.self, from: Data(json.utf8))
    }

    @Test("A server says whether its host can boot a sandbox VM; one that does not say can")
    func sandboxFromServerInfo() throws {
        let hosted = try #require(Self.info(host: #"{"version":1,"sandbox":false}"#).appCapabilities)
        #expect(!hosted.offersSandbox)
        let mac = try #require(Self.info(host: #"{"version":1,"sandbox":true}"#).appCapabilities)
        #expect(mac.offersSandbox)
        let older = try #require(Self.info(host: nil).appCapabilities)
        #expect(older.offersSandbox)
        // Before capabilities load, a connection offers it, as it does every feature.
        #expect(ServerConnection().sandboxAvailable)
    }

    @Test("A server says whether its host has a shell a device can reach; one that does not say has")
    func hostShellFromServerInfo() throws {
        let hosted = try #require(
            Self.info(host: #"{"version":1,"sandbox":true,"shell":false}"#).appCapabilities
        )
        #expect(!hosted.offersHostShell)
        let mac = try #require(
            Self.info(host: #"{"version":1,"sandbox":true,"shell":true}"#).appCapabilities
        )
        #expect(mac.offersHostShell)
        // A host from before the field, and no host at all, offer it as before.
        let older = try #require(Self.info(host: #"{"version":1,"sandbox":true}"#).appCapabilities)
        #expect(older.offersHostShell)
        #expect(try #require(Self.info(host: nil).appCapabilities).offersHostShell)
        #expect(ServerConnection().hostShellAvailable)
    }

    @Test("Terminal and Rex stay in the sidebar on a server whose host has no sandbox VMs")
    func terminalAndRexStayOnAHostedServer() throws {
        let hosted = try #require(Self.info(host: #"{"version":1,"sandbox":false}"#).appCapabilities)
        let places = WorkspaceSidebarPlaces.items(plugins: [], places: [], layout: .defaultValue, offers: hosted.offers)
        #expect(places.map(\.place).contains(.utility(.sshTerminal)))
        #expect(places.map(\.place).contains(.utility(.rex)))
    }

    @Test("With Provider Sign-In off, Model Providers lists the connected providers and says why there is no Connect")
    func providerGroupsWithSignInOff() {
        typealias Page = ModelProvidersViewController
        let off = Page.providerGroups(connected: ["anthropic"], available: ["openai"], signInOn: false)
        #expect(off.map { $0.section } == [.connected, .signInOff])
        #expect(off.map { $0.items } == [[.provider("anthropic")], [.signInOff]])

        let nothingConnected = Page.providerGroups(connected: [], available: ["openai"], signInOn: false)
        #expect(nothingConnected.map { $0.section } == [.signInOff])

        let on = Page.providerGroups(connected: [], available: ["openai"], signInOn: true)
        #expect(on.map { $0.section } == [.connected, .available])
        #expect(on.map { $0.items } == [[.onboarding], [.provider("openai")]])
    }

    @Test("The Provider Sign-In switch reads on from a server that does not list it")
    func providerSignInDefaultsOn() throws {
        let older = try #require(Self.info(host: nil).appCapabilities)
        #expect(older.offers(.providerAuth))
        var off = older
        off.features = [ServerFeature.providerAuth.rawValue: false]
        #expect(!off.offers(.providerAuth))
    }
}
