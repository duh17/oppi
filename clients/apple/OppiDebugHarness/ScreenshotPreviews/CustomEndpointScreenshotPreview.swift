#if DEBUG
import Foundation
import UIKit

/// Debug-only screenshot preview for Slice 2 custom model endpoints on This iPhone.
///
/// Captures the real screens over in-memory fixture data with zero network calls:
/// `SCREENSHOT_CUSTOM_ENDPOINT_SHOT` selects the screen:
/// - `providers`: Model Providers for This iPhone with `Custom Endpoints` + `Add Endpoint`.
/// - `form`: Endpoint editor filled for `https://mac-studio.example.ts.net:8444/v1`.
/// - `refusal`: Endpoint editor refusing `http://192.168.1.20:8444/v1`.
/// - `model-picker`: Model Picker with custom endpoint models and `"Your network: mac-studio.example.ts.net"`.
/// - `consent`: AI sharing consent sheet for the custom endpoint on This iPhone.
///
/// Combine with `SCREENSHOT_COLOR_SCHEME=light|dark`.
@MainActor
final class CustomEndpointScreenshotPreviewController: PreviewRootController {
    private var connectionHold: ServerConnection?
    private let shouldPresentConsent: Bool
    private var presentedConsent = false

    init(root _: AppRootEnvironment) {
        let env = ProcessInfo.processInfo.environment
        let shot = env["SCREENSHOT_CUSTOM_ENDPOINT_SHOT"] ?? "providers"
        let scheme = env["SCREENSHOT_COLOR_SCHEME"] ?? "dark"

        ScreenshotVolatileDefaults.applyThemeScheme(scheme)
        ScreenshotVolatileDefaults.apply(["RecentModelIDs": [String]()])

        let themeStore = ThemeStore()
        let (server, client) = CustomEndpointPreviewFixture.makeDeviceServerAndClient()
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        coordinator.serverStore.replaceServersForPreview([server])
        let conn = coordinator.activatePreviewServer(server, apiClient: client, customEndpoints: true)
        conn.setSplitStreamCapabilitiesForTesting()
        conn.serverCapabilities?.customEndpoints = ServerInfo.CustomEndpointsCapability(
            version: 1,
            apis: ["openai-completions", "anthropic-messages"]
        )
        conn.chatState.cachedModels = CustomEndpointPreviewFixture.models
        conn.chatState.modelsCacheReady = true

        let previewRoot = AppRootEnvironment.preview(coordinator: coordinator, themeStore: themeStore)
        self.connectionHold = conn
        self.shouldPresentConsent = (shot == "consent")

        let content: UIViewController
        switch shot {
        case "form":
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelEndpointEditorViewController(
                    initialDraft: .init(
                        name: "Mac Studio oMLX",
                        api: .openAICompletions,
                        baseUrl: "https://mac-studio.example.ts.net:8444/v1",
                        modelIds: ["qwen4-35b-a3b", "gemma-4-26b-a4b"],
                        compatJSON: #"{"thinkingFormat":"chat-template"}"#
                    ),
                    root: previewRoot,
                    onProbe: { _ in
                        ProbeModelEndpointResponse(
                            modelIds: ["qwen4-35b-a3b", "gemma-4-26b-a4b"],
                            destination: ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
                        )
                    },
                    onSave: { _ in }
                )
            }

        case "refusal":
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelEndpointEditorViewController(
                    initialDraft: .init(
                        name: "LAN Box",
                        api: .openAICompletions,
                        baseUrl: "http://192.168.1.20:8444/v1",
                        modelIds: ["qwen4-35b-a3b"]
                    ),
                    root: previewRoot,
                    onProbe: { _ in
                        ProbeModelEndpointResponse(
                            modelIds: [],
                            destination: ModelDestination(kind: .cloud, name: "192.168.1.20")
                        )
                    },
                    onSave: { _ in }
                )
            }

        case "model-picker":
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelPickerViewController(
                    currentModel: "mac-studio-omlx/qwen4-35b-a3b",
                    chatState: conn.chatState,
                    apiClient: client,
                    onSelect: { _ in },
                    onSetDefault: { _ in }
                )
            }

        default:
            content = PreviewHost.screenStack(root: previewRoot) {
                ModelProvidersViewController(target: .init(serverId: server.id), root: previewRoot)
            }
        }

        super.init(root: previewRoot, themeStore: themeStore, content: content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard shouldPresentConsent, !presentedConsent else { return }
        presentedConsent = true
        let recipient = AISharingConsent.Recipient(
            kind: .modelProvider,
            id: "mac-studio-omlx",
            name: "Mac Studio oMLX",
            destination: AISharingConsent.Destination(
                kind: "network",
                name: "mac-studio.example.ts.net"
            )
        )
        Task { [weak self] in
            guard let self else { return }
            _ = await AISharingConsentSheetViewController.ask(
                about: recipient,
                host: .device(name: "This iPhone"),
                from: self
            )
        }
    }
}

private enum CustomEndpointPreviewFixture {
    static let networkDestination = ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
    static let anthropicDestination = ModelDestination(kind: .cloud, name: "Anthropic")
    static let openRouterDestination = ModelDestination(kind: .cloud, name: "OpenRouter", forwardsTo: .modelHost)

    static let endpoint = ModelEndpoint(
        id: "mac-studio-omlx",
        name: "Mac Studio oMLX",
        api: .openAICompletions,
        baseUrl: "https://mac-studio.example.ts.net:8444/v1",
        models: [
            ModelEndpointModel(id: "qwen4-35b-a3b", name: "Qwen4 35B A3B", contextWindow: 131_072, reasoning: true),
            ModelEndpointModel(id: "gemma-4-26b-a4b", name: "Gemma 4 26B A4B", contextWindow: 131_072, reasoning: true),
        ],
        hasApiKey: false,
        destination: networkDestination
    )

    static let providers: [ProviderAuthProviderStatus] = [
        ProviderAuthProviderStatus(
            id: "anthropic",
            name: "Anthropic",
            supportsApiKey: true,
            oauth: nil,
            authenticated: true,
            credentialType: .apiKey,
            expiresAt: nil,
            maskedKey: "sk-ant-…9f2a",
            destination: anthropicDestination
        ),
        ProviderAuthProviderStatus(
            id: "openrouter",
            name: "OpenRouter",
            supportsApiKey: true,
            oauth: nil,
            authenticated: false,
            credentialType: nil,
            expiresAt: nil,
            maskedKey: nil,
            destination: openRouterDestination
        ),
        ProviderAuthProviderStatus(
            id: "mac-studio-omlx",
            name: "Mac Studio oMLX",
            supportsApiKey: true,
            oauth: nil,
            authenticated: true,
            credentialType: nil,
            expiresAt: nil,
            maskedKey: nil,
            destination: networkDestination
        ),
    ]

    static let models: [ModelInfo] = [
        ModelInfo(
            id: "mac-studio-omlx/qwen4-35b-a3b",
            name: "Qwen4 35B A3B",
            provider: "mac-studio-omlx",
            contextWindow: 131_072,
            thinkingLevels: [.off, .low, .medium, .high],
            isDefault: true,
            authKind: nil,
            destination: networkDestination
        ),
        ModelInfo(
            id: "mac-studio-omlx/gemma-4-26b-a4b",
            name: "Gemma 4 26B A4B",
            provider: "mac-studio-omlx",
            contextWindow: 131_072,
            thinkingLevels: [.off, .low, .medium, .high],
            isDefault: false,
            authKind: nil,
            destination: networkDestination
        ),
        ModelInfo(
            id: "anthropic/claude-sonnet-4-6",
            name: "Claude Sonnet 4.6",
            provider: "anthropic",
            contextWindow: 200_000,
            thinkingLevels: [.off, .low, .medium, .high],
            isDefault: false,
            authKind: "apiKey",
            destination: anthropicDestination
        ),
    ]

    @MainActor static func makeDeviceServerAndClient() -> (PairedServer, APIClient) {
        let server = DeviceHostIdentity.makePairedServer(name: "This iPhone", badgeIcon: .iphone)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CustomEndpointPreviewURLProtocol.self]
        let baseURL = URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)") ?? URL(fileURLWithPath: "/")
        let client = APIClient(baseURL: baseURL, token: "device-preview", configuration: config)
        return (server, client)
    }
}

private final class CustomEndpointPreviewURLProtocol: URLProtocol {
    private struct ProvidersEnvelope: Encodable {
        let providers: [ProviderAuthProviderStatus]
    }
    private struct ModelsEnvelope: Encodable {
        let models: [ModelInfo]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == DeviceHostIdentity.host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let encoder = JSONEncoder()
        let data: Data
        switch url.path {
        case "/provider-auth/status":
            data = (try? encoder.encode(ProvidersEnvelope(providers: CustomEndpointPreviewFixture.providers))) ?? Data("{}".utf8)
        case "/model-endpoints":
            data = (try? encoder.encode(ModelEndpointsListResponse(endpoints: [CustomEndpointPreviewFixture.endpoint]))) ?? Data("{}".utf8)
        case "/models":
            data = (try? encoder.encode(ModelsEnvelope(models: CustomEndpointPreviewFixture.models))) ?? Data("{}".utf8)
        case "/server/provider-quotas":
            data = (try? encoder.encode(ProviderQuotasInfo(providers: [], fetchedAt: 0))) ?? Data("{}".utf8)
        default:
            data = Data("{}".utf8)
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
