import Foundation
import Testing
import UIKit
@testable import Oppi

/// Settings > Voice & Dictation over the real page: the window's server's plugin
/// pages on the voice topic are rows, none without a server; the three choices
/// write their preferences.
@Suite("Settings Voice page", .serialized)
@MainActor
struct SettingsVoicePageTests {
    private struct Harness {
        let root: AppRootEnvironment
        let page: SettingsVoiceViewController
        let window: UIWindow
        let restore: () -> Void
    }

    private func makeHarness(
        withServer: Bool,
        pluginSidebar: [PluginScreenSidebarEntry] = [],
        dictation: Bool = false,
        capabilitiesLoaded: Bool = true
    ) throws -> Harness {
        let replyMode = AppPreferences.Voice.replyMode
        let engine = AppPreferences.Voice.engineMode
        let style = AppPreferences.Appearance.dictationIndicatorStyle
        let showFinalPass = AppPreferences.Voice.showFinalPassChanges
        let serverStore = ServerStore()
        let credentials = ServerCredentials(
            host: "mac-studio.test", port: 7749, token: "sk_test", name: "mac-studio", serverFingerprint: "sha256:voice-test"
        )
        let server = try #require(PairedServer(from: credentials, sortOrder: 0))
        if withServer { serverStore.replaceServersForPreview([server]) }
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        if withServer {
            #expect(coordinator.restoreActiveServer(server.id))
            if capabilitiesLoaded {
                coordinator.connection(for: server.id)?.setSplitStreamCapabilitiesForTesting(
                    dictationStream: dictation, pluginSidebar: pluginSidebar
                )
            }
        }
        let root = makeTestAppRoot(coordinator: coordinator)
        let page = SettingsVoiceViewController(root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1000)
        window.rootViewController = page
        window.makeKeyAndVisible()
        return Harness(root: root, page: page, window: window) {
            AppPreferences.Voice.setReplyMode(replyMode)
            AppPreferences.Voice.setEngineMode(engine)
            AppPreferences.Appearance.setDictationIndicatorStyle(style)
            AppPreferences.Voice.setShowFinalPassChanges(showFinalPass)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    private func button(_ item: SettingsVoiceViewController.Item, in page: SettingsVoiceViewController) -> UIButton? {
        page.view.layoutIfNeeded()
        return page.indexPath(for: item)
            .flatMap { page.collectionView.cellForItem(at: $0) }?
            .accessibilityElements?.first as? UIButton
    }

    private func footers(_ page: SettingsVoiceViewController) -> [String] {
        let kind = UICollectionView.elementKindSectionFooter
        return page.collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind)
            .sorted { $0.section < $1.section }
            .compactMap { indexPath in
                if let linkFooter = page.collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? ListLinkFooterCell {
                    return linkFooter.footerText
                }
                return (page.collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? UICollectionViewListCell)
                    .flatMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text }
            }
    }

    @Test("The window's server's voice pages are rows titled by the server; other entries are not")
    func voicePagesAreTheServersOwn() async throws {
        var words = PluginScreenSidebarEntry(id: "acme.words", title: "Words", icon: "book", order: 40, scopes: ["server", "workspace"])
        words.settings = .init(topic: "voice")
        var other = PluginScreenSidebarEntry(id: "acme.other", title: "Other", icon: "book", order: 41, scopes: ["server"])
        other.settings = .init()
        let sidebar = PluginScreenSidebarEntry(id: "acme.sidebar", title: "Sidebar", icon: "book", order: 42, scopes: ["server"])
        let h = try makeHarness(withServer: true, pluginSidebar: [words, other, sidebar])
        defer { h.restore() }
        #expect(await waitForMainActorCondition { button(.plugin("acme.words"), in: h.page) != nil })
        let row = try #require(button(.plugin("acme.words"), in: h.page))
        #expect(row.accessibilityIdentifier == "settings.plugin.acme.words")
        #expect(row.accessibilityLabel == "Words")
        #expect(h.page.indexPath(for: .plugin("acme.other")) == nil)
        #expect(h.page.indexPath(for: .plugin("acme.sidebar")) == nil)

        let alone = try makeHarness(withServer: false, pluginSidebar: [words])
        defer { alone.restore() }
        let expectedFooters = PlatformCapabilities.cohereDictation ? 3 : 2
        #expect(await waitForMainActorCondition { footers(alone.page).count == expectedFooters })
        #expect(alone.page.indexPath(for: .plugin("acme.words")) == nil)
    }

    @Test("While the server dictates through a provider, Send Selected Phrases is this device's grant for that server and provider")
    func sendHintsGrantsThisServerAndProvider() async throws {
        let serverId = "sha256:voice-send-\(UUID().uuidString)"
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.path == "/dictation/dictionary/global" else {
                return try mockJSONResponse(status: 404, json: #"{"error":"not here"}"#, for: request)
            }
            return try mockJSONResponse(json: #"{"revision":1,"phrases":["Oppi"],"provider":"xai"}"#, for: request)
        }
        defer {
            scope.end()
            DictationDictionaryConsent.setEnabled(false, serverId: serverId, provider: "xai")
        }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test"))
        let page = SettingsVoiceViewController(root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1000)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let toggle = { () -> UISwitch? in
            page.view.layoutIfNeeded()
            return page.indexPath(for: .sendHints)
                .flatMap { page.collectionView.cellForItem(at: $0) }
                .flatMap { cell in Self.descendants(of: cell).compactMap { $0 as? UISwitch }.first }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { toggle() != nil })
        let control = try #require(toggle())
        #expect(control.accessibilityIdentifier == "settings.voice.sendHints")
        #expect(!control.isOn, "off until this device grants it")
        #expect(footers(page).last?.contains("its configured xAI speech-to-text service") == true)

        control.setOn(true, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(DictationDictionaryConsent.isEnabled(serverId: serverId, provider: "xai"))
        // A switch of provider starts from no grant.
        #expect(!DictationDictionaryConsent.isEnabled(serverId: serverId, provider: "http"))
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test("Each choice writes its preference with the id it has always had")
    func choicesWritePreferences() async throws {
        // Server dictation on: Server is one of the engine choices this server offers.
        let h = try makeHarness(withServer: true, dictation: true)
        defer { h.restore() }
        AppPreferences.Voice.setEngineMode(.onDevice)
        AppPreferences.Voice.setReplyMode(.manual)
        AppPreferences.Appearance.setDictationIndicatorStyle(.ring)
        #expect(await waitForMainActorCondition { button(.engine, in: h.page) != nil && button(.animation, in: h.page) != nil })

        func choose(_ item: SettingsVoiceViewController.Item, _ title: String) throws {
            let row = try #require(button(item, in: h.page))
            try KitMenuRow.choose(title, in: row)
        }
        try choose(.engine, "Server")
        #expect(AppPreferences.Voice.engineMode == .remote)
        try choose(.replies, "Agent decides")
        #expect(AppPreferences.Voice.replyMode == .autoplay)
        let other = try #require(DictationIndicatorStyle.allCases.first { $0 != .ring })
        try choose(.animation, other.displayName)
        #expect(AppPreferences.Appearance.dictationIndicatorStyle == other)
        #expect(button(.animation, in: h.page)?.accessibilityIdentifier == "settings.dictationIndicatorStyle")
    }

    @Test("The footers follow the engine and the reply mode")
    func footersFollowTheChoices() {
        #expect(SettingsVoiceViewController.dictationFooter(engine: .remote).contains("configured on your paired server"))
        #expect(SettingsVoiceViewController.dictationFooter(engine: .onDevice).contains("Apple's local dictation"))
        #expect(SettingsVoiceViewController.dictationFooter(engine: .onDevice).contains("Show Final-Pass Changes marks words the final pass changed, with Undo."))
        #expect(SettingsVoiceViewController.dictationFooter(engine: .onDevice).contains("does not use the microphone"))
        // A server with no dictation says so and names Apple's local dictation, whatever is stored.
        let without = SettingsVoiceViewController.dictationFooter(engine: .remote, serverDictation: false)
        #expect(without.contains("no dictation set up"))
        #expect(without.contains("Apple's local dictation"))
        #expect(without.contains("Show Final-Pass Changes marks words the final pass changed, with Undo."))
        #expect(!without.contains("configured on your paired server"))
    }

    @Test("Without server dictation, Server is not offered and a stored Server choice shows on-device")
    func storedServerChoiceWithoutDictation() async throws {
        let h = try makeHarness(withServer: true, dictation: false)
        defer { h.restore() }
        AppPreferences.Voice.setEngineMode(.remote)
        h.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition {
            button(.engine, in: h.page)?.accessibilityValue == "On-device (Apple)"
        })
        let row = try #require(button(.engine, in: h.page))
        let expectedWithoutServer = PlatformCapabilities.cohereDictation
            ? ["On-device (Apple)", "On-device (Cohere)"]
            : ["On-device (Apple)"]
        #expect(KitMenuRow.actions(of: row).map(\.title) == expectedWithoutServer)
        #expect(KitMenuRow.actions(of: row).first?.state == .on)
        #expect(await waitForMainActorCondition {
            footers(h.page).contains { $0.contains("no dictation set up") }
        })
        #expect(!footers(h.page).contains { $0.contains("configured on your paired server") })
        #expect(AppPreferences.Voice.engineMode == .remote, "the stored choice is kept for a server that offers Server")

        // No server connected keeps the list and footer as they were: the stored choice and its footer.
        let alone = try makeHarness(withServer: false)
        defer { alone.restore() }
        AppPreferences.Voice.setEngineMode(.remote)
        alone.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition {
            button(.engine, in: alone.page)?.accessibilityValue == "Server"
        })
        let expectedFull = PlatformCapabilities.cohereDictation
            ? ["Server", "On-device (Apple)", "On-device (Cohere)"]
            : ["Server", "On-device (Apple)"]
        #expect(KitMenuRow.actions(of: try #require(button(.engine, in: alone.page))).map(\.title) == expectedFull)
        #expect(await waitForMainActorCondition {
            footers(alone.page).contains { $0.contains("configured on your paired server") }
        })
        #expect(!footers(alone.page).contains { $0.contains("no dictation set up") })
    }

    @Test("Before the server's capabilities load, the full engine list and its footer stay")
    func capabilitiesNotLoadedKeepTheFullList() async throws {
        let h = try makeHarness(withServer: true, capabilitiesLoaded: false)
        defer { h.restore() }
        AppPreferences.Voice.setEngineMode(.remote)
        h.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition {
            button(.engine, in: h.page)?.accessibilityValue == "Server"
        })
        let expectedFull = PlatformCapabilities.cohereDictation
            ? ["Server", "On-device (Apple)", "On-device (Cohere)"]
            : ["Server", "On-device (Apple)"]
        #expect(KitMenuRow.actions(of: try #require(button(.engine, in: h.page))).map(\.title) == expectedFull)
        #expect(await waitForMainActorCondition {
            footers(h.page).contains { $0.contains("configured on your paired server") }
        })
        #expect(!footers(h.page).contains { $0.contains("no dictation set up") })
    }

    @Test("The Settings row names the engine the page uses")
    func rootRowNamesTheEffectiveEngine() async throws {
        do {
            let h = try makeHarness(withServer: true, dictation: false)
            defer { h.restore() }
            AppPreferences.Voice.setEngineMode(.remote)
            #expect(try await rootVoiceRow(h.root) == "On-device (Apple)")
        }
        do {
            let h = try makeHarness(withServer: true, dictation: true)
            defer { h.restore() }
            AppPreferences.Voice.setEngineMode(.remote)
            #expect(try await rootVoiceRow(h.root) == "Server")
        }
        do {
            let h = try makeHarness(withServer: false)
            defer { h.restore() }
            AppPreferences.Voice.setEngineMode(.remote)
            #expect(try await rootVoiceRow(h.root) == "Server", "no server keeps the stored choice")
        }
    }

    /// The value Settings root shows for Voice & Dictation, drawn in a window of its own.
    private func rootVoiceRow(_ root: AppRootEnvironment) async throws -> String? {
        let page = SettingsRootViewController(root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        var row: UIButton?
        for _ in 0..<50 where row == nil {
            page.view.layoutIfNeeded()
            row = Self.descendants(of: page.view).compactMap { $0 as? UIButton }
                .first { $0.accessibilityIdentifier == "settings.row.voice" }
            if row == nil { try? await Task.sleep(for: .milliseconds(20)) }
        }
        return try #require(row).accessibilityValue
    }

    @Test("Tapping the checked On-device item keeps a stored Server choice on a server without dictation")
    func tappingTheCheckedOnDeviceKeepsTheStoredServerChoice() async throws {
        let h = try makeHarness(withServer: true, dictation: false)
        defer { h.restore() }
        AppPreferences.Voice.setEngineMode(.remote)
        h.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition {
            button(.engine, in: h.page)?.accessibilityValue == "On-device (Apple)"
        })
        let row = try #require(button(.engine, in: h.page))
        let expectedWithoutServer = PlatformCapabilities.cohereDictation
            ? ["On-device (Apple)", "On-device (Cohere)"]
            : ["On-device (Apple)"]
        #expect(KitMenuRow.actions(of: row).map(\.title) == expectedWithoutServer)
        #expect(KitMenuRow.actions(of: row).first?.state == .on)
        try KitMenuRow.choose("On-device (Apple)", in: row)
        await Task.yield()
        #expect(
            AppPreferences.Voice.engineMode == .remote,
            "the checked item is already in effect, so tapping it stores nothing"
        )
    }

    @Test("With server dictation, Server is offered and a stored Server choice applies and is checked")
    func storedServerChoiceWithDictation() async throws {
        let h = try makeHarness(withServer: true, dictation: true)
        defer { h.restore() }
        AppPreferences.Voice.setEngineMode(.remote)
        h.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition {
            button(.engine, in: h.page)?.accessibilityValue == "Server"
        })
        let row = try #require(button(.engine, in: h.page))
        let expectedFull = PlatformCapabilities.cohereDictation
            ? ["Server", "On-device (Apple)", "On-device (Cohere)"]
            : ["Server", "On-device (Apple)"]
        #expect(KitMenuRow.actions(of: row).map(\.title) == expectedFull)
        #expect(KitMenuRow.actions(of: row).first?.state == .on)
        #expect(await waitForMainActorCondition {
            footers(h.page).contains { $0.contains("configured on your paired server") }
        })
        #expect(AppPreferences.Voice.engineMode == .remote)
    }

    @Test("Show Final-Pass Changes sits before Dictation Animation, defaults to on, and toggles its preference")
    func showFinalPassChangesToggleWritesPreference() async throws {
        let h = try makeHarness(withServer: true, dictation: true)
        defer { h.restore() }
        UserDefaults.standard.removeObject(forKey: AppPreferenceStore.Voice.showFinalPassChangesKey)
        h.page.setNeedsUpdateProperties()

        let toggle = { () -> UISwitch? in
            h.page.view.layoutIfNeeded()
            return h.page.indexPath(for: .finalPassChanges)
                .flatMap { h.page.collectionView.cellForItem(at: $0) }
                .flatMap { cell in Self.descendants(of: cell).compactMap { $0 as? UISwitch }.first }
        }
        #expect(await waitForMainActorCondition { toggle() != nil })
        let finalPassPath = try #require(h.page.indexPath(for: .finalPassChanges))
        let animationPath = try #require(h.page.indexPath(for: .animation))
        #expect(finalPassPath.section == animationPath.section)
        #expect(finalPassPath.item < animationPath.item)
        #expect(footers(h.page).contains {
            $0.contains("Show Final-Pass Changes marks words the final pass changed, with Undo.")
        })

        let control = try #require(toggle())
        #expect(control.accessibilityIdentifier == "settings.voice.finalPassChanges")
        #expect(control.isOn, "Show Final-Pass Changes defaults to on")
        #expect(AppPreferences.Voice.showFinalPassChanges)

        control.setOn(false, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(!AppPreferences.Voice.showFinalPassChanges)

        control.setOn(true, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(AppPreferences.Voice.showFinalPassChanges)
    }
}
