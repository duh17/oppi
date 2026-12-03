#if DEBUG
import UIKit

/// A stand-in connection to a fake Rex host: every stream the monitor opens
/// is a new connection to the same `world` (the preview's by default), as a
/// new SSH exec channel is a new bridge to Rex.
@MainActor
final class RexPreviewStreamHost: RexStreamHost {
    private(set) var hosts: [RexFakeHost] = []
    let world: RexFakeWorld
    var isConnected: Bool { true }

    init(world: RexFakeWorld = .preview()) { self.world = world }

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        guard RexBridge.isBridge(command) else { throw SSHConnectionError.notConnected }
        let host = world.host()
        hosts.append(host)
        return host.open(sink: sink)
    }

    /// The fake host has no Rex CLI (`RexBridge.statusCommand`); the bridge is its way in.
    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        throw SSHConnectionError.commandRequestRejected
    }
}

/// `SCREENSHOT_SCREEN=ssh-terminal-rex-list`: the Rex screen over two saved
/// hosts (`rexHostID` first). Each host's sessions come from a fake Rex
/// (`RexFakeHost.preview()`: two sessions, one with a pane waiting on a
/// permission), and a tap on a session opens a fake Rex session terminal, as
/// the real screen opens the host's own.
///
/// `ssh-terminal-rex-list-agents`: one saved host by its long Tailscale name,
/// whose Rex runs Claude Code, pi, Codex, a shell, Neovim, and an empty
/// session (`RexFakeWorld.agents()`), with process facts as Rex reports them.
final class SSHTerminalRexListPreviewController: PreviewRootController {
    static let rexHostID = UUID(uuid: (0x5E, 0x5E, 0x5E, 0x5E, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))

    /// The tasks feeding the fake terminals a list opened. The list's follower
    /// factory holds it, so the tasks live as long as the list.
    private final class Consumers {
        var tasks: [Task<Void, Never>] = []
        deinit { tasks.forEach { $0.cancel() } }
    }

    /// The fake Rex every host reads, and the hosts listed.
    enum Fixture {
        case twoHosts
        case agents
    }

    init(fixture: Fixture = .twoHosts) {
        if ProcessInfo.processInfo.environment["SCREENSHOT_COLOR_SCHEME"] == "light" {
            ScreenshotVolatileDefaults.applyTheme(.light)
        } else {
            ScreenshotVolatileDefaults.applyDarkTheme(true)
        }
        let themeStore = ThemeStore()
        let root = AppRootEnvironment.preview(
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            themeStore: themeStore
        )
        let list = switch fixture {
        case .twoHosts:
            Self.makeList(hosts: [
                SSHTerminalProfile(
                    id: Self.rexHostID, host: "mac-studio.invalid", username: "alex", opensRexSessions: true
                ),
                SSHTerminalProfile(host: "devbox.invalid", port: 2222, username: "dev", authentication: .deviceKey),
            ])
        case .agents:
            Self.makeList(hosts: [
                SSHTerminalProfile(
                    id: Self.rexHostID, host: "mac-studio.tail4f2c9a.ts.net", username: "alex", opensRexSessions: true
                ),
            ], world: { RexFakeWorld.agents() })
        }
        super.init(
            root: root,
            themeStore: themeStore,
            content: PreviewHost.screenStack(root: root) { list }
        )
    }

    /// The Rex screen over `hosts` (saved in the argument domain only: no
    /// persistent defaults and no Keychain are written), each host's Rex the
    /// fake one, off the tailnet. A tapped session opens a fake Rex session
    /// terminal pushed over the list, as the real screen opens the host's own.
    static func makeList(
        hosts: [SSHTerminalProfile], world: @escaping @MainActor () -> RexFakeWorld = { RexFakeWorld.preview() }
    ) -> RexListViewController {
        applyCatalog(hosts)
        // The list is made with the factory that opens its sessions, so the
        // factory reaches the list through a reference set once it exists.
        weak var listRef: RexListViewController?
        let consumers = Consumers()
        let list = RexListViewController(makeFollower: { profile in
            let follower = SSHTerminalRexFollower(
                profile: profile, promptsAutomatically: false, standIn: RexPreviewStreamHost(world: world())
            )
            follower.monitor.openPane = { pane in
                Task { @MainActor in
                    guard let list = listRef, let channel = try? SSHTerminalChannel() else { return }
                    if let task = await SSHTerminalPreviewController.playRexSession(on: channel) {
                        consumers.tasks.append(task)
                    }
                    // As the connect flow opens one: a route in the main pane, pushed in a side pane.
                    TerminalNavTarget {
                        SSHTerminalViewController(
                            channel: channel, reconnect: {}, editHost: {}, hostLabel: "alex@mac-studio \u{00B7} \(pane.label)"
                        )
                    }.show(from: list)
                }
            }
            return follower
        }, tailnetRex: RexTailnetSection(
            // Off the tailnet whatever the machine running it is on, so the
            // saved host's Rex section is the whole Rex list.
            store: RexDirectStore(defaults: UserDefaults(suiteName: "rex-list-preview-tailnet") ?? .standard), reach: { .none }
        ), startsTailnet: {})
        listRef = list
        return list
    }

    /// The hosts above, saved in the argument domain only.
    static func applyCatalog(_ hosts: [SSHTerminalProfile]) {
        var values: [String: Any] = [:]
        values[SSHTerminalProfileStore.catalogKey] = try? JSONEncoder().encode(SSHTerminalCatalog(profiles: hosts))
        ScreenshotVolatileDefaults.apply(values)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// The screen a link's pane opens in: a fake Rex session terminal, pushed over a
/// blank screen of its own, as `SSHTerminalRexPaneViewController` pushes the
/// real one.
final class RexPaneStandInController: UIViewController {
    private var consumers: [Task<Void, Never>] = []
    private var opened = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !opened, let channel = try? SSHTerminalChannel() else { return }
        opened = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let task = await SSHTerminalPreviewController.playRexSession(on: channel) {
                consumers.append(task)
            }
            TerminalNavTarget {
                SSHTerminalViewController(channel: channel, reconnect: {}, editHost: {}, hostLabel: "alex@mac-studio")
            }.show(from: self)
        }
    }
}
#endif
