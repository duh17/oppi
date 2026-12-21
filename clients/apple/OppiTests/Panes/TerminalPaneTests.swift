import Testing
import UIKit
@testable import Oppi

/// A terminal inside a split pane, in a real window: it goes quiet while its
/// pane is hidden, and a terminal another pane already draws is focused there
/// rather than drawn a second time.
@MainActor
@Suite("Terminal panes", .serialized, .timeLimit(.minutes(1)))
struct TerminalPaneTests {
    private final class QuietConnection: SSHTerminalConnection {
        func close() {}
        func send(_ bytes: Data) async throws {}
        func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {}
        func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
            throw SSHConnectionError.notConnected
        }
        func run(_ command: String, input: Data) async throws -> SSHExecResult {
            throw SSHConnectionError.commandRequestRejected
        }
        func checkAlive() async throws {}
        func cancel() async {}
    }

    /// The mini with a split beside the routed pane, in landscape (`.row`), or
    /// below it in portrait (`.column`): the split's id and its stack.
    private func splitHost(axis: PaneAxis = .row) throws -> (host: PaneTestHost, split: PaneID, stack: UINavigationController) {
        let host = axis == .row
            ? PaneTestHost(width: 1133, height: 744, inNavigation: true)
            : PaneTestHost(width: 744, height: 1133, inNavigation: true)
        host.act { host.panes.split(axis: axis) }
        let split = try #require(host.scenePanes.splitLeaves.first?.id)
        let stack = try #require(host.panes.children.compactMap { $0 as? UINavigationController }.first {
            host.panes.cell(holding: $0.topViewController ?? $0) == split
        })
        // The grid paints only while the scene is active (`MountedTerminalTestController`).
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        return (host, split, stack)
    }

    /// The terminal's takes of `block` so far (`session.own_block`, take).
    private func takes(of block: String, in rig: RexSessionTerminalTests.Rig) -> Int {
        rig.fake.requests("session.own_block").filter {
            $0.payload.contains(block) && $0.payload.contains(#""mode":"take""#)
        }.count
    }

    /// Another pane's zoom parks the terminal's pane: its Rex session stops
    /// keeping neighbours live and leaves a pane the Mac app took to the Mac,
    /// and takes it back once the pane shows again.
    @Test func aHiddenPaneLeavesItsRexPaneToTheMacUntilItShowsAgain() async throws {
        let rig = try await RexSessionTerminalTests().open(["a", "b", "c"])
        let (host, split, stack) = try splitHost()
        defer {
            host.hide()
        }
        let terminal = SSHTerminalViewController(channel: rig.channel, reconnect: {}, editHost: {})
        host.act { stack.pushViewController(terminal, animated: false) }
        host.panes.updateVisibility()
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { rig.model.isWarming },
                     "the shown pane keeps its neighbours live")
        let a = RexSessionTerminalTests.block("a")

        host.act { host.panes.zoom(host.scenePanes.mainLeafID) }
        #expect(host.panes.cellPresentation?.frames[split] == nil, "the zoom hides the terminal's pane")
        #expect(!rig.model.isWarming, "a hidden pane keeps no neighbours live")
        #expect(!rig.channel.isViewed, "nor takes the host's clipboard writes")
        let before = takes(of: a, in: rig)
        rig.fake.takeAsAnotherClient(a, columns: 120, rows: 40)
        _ = await waitForMainActorCondition(timeout: .milliseconds(400)) { false }
        #expect(takes(of: a, in: rig) == before, "the pane stays the Mac's while hidden")
        #expect(rig.fake.size(of: a) == RexFakeSession.Size(columns: 120, rows: 40))

        host.act { host.panes.zoom(nil) }
        #expect(rig.model.isWarming, "shown again, it keeps its neighbours live")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { takes(of: a, in: rig) > before },
                "and takes its pane back")
        await rig.stop()
    }

    /// The grid, the terminal it paints, and `pane` in Rex have one size: the
    /// program draws for the rows the person sees.
    private func sizedAlike(_ grid: SSHTerminalGridView, _ rig: RexSessionTerminalTests.Rig, pane: String, in host: PaneTestHost) -> Bool {
        host.window.layoutIfNeeded()
        guard let shown = grid.geometry(for: grid.bounds.size) else { return false }
        let engine = rig.channel.engine.geometry
        return engine.columns == shown.columns && engine.rows == shown.rows
            && rig.fake.size(of: pane) == RexFakeSession.Size(columns: shown.columns, rows: shown.rows)
    }

    /// What `sizedAlike` compares, for a failure message.
    private func sizes(_ grid: SSHTerminalGridView, _ rig: RexSessionTerminalTests.Rig, pane: String) -> String {
        let shown = grid.geometry(for: grid.bounds.size).map { "\($0.columns)×\($0.rows)" } ?? "none"
        let engine = rig.channel.engine.geometry
        let rex = rig.fake.size(of: pane).map { "\($0.columns)×\($0.rows)" } ?? "none"
        return "grid \(shown), terminal \(engine.columns)×\(engine.rows), Rex \(rex)"
    }

    /// The software keyboard as UIKit announces it, docked with its top at
    /// `top` in `window`, or gone below it. Nothing moves the real keyboard
    /// guide, so the size a transition predicts misses: only the size the grid
    /// settles at, which the transition reports when it lands, is the grid's.
    private func keyboard(top: CGFloat, in window: UIWindow) throws {
        let screen = try #require(window.windowScene?.screen)
        let frame = window.convert(CGRect(x: 0, y: top, width: window.bounds.width, height: 336), to: screen.coordinateSpace)
        NotificationCenter.default.post(
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: screen,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: frame,
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
                UIResponder.keyboardAnimationCurveUserInfoKey: 7,
            ]
        )
        window.layoutIfNeeded()
    }






    /// The first view in `root`'s tree carrying `identifier`.
    static func find(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews {
            if let found = find(identifier, in: child) { return found }
        }
        return nil
    }

    /// The bar's one line of text.
    static func findText(in root: UIView) -> String? {
        if let label = root as? UILabel { return label.text }
        for child in root.subviews {
            if let text = findText(in: child) { return text }
        }
        return nil
    }

    /// Back from a folder terminal skips its connecting page. In the pane the
    /// chat's Terminal opened, it closes that pane and ends the terminal, so
    /// Terminal again dials a fresh one; pushed over the chat (a compact
    /// window), it returns to the chat and keeps the terminal to return to.
    @Test(arguments: [true, false])
    func backFromAFolderTerminal(inPane: Bool) async throws {
        let profile = SSHTerminalProfile(host: "mac-studio.invalid", username: "alex").normalized()
        let target = SSHTerminalFolderTarget(serverHost: profile.host, folder: "/Users/alex/oppi")
        let channel = try SSHTerminalChannel()
        channel.opened(QuietConnection())
        // Live already, so the folder screen shows it without dialing.
        SSHTerminalRegistry.shared.adopt(channel, profile: profile, folder: target.folder, queue: SSHTerminalEventQueue())
        let host = PaneTestHost(width: 1133, height: 744, inNavigation: true)
        defer {
            host.hide()
            SSHTerminalRegistry.shared.close(channel, reason: "done")
        }
        host.scenePanes.preferences = try #require(UserDefaults(suiteName: "TerminalPaneTests-\(UUID().uuidString)"))
        let chat = try #require(host.screen.navigationController)
        let folder = SSHTerminalFolderViewController(profile: profile, target: target)
        if inPane {
            let content = PaneOpenContent(terminal: TerminalNavTarget { folder }, serverId: "s")
            var opened = false
            host.act {
                opened = host.openBeside(content, kind: .terminal, from: .row(host.scenePanes.mainLeafID))
            }
            try #require(opened, "the terminal opened in a pane beside the chat")
        } else {
            host.act { chat.pushViewController(folder, animated: false) }
        }
        try #require(await waitForMainActorCondition(timeout: .seconds(2)) {
            (folder.navigationController?.topViewController as? SSHTerminalViewController)?.channel === channel
        }, "the folder screen showed its terminal")
        let terminal = try #require(folder.navigationController?.topViewController)

        host.act { _ = terminal.accessibilityPerformEscape() }

        if inPane {
            #expect(host.scenePanes.splitLeaves.isEmpty, "Back closed the terminal's pane")
            #expect(!SSHTerminalRegistry.shared.holds(channel), "and ended its terminal")
            #expect(!channel.connected)
        } else {
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) { chat.viewControllers == [host.screen] },
                    "Back returned to the chat past the connecting page: \(chat.viewControllers)")
            #expect(SSHTerminalRegistry.shared.holds(channel), "the terminal stays to return to")
            #expect(channel.connected)
        }
    }





    /// The window's shell on the iPad mini, in landscape until `rotate` turns it;
    /// `compact`: on an iPhone instead.
    @MainActor
    private final class ShellWindow {
        let root = makeTestAppRoot()
        let window: UIWindow
        let shell: WorkspaceShellController
        var navigation: SceneNavigation { root.navigation }

        init(compact: Bool = false) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = compact ? CGRect(x: 0, y: 0, width: 402, height: 874) : CGRect(x: 0, y: 0, width: 1133, height: 744)
            window.traitOverrides.horizontalSizeClass = compact ? .compact : .regular
            window.traitOverrides.verticalSizeClass = .regular
            shell = WorkspaceShellController(root: root)
            window.rootViewController = shell
            window.makeKeyAndVisible()
        }

        func hide() {
            window.isHidden = true
            window.rootViewController = nil
        }

        var stack: ShellNavigationController? { TerminalPaneTests.mainStack(in: shell) }
        var split: UISplitViewController? { TerminalPaneTests.first(UISplitViewController.self, in: shell) }

        func settles(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(3)) {
                self.shell.updatePropertiesIfNeeded()
                self.window.layoutIfNeeded()
                return self.stack?.transitionCoordinator == nil && condition()
            }
        }

        /// Turns the window to portrait (the stack shell) and back to landscape.
        func rotateAndBack() async -> Bool {
            window.frame = CGRect(x: 0, y: 0, width: 744, height: 1133)
            guard await settles({ self.navigation.workspaceNavigationPresentation == .stack }) else { return false }
            window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
            return await settles { self.navigation.workspaceNavigationPresentation == .split }
        }
    }


    /// A terminal opened from a page its list pushed (a host's form) sits over
    /// that page. A turn to portrait and back keeps the page under the
    /// terminal, and Back returns to it with its connect chrome still
    /// presenting: a host-key trust prompt opens over the page.
    @Test func aTurnKeepsThePageATerminalWasOpenedFromAndItsTrustPrompt() async throws {
        let registry = SSHTerminalRegistry(
            backgroundTasks: FakeBackgroundTasks(), sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        let profile = SSHTerminalProfile(host: "mac-studio.invalid", username: "alex", authentication: .deviceKey)
        let channel = try SSHTerminalChannel()
        channel.opened(QuietConnection())
        registry.adopt(channel, profile: profile, queue: SSHTerminalEventQueue())
        let shell = try ShellWindow()
        defer {
            shell.hide()
            registry.closeAll(reason: "done")
        }
        shell.navigation.open(.place(.utility(.sshTerminal)))
        #expect(await shell.settles { shell.stack?.topViewController is SSHTerminalHostListViewController })
        let list = try #require(shell.stack?.topViewController)
        let form = UIViewController()
        Router.push(form, from: list)
        #expect(await shell.settles { shell.stack?.topViewController === form })

        let session = SSHTerminalConnectSession(registry: registry)
        let chrome = SSHTerminalConnectChrome(
            host: form, session: session, profile: { profile }, setProfile: { _ in },
            editHost: {}, submitPassword: { _ in }, onSaved: { _ in }
        )
        session.show(try #require(registry.terminal(for: profile.id)))
        chrome.sync()
        #expect(await shell.settles { (shell.stack?.topViewController as? SSHTerminalViewController)?.channel === channel },
                "the form's connect opened the terminal")
        let terminal = try #require(shell.stack?.topViewController)
        #expect(await shell.settles { shell.split?.displayMode == .secondaryOnly }, "the terminal takes the full width")

        #expect(await shell.rotateAndBack())
        #expect(await shell.settles {
            guard let screens = shell.stack?.viewControllers, let at = screens.firstIndex(of: form) else { return false }
            return screens.last === terminal && at == screens.count - 2
        }, "the form stays under the terminal: \(shell.stack?.viewControllers ?? [])")

        _ = terminal.accessibilityPerformEscape()
        #expect(await shell.settles { shell.stack?.topViewController === form }, "Back returned to the form")
        session.showsTerminal = false
        chrome.sync()
        let key = SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZbA0Hd5UkWHXHAQsrp7ZCdVjLOZsb9eJwvcdU6UT5q")
        session.hostFailure = .unknownHostKey(key)
        chrome.sync()
        #expect(await shell.settles {
            ((form.presentedViewController as? UINavigationController)?.viewControllers.first ?? form.presentedViewController)
                is SSHTerminalTrustViewController
        }, "the trust prompt opens over the form")
        session.hostFailure = nil
        chrome.sync()
    }

    /// The main pane's routed stack: the one inside the pane host, not the sidebar's.
    static func mainStack(in shell: UIViewController) -> ShellNavigationController? {
        first(PaneHostController.self, in: shell).flatMap { first(ShellNavigationController.self, in: $0) }
    }

    static func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
        if let match = controller as? T { return match }
        return controller.children.lazy.compactMap { first(type, in: $0) }.first
    }

}
