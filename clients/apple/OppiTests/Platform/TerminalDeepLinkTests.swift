import Foundation
import Testing
@testable import Oppi

@Suite("Terminal deep link")
struct TerminalDeepLinkTests {
    private static let session = "session:01a18b8b-8553-7528-a80f-b22306f97869"
    private static let block = "block:01a1987c-6abd-76c6-9f91-ab50f8808d8c"

    private func link(_ string: String) -> Result<TerminalDeepLink, TerminalDeepLinkError>? {
        TerminalOpen(url: testUnwrap(URL(string: string)))?.link
    }

    @Test func parsesRexIdsWithColonsEncodedOrNot() {
        let expected = TerminalDeepLink(sessionID: Self.session, blockID: Self.block)
        let encoded = "oppi://terminal/rex?session=session%3A01a18b8b-8553-7528-a80f-b22306f97869&block=block%3A01a1987c-6abd-76c6-9f91-ab50f8808d8c"
        let plain = "oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)"
        #expect(link(encoded) == .success(expected))
        #expect(link(plain) == .success(expected))
        #expect(link("oppi:///terminal/rex?session=\(Self.session)&block=\(Self.block)") == .success(expected))
    }

    @Test func parsesOptionalServerParameter() {
        let withServer = TerminalDeepLink(sessionID: Self.session, blockID: Self.block, serverID: "sha256:studio")
        #expect(link("oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)&server=sha256:studio") == .success(withServer))
        #expect(link("oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)&server=sha256%3Astudio") == .success(withServer))
        #expect(link("oppi:///terminal/rex?session=\(Self.session)&block=\(Self.block)&SERVER=%20sha256:studio%20") == .success(withServer))

        // Blank server= behaves like omitting it (matching oppi://session/<id>?server=).
        let withoutServer = TerminalDeepLink(sessionID: Self.session, blockID: Self.block, serverID: nil)
        #expect(link("oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)&server=") == .success(withoutServer))
        #expect(link("oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)&server=%20") == .success(withoutServer))
    }

    @Test func requestsFromAppOpenRequestKeepTheSourceServer() {
        let url = testUnwrap(URL(string: "oppi://terminal/rex?session=\(Self.session)&block=\(Self.block)"))
        guard case .terminal(let open) = AppOpenRequest(url: url, origin: .link, sourceServerID: "srv") else {
            Issue.record("not a terminal request")
            return
        }
        #expect(open.sourceServerID == "srv")
    }

    @Test func rejectsMissingParamsExtrasAndOtherMultiplexers() {
        #expect(link("oppi://terminal/rex?block=\(Self.block)") == .failure(.missing("session")))
        #expect(link("oppi://terminal/rex?session=\(Self.session)&block=") == .failure(.missing("block")))
        // Nothing beyond session, block, and server: a link can never carry a command.
        #expect(link("oppi://terminal/rex?session=a&block=b&cmd=rm") == .failure(.unknownParameter("cmd")))
        #expect(link("oppi://terminal/rex?session=a&block=b&server=s1&cmd=rm") == .failure(.unknownParameter("cmd")))
        #expect(link("oppi://terminal/herdr?session=a&block=b") == .failure(.unsupportedMultiplexer))
        #expect(link("oppi://terminal?session=a&block=b") == .failure(.unsupportedMultiplexer))
        #expect(link("oppi://workspace?path=/x") == nil)
        #expect(link("https://terminal/rex?session=a&block=b") == nil)
    }

    @Test func rejectsRepeatedParametersAndExtraUrlParts() {
        #expect(link("oppi://terminal/rex?session=a&session=b&block=c") == .failure(.duplicateParameter("session")))
        // Names compare without case, so a differently cased repeat is a repeat.
        #expect(link("oppi://terminal/rex?session=a&block=b&BLOCK=c") == .failure(.duplicateParameter("block")))
        #expect(link("oppi://terminal/rex?session=a&block=b&server=s1&server=s2") == .failure(.duplicateParameter("server")))
        #expect(link("oppi://terminal/rex?session=a&block=b&server=s1&SERVER=s2") == .failure(.duplicateParameter("server")))
        #expect(link("oppi://terminal/rex?session=a&block=b#frag") == .failure(.unexpectedComponent("fragment")))
        #expect(link("oppi://user@terminal/rex?session=a&block=b") == .failure(.unexpectedComponent("user")))
        #expect(link("oppi://terminal:80/rex?session=a&block=b") == .failure(.unexpectedComponent("port")))
    }

    // MARK: Routing

    private let good = Result<TerminalDeepLink, TerminalDeepLinkError>.success(
        TerminalDeepLink(sessionID: "session:1", blockID: "block:1")
    )

    private func profile(_ host: String, rex: Bool) -> SSHTerminalProfile {
        SSHTerminalProfile(host: host, username: "alex", opensRexSessions: rex)
    }

    private func decide(
        _ link: Result<TerminalDeepLink, TerminalDeepLinkError>? = nil,
        host: String? = "mac-studio.tail1234.ts.net",
        profiles: [SSHTerminalProfile],
        tailnetRex: [RexTailnetHost] = []
    ) -> TerminalLinkRoute {
        TerminalLinkRoute.decide(link: link ?? good, serverHost: host, profiles: profiles, tailnetRex: tailnetRex)
    }

    private func tailnetHost(_ address: String = "mac-studio.tail1234.ts.net") -> RexTailnetHost {
        testUnwrap(RexTailnetHost(address: address, name: "Mac Studio"))
    }

    private let pane = TerminalDeepLink(sessionID: "session:1", blockID: "block:1")

    @Test func opensOnTheSavedRexHostForTheServer() {
        let plain = profile("mac-studio", rex: false)
        let rex = profile("Mac-Studio.tail1234.ts.net", rex: true)
        #expect(decide(profiles: [plain, rex]) == .openPane(rex, pane))
    }

    /// A Rex over Tailscale needs no saved host and has no Multiplexer to set:
    /// the link takes the route the Rex screen lists it by.
    @Test func opensOnTheTailnetRexForTheServer() {
        let rex = tailnetHost()
        #expect(decide(profiles: [], tailnetRex: [rex]) == .openTailnetPane(rex, pane))
        // A short name matches the same machine's tailnet name, as a saved host does.
        #expect(decide(host: "mac-studio", profiles: [], tailnetRex: [tailnetHost()]) == .openTailnetPane(tailnetHost(), pane))
        // A Rex on another machine is no route to this server's panes.
        #expect(decide(profiles: [], tailnetRex: [tailnetHost("mac-mini.tail1234.ts.net")]) == .addHost(serverHost: "mac-studio.tail1234.ts.net"))
        // A saved Rex host for the same machine comes first.
        let savedRex = profile("mac-studio.tail1234.ts.net", rex: true)
        #expect(decide(profiles: [savedRex], tailnetRex: [tailnetHost()]) == .openPane(savedRex, pane))
    }

    /// A saved host with another Multiplexer still reaches its Rex: its own set of
    /// panes opens there, over Tailscale or the SSH bridge, as it does from the Rex screen.
    @Test func opensOnASavedHostWhoseMultiplexerIsNotRex() {
        let plain = profile("mac-studio", rex: false)
        #expect(decide(profiles: [plain]) == .openHostPane(plain, pane))
    }

    @Test func anUnknownHostOffersAddHostWithTheServersHost() {
        #expect(decide(profiles: [profile("mac-mini", rex: true)]) == .addHost(serverHost: "mac-studio.tail1234.ts.net"))
        #expect(decide(profiles: []) == .addHost(serverHost: "mac-studio.tail1234.ts.net"))
    }

    @Test func plainErrorsNeverGuessAHost() {
        let notRex = profile("mac-studio", rex: false)
        #expect(decide(host: nil, profiles: [notRex], tailnetRex: [tailnetHost()]) == .noServerHost)
        #expect(decide(.failure(.missing("block")), profiles: [notRex]) == .invalid(.missing("block")))
    }

    /// Only a route that shows one of the server's panes asks for the server's lock.
    @Test func onlyOpeningRoutesNeedTheServerUnlocked() {
        #expect(decide(profiles: [profile("mac-studio", rex: true)]).opensPane)
        #expect(decide(profiles: [profile("mac-studio", rex: false)]).opensPane)
        #expect(decide(profiles: [], tailnetRex: [tailnetHost()]).opensPane)
        #expect(!decide(profiles: [profile("mac-mini", rex: true)]).opensPane)
        #expect(!decide(host: nil, profiles: []).opensPane)
    }

    @Test func serverQueryParameterPrefersNamedServerHostAndKeepsBackwardCompatibility() throws {
        let servers = [
            (id: "sha256:studio", host: "mac-studio.tail1234.ts.net"),
            (id: "sha256:mini", host: "mac-mini.tail1234.ts.net"),
        ]
        let studioProfile = profile("mac-studio.tail1234.ts.net", rex: true)
        let miniProfile = profile("mac-mini.tail1234.ts.net", rex: true)

        // Explicit ?server= wins over both sourceServerID and activeServerID.
        let withServer = try #require(TerminalOpen(
            url: testUnwrap(URL(string: "oppi://terminal/rex?session=session:1&block=block:1&server=sha256:mini")),
            sourceServerID: "sha256:studio"
        ))
        let resolvedExplicit = TerminalLinkRoute.resolveServer(
            for: withServer, activeServerID: "sha256:studio", servers: servers
        )
        #expect(resolvedExplicit.serverID == "sha256:mini")
        #expect(resolvedExplicit.serverHost == "mac-mini.tail1234.ts.net")
        #expect(TerminalLinkRoute.decide(
            link: withServer.link, serverHost: resolvedExplicit.serverHost, profiles: [studioProfile, miniProfile]
        ) == .openPane(miniProfile, TerminalDeepLink(sessionID: "session:1", blockID: "block:1", serverID: "sha256:mini")))

        // Bare hash without sha256: prefix resolves to the canonical paired server id and host.
        let bareHash = try #require(TerminalOpen(
            url: testUnwrap(URL(string: "oppi://terminal/rex?session=session:1&block=block:1&server=mini"))
        ))
        let resolvedBare = TerminalLinkRoute.resolveServer(
            for: bareHash, activeServerID: "sha256:studio", servers: servers
        )
        #expect(resolvedBare.serverID == "sha256:mini")
        #expect(resolvedBare.serverHost == "mac-mini.tail1234.ts.net")

        // Unpaired ?server= never silently falls back to sourceServerID or activeServerID.
        let unpaired = try #require(TerminalOpen(
            url: testUnwrap(URL(string: "oppi://terminal/rex?session=session:1&block=block:1&server=sha256:unknown")),
            sourceServerID: "sha256:studio"
        ))
        let resolvedUnpaired = TerminalLinkRoute.resolveServer(
            for: unpaired, activeServerID: "sha256:studio", servers: servers
        )
        #expect(resolvedUnpaired.serverID == "sha256:unknown")
        #expect(resolvedUnpaired.serverHost == nil)
        #expect(TerminalLinkRoute.decide(
            link: unpaired.link, serverHost: resolvedUnpaired.serverHost, profiles: [studioProfile, miniProfile]
        ) == .noServerHost)

        // Omitting ?server= keeps existing precedence: sourceServerID, then activeServerID.
        let omittedFromChat = try #require(TerminalOpen(
            url: testUnwrap(URL(string: "oppi://terminal/rex?session=session:1&block=block:1")),
            sourceServerID: "sha256:mini"
        ))
        let resolvedFromChat = TerminalLinkRoute.resolveServer(
            for: omittedFromChat, activeServerID: "sha256:studio", servers: servers
        )
        #expect(resolvedFromChat.serverID == "sha256:mini")
        #expect(resolvedFromChat.serverHost == "mac-mini.tail1234.ts.net")

        let omittedExternal = try #require(TerminalOpen(
            url: testUnwrap(URL(string: "oppi://terminal/rex?session=session:1&block=block:1"))
        ))
        let resolvedExternal = TerminalLinkRoute.resolveServer(
            for: omittedExternal, activeServerID: "sha256:studio", servers: servers
        )
        #expect(resolvedExternal.serverID == "sha256:studio")
        #expect(resolvedExternal.serverHost == "mac-studio.tail1234.ts.net")
    }
}
