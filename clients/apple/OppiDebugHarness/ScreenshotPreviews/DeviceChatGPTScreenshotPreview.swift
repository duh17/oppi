#if DEBUG
import Foundation
import PiDeviceKit
import UIKit

/// Debug-only screenshot preview for Sign in with ChatGPT on This iPhone, over the real in-process device host:
/// `/provider-auth/*` is answered by the JS provider host (the server's provider-auth code in JavaScriptCore) and
/// `/models` by the device catalog, with credentials in memory instead of the Keychain.
///
/// `SCREENSHOT_DEVICE_CHATGPT_SHOT` selects the screen:
/// - `providers`: Model Providers for This iPhone, OpenAI offering Connect (Continue with ChatGPT or an API key).
/// - `connected`: Model Providers with a fake ChatGPT credential stored: OpenAI connected, "Using ChatGPT plan".
/// - `sign-in`: the sign-in sheet of a real flow the JS host started (its listener waits on 127.0.0.1:1455); the
///   sign-in browser opens at once.
/// - `notice`: the sheet of a completed sign-in showing the first-use notice.
/// - `model-picker`: the model picker with a fake ChatGPT credential stored, showing "Using ChatGPT plan" and
///   Manage usage.
/// - `chat-error`: a chat on a session the host created with a ChatGPT model, given the error frame the host sends
///   when OpenAI answers with its usage-limit error; the error row offers Manage usage.
@MainActor
final class DeviceChatGPTScreenshotPreviewController: PreviewRootController {
    private var connectionHold: ServerConnection?
    private var chatConnection: ServerConnection?
    private let navigation = SceneNavigation()
    /// The `chat-error` stack's first screen, which the chat is pushed from.
    private let chatHost = UIViewController()
    /// Holds the in-process host's URL protocol registration for as long as the preview shows.
    private let transport: DeviceHostTransport
    private let client: APIClient
    private let shot: String
    private let previewRoot: AppRootEnvironment
    private let serverId: String
    private var presented = false

    init(root _: AppRootEnvironment) {
        let env = ProcessInfo.processInfo.environment
        shot = env["SCREENSHOT_DEVICE_CHATGPT_SHOT"] ?? "providers"
        ScreenshotVolatileDefaults.applyThemeScheme(env["SCREENSHOT_COLOR_SCHEME"] ?? "dark")
        ScreenshotVolatileDefaults.apply(["RecentModelIDs": [String]()])
        ProviderSignInNotice.forgetForPreview(providerId: "openai")

        let credentials = PreviewCredentialStore()
        if ["model-picker", "chat-error", "connected"].contains(shot) {
            credentials.seed("openai", .oauth(.init(
                access: "preview-access",
                refresh: "preview-refresh",
                expires: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                extra: ["clientId": .string("preview-client"), "scopes": .array([.string("chatgpt.tokens.use.direct")])]
            )))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("device-chatgpt-preview-\(UUID().uuidString)")
        let storage = DeviceHostStorage(
            workspacesRootURL: root.appendingPathComponent("Documents", isDirectory: true),
            storesRootURL: root.appendingPathComponent("AppSupport/stores", isDirectory: true)
        )
        let host = DeviceHostServer(
            displayName: "This iPhone",
            storage: storage,
            runtime: ScriptedDeviceSessionRuntime(),
            providerCredentialStore: credentials,
            credentials: PiCredentialStore(backing: credentials),
            installationId: { "6f1c2a9e-0b7d-4e55-9a3c-2d8e4f6b1a70" }
        )
        let transport = DeviceHostTransport(server: host)
        self.transport = transport
        let baseURL = URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)") ?? URL(fileURLWithPath: "/")
        client = transport.makeAPIClient(environment: OppiClientEnvironment(baseURL: baseURL, bearerToken: DeviceHostIdentity.token))

        let server = DeviceHostIdentity.makePairedServer(name: "This iPhone", badgeIcon: .iphone)
        serverId = server.id
        let themeStore = ThemeStore()
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        coordinator.serverStore.replaceServersForPreview([server])
        let conn = coordinator.activatePreviewServer(server, apiClient: client, customEndpoints: true)
        conn.setSplitStreamCapabilitiesForTesting()
        let navigation = navigation
        previewRoot = AppRootEnvironment.preview(coordinator: coordinator, navigation: navigation, themeStore: themeStore)
        connectionHold = conn

        let content: UIViewController
        if shot == "chat-error" {
            // The chat goes in once the host has created its session (`showUsageLimitChat`).
            let chatHost = chatHost
            content = PreviewHost.screenStack(root: previewRoot) { chatHost }
        } else if shot == "model-picker" {
            let client = client
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelPickerViewController(
                    currentModel: "openai/\(PiDeviceCatalog.defaultOpenAIModelId)",
                    chatState: conn.chatState,
                    apiClient: client,
                    onSelect: { _ in },
                    onSetDefault: { _ in }
                )
            }
        } else {
            let target = ModelProvidersNavTarget(serverId: server.id)
            let previewRoot = previewRoot
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelProvidersViewController(target: target, root: previewRoot)
            }
        }
        super.init(root: previewRoot, themeStore: themeStore, content: content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !presented else { return }
        if shot == "chat-error" {
            presented = true
            Task { [weak self] in await self?.showUsageLimitChat() }
            return
        }
        guard shot == "sign-in" || shot == "notice" else { return }
        presented = true
        Task { [weak self] in await self?.presentSignInSheet() }
    }

    /// A ChatGPT session on the host, its first prompt, and the error frame the host sends when OpenAI answers with
    /// its usage-limit error (pi-ai's message, the provider's body inside).
    private func showUsageLimitChat() async {
        do {
            let created = try await client.createWorkspaceSession(
                workspaceId: DeviceHostIdentity.defaultWorkspaceId,
                name: "Release notes",
                model: "openai/\(PiDeviceCatalog.defaultOpenAIModelId)"
            )
            let conn = ServerConnection()
            conn.setPreviewServerId(serverId)
            conn.setAPIClientForTesting(client)
            conn.sessionStore.switchServer(to: serverId)
            conn.sessionStore.upsert(created.session)
            chatConnection = conn
            let chat = ChatViewController(
                sessionId: created.session.id,
                connection: conn,
                navigation: navigation,
                workspaceIdHint: DeviceHostIdentity.defaultWorkspaceId
            )
            Router.push(chat, from: chatHost)
            try await Task.sleep(for: .seconds(1.5))
            let sessionId = created.session.id
            _ = chat.reducer.appendUserMessage("Draft the release notes for 2.4 from the merged pull requests.")
            chat.reducer.process(.error(
                sessionId: sessionId,
                message: #"OpenAI API error (429): {"error":{"message":"You've reached the usage limit for your ChatGPT plan in this app.","type":"usage_limit","code":"subscription_sharing_usage_limit_exceeded"}}"#
                    + "\nCheck your ChatGPT usage: https://chatgpt.com/settings/usage",
                code: "model_error"
            ))
        } catch {
            NSLog("device-chatgpt preview: \(error)")
        }
    }

    private func presentSignInSheet() async {
        do {
            let status = try await client.listProviderAuthStatus()
            guard let openai = status.first(where: { $0.id == "openai" }) else { return }
            var flow = try await client.startProviderAuthFlow(providerId: "openai", launchMode: .phoneBrowser)
            for _ in 0..<40 where flow.auth == nil {
                try await Task.sleep(for: .milliseconds(100))
                flow = try await client.getProviderAuthFlow(flowId: flow.flowId)
            }
            if shot == "notice" {
                // A finished sign-in (the real one needs a ChatGPT account at OpenAI's page).
                flow = ProviderAuthFlowSnapshot(
                    flowId: flow.flowId, providerId: flow.providerId, flowType: flow.flowType,
                    launchMode: flow.launchMode, status: .completed, auth: flow.auth, prompt: nil,
                    lastProgress: nil, error: nil, createdAt: flow.createdAt, updatedAt: flow.updatedAt,
                    expiresAt: flow.expiresAt
                )
            }
            let attempt = ProviderAuthFlowAttempt(
                flow: flow,
                client: client,
                serverId: serverId,
                serverName: "This iPhone",
                providerName: openai.name,
                oauth: openai.oauth
            )
            if shot == "sign-in" { attempt.startPolling() }
            let sheet = ProviderSignInViewController(
                attempt: attempt,
                root: previewRoot,
                visibleServerId: { [serverId] in serverId },
                onDone: {},
                onCancel: {}
            )
            Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
        } catch {
            NSLog("device-chatgpt preview: \(error)")
        }
    }
}

/// Provider credentials in memory for the preview's device host.
private final class PreviewCredentialStore: DeviceProviderCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: DeviceProviderCredential] = [:]

    func seed(_ providerId: String, _ credential: DeviceProviderCredential) {
        lock.withLock { items[providerId] = credential }
    }

    func save(_ credential: DeviceProviderCredential, for providerId: String) throws {
        lock.withLock { items[providerId] = credential }
    }

    func read(for providerId: String) throws -> DeviceProviderCredential? {
        lock.withLock { items[providerId] }
    }

    func delete(for providerId: String) throws {
        _ = lock.withLock { items.removeValue(forKey: providerId) }
    }

    func list() throws -> [DeviceProviderCredentialMetadata] {
        lock.withLock { items.map { $0.value.metadata(providerId: $0.key) }.sorted { $0.providerId < $1.providerId } }
    }
}
#endif
