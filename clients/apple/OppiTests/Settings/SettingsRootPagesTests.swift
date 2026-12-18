import Testing
@testable import Oppi

/// The rows App Settings lists: every page with a server, and only the pages
/// that work without one from the local home.
@Suite("Settings root pages")
@MainActor
struct SettingsRootPagesTests {
    @Test("The local home's Settings lists only pages that work without a server")
    func localListsDevicePagesOnly() {
        let local = SettingsRootViewController.pageItems(isLocal: true, showsPanes: true)
        // Experiments holds This iPhone, which runs with no server.
        #expect(local == [.general, .appearance, .voice, .privacy, .experiments, .storage])
        // Text sizes code and messages, which the local home never shows.
        let serverBacked: [SettingsRootViewController.Item] = [
            .chat, .sessions, .panes, .text, .editor, .sshTerminal, .tailscale, .wireGuard,
        ]
        #expect(serverBacked.allSatisfy { !local.contains($0) })
    }

    @Test("With a server, Settings keeps every page, Panes only where the window splits")
    func pairedKeepsEveryPage() {
        let wide = SettingsRootViewController.pageItems(isLocal: false, showsPanes: true)
        let compact = SettingsRootViewController.pageItems(isLocal: false, showsPanes: false)
        #expect(wide.contains(.panes) && !compact.contains(.panes))
        #expect([.chat, .sessions, .editor, .sshTerminal, .experiments].allSatisfy { wide.contains($0) })
        #expect(SettingsRootViewController.localPages.allSatisfy { compact.contains($0) })
    }
}
