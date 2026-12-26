import Foundation
import Testing
import UIKit
@testable import Oppi

/// About This Server's update rows follow what the server reports.
@Suite("About This Server page", .serialized)
@MainActor
struct ServerAboutPageTests {
    // MARK: - About: which update rows show

    private typealias About = ServerAboutViewController

    private func update(
        kind: String = "npm-global",
        available: Bool = false,
        status: String = "idle",
        error: String? = nil,
        latest: String? = "9.9.9"
    ) -> ServerInfo.UpdateInfo {
        ServerInfo.UpdateInfo(
            installKind: kind,
            latestVersion: latest,
            available: available,
            manualCommand: "npm install -g oppi-server@latest",
            status: status,
            error: error,
            restartMode: "automatic"
        )
    }

    private func rows(
        _ update: ServerInfo.UpdateInfo?,
        belowMinimum: Bool = false,
        inFlight: Bool = false,
        didNotReturn: Bool = false
    ) -> [About.Item] {
        About.updateItems(update: update, belowMinimum: belowMinimum, inFlight: inFlight, didNotReturn: didNotReturn)
    }

    @Test("Nothing to say hides the Update section")
    func idleServerHidesTheSection() {
        #expect(rows(nil).isEmpty)
        #expect(rows(update()).isEmpty)
    }

    @Test("An update, or a rebuild of a linked checkout, offers its button under its headline")
    func availableUpdateOffersTheButton() {
        #expect(rows(update(available: true)) == [.updateAvailable, .updateButton])
        #expect(rows(update(kind: "source-link", available: true)) == [.updateAvailable, .updateButton])
        // Nothing newer is named, so there is no headline, only the button.
        #expect(rows(update(available: true, latest: nil)) == [.updateButton])
    }

    @Test("While the server installs or restarts only its progress shows; a started update leaves its button, which the page disables")
    func progressHidesTheButton() {
        #expect(rows(update(available: true, status: "installing")) == [.updateProgress])
        #expect(rows(update(available: true, status: "restarting")) == [.updateProgress])
        #expect(rows(update(available: true), inFlight: true) == [.updateProgress, .updateAvailable, .updateButton])
    }

    @Test("A restart the server needs, or a failure it reports, is said before the button")
    func restartAndFailure() {
        #expect(rows(update(available: true, status: "restart-needed")) == [.updateRestartNeeded])
        #expect(rows(update(available: true, status: "failed", error: "npm said no")) == [.updateError, .updateAvailable, .updateButton])
        // A failure with no message has nothing to show.
        #expect(rows(update(status: "failed")).isEmpty)
    }

    @Test("A server that did not come back says only that")
    func didNotReturnSaysOnlyThat() {
        #expect(rows(update(available: true), didNotReturn: true) == [.updateDidNotReturn])
        #expect(rows(nil, didNotReturn: true) == [.updateDidNotReturn])
    }

    @Test("An install the app cannot update shows the command to run by hand")
    func manualInstallShowsTheCommand() {
        #expect(rows(update(kind: "manual")) == [.manualCommand, .manualCopy])
        #expect(rows(update(kind: "managed", available: true)) == [.manualCommand, .manualCopy])
    }

    @Test("A server older than the app says so, with the way to fix it")
    func belowMinimum() {
        #expect(rows(nil, belowMinimum: true) == [.minimumVersion, .manualCommand, .manualCopy])
        #expect(rows(update(available: true), belowMinimum: true) == [.minimumVersion, .updateAvailable, .updateButton])
        // The notice waits while the update that would clear it runs.
        #expect(rows(update(available: true, status: "installing"), belowMinimum: true) == [.updateProgress])
    }

    // MARK: - About: the page

    private func present(_ page: UIViewController, height: CGFloat = 1600) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        page.view.layoutIfNeeded()
        return window
    }

    private func makeServer() throws -> PairedServer {
        try #require(PairedServer(
            from: ServerCredentials(host: "about.test", port: 7749, token: "sk_test", name: "about", scheme: .https, serverFingerprint: "about-server"),
            sortOrder: 0
        ))
    }

    @Test("The page lists the server's facts and voice backends and, for an available update, its headline and button")
    func pageShowsFactsAndUpdate() async throws {
        let server = try makeServer()
        let serverStore = ServerStore()
        serverStore.replaceServersForPreview([server])
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        let root = makeTestAppRoot(coordinator: coordinator)
        let model = ServerSettingsModel.screenshotFixture(coordinator: coordinator, serverId: server.id, currentDeviceId: "dev", updateAvailable: true)
        let page = About(model: model, server: server, root: root)
        let window = try present(page)
        defer { window.isHidden = true; window.rootViewController = nil }

        #expect(page.items(in: .status) == [.connection, .uptime, .piSDK, .piTUI, .oppiServer])
        #expect(page.items(in: .identity) == [.address, .fingerprint])
        #expect(page.items(in: .update) == [.updateAvailable, .updateButton])
        #expect(page.items(in: .voice) == [.voice("dictation"), .voice("readAloud"), .voice("liveVoice")])
        #expect(page.title == "About This Server")
        #expect(page.collectionView.accessibilityIdentifier == "server.about.list")
        // The "Server" row is "Oppi Server".
        #expect(Self.texts(in: page.view).contains("Oppi Server"))
        #expect(Self.texts(in: page.view).contains("Update available: 1.5.0"))
    }

    @Test("Under a chosen name the page still says the server's own name, address and fingerprint")
    func chosenNameHidesNoIdentity() async throws {
        var server = try makeServer()
        server.choose(name: "Attic")
        let serverStore = ServerStore()
        serverStore.replaceServersForPreview([server])
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        let model = ServerSettingsModel.screenshotFixture(coordinator: coordinator, serverId: server.id, currentDeviceId: "dev", updateAvailable: false)
        let page = About(model: model, server: server, root: makeTestAppRoot(coordinator: coordinator))
        let window = try present(page)
        defer { window.isHidden = true; window.rootViewController = nil }

        #expect(page.items(in: .identity) == [.ownName, .address, .fingerprint])
        #expect(page.copyText(of: .ownName) == "about")
        #expect(page.copyText(of: .address) == "https://about.test:7749")
        #expect(page.copyText(of: .fingerprint) == "about-server")
        #expect(Self.texts(in: page.view).contains("https://about.test:7749"))
        #expect(Self.texts(in: page.view).contains("about-server"))
    }

    @Test("An update the server refuses to start says so in its own row, not the load's")
    func refusedUpdateShowsItsOwnRow() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if request.httpMethod == "POST", request.url?.path.hasSuffix("/server/update") == true {
                return try mockJSONResponse(status: 500, json: #"{"error":"npm is busy"}"#, for: request)
            }
            return nil
        })
        defer { routes.end() }
        let serverId = "about-update-server"
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "about-update.test")
        )
        let server = try #require(root.coordinator.serverStore.server(for: serverId))
        let model = ServerSettingsModel.screenshotFixture(
            coordinator: root.coordinator, serverId: serverId, currentDeviceId: "dev", updateAvailable: true
        )
        let page = About(model: model, server: server, root: root)
        let window = try present(page)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(!page.items(in: .status).contains(.updateStartError))

        await model.startServerUpdate()

        // The page loaded fine: the refusal is the update's, and it has its own row.
        #expect(model.updateStartError == "npm is busy")
        #expect(model.loadError == nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return page.items(in: .status).first == .updateStartError
        }, "the refused update is the first thing the status section says")
        #expect(Self.texts(in: page.view).contains("Couldn't Start the Update"))
        #expect(!page.items(in: .update).contains(.updateProgress), "nothing says an update is running")
    }

    @Test("Server Settings and About This Server show /server/info warnings verbatim and hide them when absent")
    func serverInfoWarningsShowVerbatimOnSettingsAndAbout() async throws {
        let pluginMessage = "Plugin flaky-plugin crashed the server at 2026-12-10T22:00:00.000Z (boom) and was turned off. Fix it, then run `oppi extensions enable flaky-plugin`."
        let genericMessage = "Safe mode is on: the server runs in safe mode (OPPI_SAFE_MODE), so owner plugins are not loaded."
        let warningsJSON = """
        {
          "name": "mac-studio",
          "version": "1.4.2",
          "uptime": 60,
          "os": "darwin",
          "arch": "arm64",
          "hostname": "mac-studio",
          "nodeVersion": "v24.1.0",
          "piVersion": "0.85.1",
          "configVersion": 1,
          "warnings": [
            {
              "kind": "plugin_disabled",
              "plugin": "flaky-plugin",
              "at": "2026-12-10T22:00:00.000Z",
              "message": "\(pluginMessage)"
            },
            {
              "kind": "safe_mode",
              "message": "\(genericMessage)"
            }
          ],
          "stats": {
            "workspaceCount": 1,
            "activeSessionCount": 0,
            "totalSessionCount": 1,
            "skillCount": 0,
            "modelCount": 1
          }
        }
        """
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if request.url?.path.hasSuffix("/server/info") == true {
                return try mockJSONResponse(status: 200, json: warningsJSON, for: request)
            }
            return nil
        })
        defer { routes.end() }

        let serverId = "warnings-server"
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "warnings.test")
        )
        let server = try #require(root.coordinator.serverStore.server(for: serverId))
        let model = ServerSettingsModel(coordinator: root.coordinator, serverId: serverId)
        await model.load()

        let settingsPage = ServerSettingsViewController(server: server, root: root, model: model)
        // One layout pass must show the rows, and the keyboard's guide has no place yet in it.
        settingsPage.endsAtKeyboard = false
        let settingsWindow = try present(settingsPage)
        defer { settingsWindow.isHidden = true; settingsWindow.rootViewController = nil }

        #expect(settingsPage.items(in: .warnings) == [.warning(0), .warning(1)])
        let settingsTexts = Self.texts(in: settingsPage.view)
        #expect(settingsTexts.contains(pluginMessage))
        #expect(settingsTexts.contains(genericMessage))
        #expect(settingsPage.copyText(of: .warning(0)) == pluginMessage)

        let aboutPage = About(model: model, server: server, root: root)
        let aboutWindow = try present(aboutPage)
        defer { aboutWindow.isHidden = true; aboutWindow.rootViewController = nil }

        #expect(aboutPage.items(in: .warnings) == [.warning(0), .warning(1)])
        let aboutTexts = Self.texts(in: aboutPage.view)
        #expect(aboutTexts.contains(pluginMessage))
        #expect(aboutTexts.contains(genericMessage))
        #expect(aboutPage.copyText(of: .warning(1)) == genericMessage)

        // When /server/info reports no warnings, the section is hidden on both screens.
        let cleanModel = ServerSettingsModel.screenshotFixture(
            coordinator: root.coordinator, serverId: serverId, currentDeviceId: "dev", updateAvailable: false
        )
        let cleanSettings = ServerSettingsViewController(server: server, root: root, model: cleanModel)
        let cleanWindow = try present(cleanSettings)
        defer { cleanWindow.isHidden = true; cleanWindow.rootViewController = nil }
        #expect(!cleanSettings.sections().contains { $0.id == .warnings })
        #expect(!cleanSettings.shownItems.contains(.warning(0)))
    }

    private static func texts(in view: UIView) -> [String] {
        var found: [String] = []
        func walk(_ view: UIView) {
            if let label = view as? UILabel, let text = label.text { found.append(text) }
            if let content = (view as? UIContentView)?.configuration as? UIListContentConfiguration {
                found.append(contentsOf: [content.text, content.secondaryText].compactMap { $0 })
            }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }
}
