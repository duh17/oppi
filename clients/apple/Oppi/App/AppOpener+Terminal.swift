import UIKit

/// `oppi://terminal/rex?session=&block=`: opens the SSH terminal on one Rex pane.
///
/// Open-only: the link never types or runs anything. The saved SSH host comes
/// from the server the link belongs to (the chat it was tapped in, else the
/// active server) through `SSHTerminalHostMatch`. Sign-in is the terminal's
/// own, so Face ID for the key works as it does for any host; a Rex reached
/// over Tailscale needs none.
extension AppOpener {
    func performTerminal(_ open: TerminalOpen, generation: UInt64) async -> AppOpenOutcome {
        let serverId = open.sourceServerID ?? windowServerId
        let route = TerminalLinkRoute.decide(
            link: open.link,
            serverHost: serverId.flatMap { serverStore.server(for: $0)?.host },
            profiles: SSHTerminalProfileStore().load(),
            // The Rexes this device reaches over Tailscale with no saved host:
            // the ones added by Tailscale name, which the Rex screen lists too.
            tailnetRex: RexDirectStore().tailnetHosts(),
            serverOffersRex: serverId.map { coordinator.server($0, offers: .rex) } ?? true
        )
        // The host's shell is behind this link, so a locked server asks first.
        if let serverId, route.opensPane {
            guard await scopedLock.authorize(.server(serverId)), isCurrent(generation) else { return .finished }
        }
        guard isCurrent(generation) else { return .finished }
        guard let screen = linkSourceScreen else {
            toast(String(localized: "Open a screen first, then tap the terminal link again."))
            return .finished
        }
        TerminalLinkPresenter.show(route, from: screen, serverId: serverId) { [weak self] message in self?.toast(message) }
        return .finished
    }

    /// The screen a terminal link opens from: the main pane's front screen
    /// for a link from outside the app, which has no pane of its own; else
    /// the window's front screen, the one the link was tapped in.
    private var linkSourceScreen: UIViewController? {
        guard let window = navigation.window else { return nil }
        if followOrigin == .external, let host = PaneHostController.focused(in: window) {
            return host.frontScreen(ofCell: host.panes.mainLeafID)
        }
        return Router.focusedScreen(in: window)
    }
}

@MainActor
enum TerminalLinkPresenter {
    /// `serverId` is the server the link belongs to, which every route that
    /// opens a pane has: it matched that server's address.
    static func show(
        _ route: TerminalLinkRoute,
        from screen: UIViewController,
        serverId: String?,
        toast: (String) -> Void
    ) {
        switch route {
        case .invalid:
            toast(String(localized: "This terminal link is not valid."))
        case .rexOff:
            toast(String(localized: "Rex is turned off on this server. Turn it on in Server Settings › Features."))
        case .noServerHost:
            toast(String(localized: "Connect to a server first, then tap the terminal link again."))
        case .addHost(let serverHost):
            // The existing Add Host form, with the server's host filled in and Multiplexer set
            // to Rex, so saving it makes the same link work.
            Router.push(SSHTerminalSetupViewController(profileID: nil, host: serverHost, presetsRex: true), from: screen)
        case .openPane(let profile, let pane):
            // This host's pane list is already on top: open the pane there, with no second list.
            if let list = screen as? SSHTerminalRexSessionsViewController, list.profileID == profile.id {
                list.openLinkedPane(pane)
            } else {
                // The host's Rex list beside `screen`'s pane, else over `screen`.
                let list = TerminalNavTarget { rexScreen(profile: profile, opening: pane) }
                let content = PaneOpenContent(terminal: list, serverId: serverId ?? "")
                PaneHostController.openBeside(content, kind: .rex, from: screen)
            }
        case .openHostPane(let profile, let pane):
            openPane(.saved(profile), pane, from: screen, serverId: serverId)
        case .openTailnetPane(let host, let pane):
            openPane(.tailnet(host), pane, from: screen, serverId: serverId)
        }
    }

    /// One Rex pane in a terminal of its own beside `screen`'s pane, else over
    /// `screen`: `SSHTerminalRexPaneViewController` opens it where that Rex
    /// answers, without reading its session list first, so a saved host whose
    /// Multiplexer is not Rex and a Rex reached over Tailscale alone both open
    /// with no setting to change.
    private static func openPane(
        _ source: SSHTerminalRexPaneViewController.Source,
        _ link: TerminalDeepLink,
        from screen: UIViewController,
        serverId: String?
    ) {
        // A link carries the two ids only: this names the pane until Rex's own
        // program title arrives with the terminal.
        let target = RexPaneTarget(sessionID: link.sessionID, blockID: link.blockID, label: String(localized: "Rex pane"))
        let opener = TerminalNavTarget { rexPaneScreen(source, target) }
        let content = PaneOpenContent(terminal: opener, serverId: serverId ?? "")
        PaneHostController.openBeside(content, kind: .rex, from: screen)
    }

    /// A saved Rex host's own screen for `pane`: the pane list, which opens the
    /// pane once Rex lists it.
    private static func rexScreen(profile: SSHTerminalProfile, opening pane: TerminalDeepLink) -> UIViewController {
        #if DEBUG
        if let made = linkedPaneScreenForTesting?(profile, pane) { return made }
        #endif
        return SSHTerminalRexSessionsViewController(profile: profile, opening: pane)
    }

    /// The screen that opens `target` where its Rex answers, for the routes that
    /// need no pane list first (a host whose Multiplexer is not Rex, and a Rex
    /// listed over Tailscale alone).
    private static func rexPaneScreen(
        _ source: SSHTerminalRexPaneViewController.Source,
        _ target: RexPaneTarget
    ) -> UIViewController {
        #if DEBUG
        if let made = linkedRexPaneScreenForTesting?(source, target) { return made }
        #endif
        return SSHTerminalRexPaneViewController(source: source, target: target)
    }

    #if DEBUG
    /// The debug harness's screens for a link's pane, over a Rex the simulator
    /// can reach: the same routes, with no host to dial
    /// (`PaneRestorePreviewController`). A route that has no stand-in here
    /// opens its own screen.
    @MainActor static var linkedPaneScreenForTesting: ((SSHTerminalProfile, TerminalDeepLink) -> UIViewController)?
    @MainActor static var linkedRexPaneScreenForTesting: (
        (SSHTerminalRexPaneViewController.Source, RexPaneTarget) -> UIViewController
    )?
    #endif
}
