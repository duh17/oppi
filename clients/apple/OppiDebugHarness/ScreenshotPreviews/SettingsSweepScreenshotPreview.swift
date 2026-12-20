#if DEBUG
import UIKit

/// The settings-like pages outside App, Server, and Workspace Settings: the
/// real views over one fixture server, with API pages answered by
/// `SettingsSweepFixtureURLProtocol`. `SCREENSHOT_SWEEP_PAGE` picks the page:
/// `ssh-hosts`, `theme-import` (`theme-import-failed`: the themes request
/// answers 404),
/// `experiments`, `extensions`, `extensions-offline` (the catalog
/// request fails over a cached catalog), `extensions-unavailable` (the
/// request fails with nothing cached), `extensions-builtin-only`, `extension-detail`,
/// `extension-detail-builtin` (a built-in plugin the runtime needs),
/// `agents-pi`, `agent-detail-failed`, `workspace-create`, `workspace-create-configure`,
/// `model-providers` (Providers: Connected and On this Mac over fixture usage, then Add Provider),
/// `model-providers-add` (the Add Provider sheet over it), `model-providers-add-search` (Add Provider
/// with a search that matches nothing),
/// `model-providers-failed` (the status request answers 404),
/// `model-providers-vault-standard`, `model-providers-vault`, and
/// `model-providers-vault-unavailable` (Credential Vault states), `models` (the Models page over
/// `ModelJobsPreviewFixture`; its saves answer as the server does) and `models-refused` (every
/// save refused with the server's reason); `schedules-failed`
/// does the same for the schedules list. Terminal: `ssh-hosts` (the tab over two
/// saved hosts), `ssh-term-settings` (Settings › Terminal, over App Settings, so
/// Settings → Terminal is one Back away) and `ssh-term-tailnet`
/// (Settings › Terminal › Rex on Your Tailnet). Server Settings and
/// its pages: `server-settings` (`SCREENSHOT_FEATURES_OFF` turns feature switches off),
/// `paired-devices` (`paired-devices-offline`:
/// the devices request answers 404) and `about` (`about-failed`: the server info
/// request answers 404). `ssh-setup-install-ask`: Set Up a Computer after a
/// check of a Mac without Oppi, with Install & Start's shell profile question up.
/// Router modal pages (`RouterSettingsModalsUITests`): `agents`,
/// `agents-pi-file`, `agent-editor` (the Agent editor's Tools section), `agent-tools` (the Pi
/// Tools page it pushes, exact-mode fixture), and `agent-tools-defaults` (the Pi-defaults state), `schedules`, `skill-file-review`,
/// `skill-file-edit` (a server that also edits Skill files in place),
/// `pairing-approval`, `onboarding-add-server`, `onboarding-tailscale` (the
/// same onboarding over a running tailnet); `theme-import` and
/// `agents-pi` serve them too. `SCREENSHOT_SWEEP_SHOWS_WRITES=1` shows the
/// last write the fixture server received (`settingsSweep.lastWrite`);
/// `SCREENSHOT_SWEEP_WRITE_DELAY=<seconds>` holds each write's answer that long.
/// `mac-server-off`, `mac-server-on`, `mac-server-approval`, `mac-server-cli`:
/// Settings › Server on This Mac in each state.
/// WireGuard (`WireGuardPreviewFixture`, in memory): `wireguard` (Settings ›
/// WireGuard, Home used by the server), `wireguard-empty`,
/// `wireguard-add` and `wireguard-add-error` (Add Configuration over a pasted
/// configuration, usable or not), `wireguard-detail` (Home), `wireguard-root`
/// (Settings, its WireGuard row counting them), and `server-settings-wireguard`
/// (Server Settings with its WireGuard row; `-missing`: the server's
/// configuration is gone; `-empty`: there are none).
/// Choices and deletes there save to memory and to nothing else.
/// `SCREENSHOT_COLOR_SCHEME=dark|light|oled|night|custom:Paper` selects that theme.
final class SettingsSweepPreviewController: PreviewRootController {
    // The fixtures the pages read, held as long as the preview the way the
    // SwiftUI view's constants were.
    private let connection: ServerConnection
    private let server: PairedServer
    private let client: APIClient
    private let page: String
    private let showsWrites: Bool
    /// The last write, where the SwiftUI preview's bottom-leading overlay put it.
    private let writeLabel = UILabel()

    /// The start of Oppi's own Mobile Output Guide, as the server ships it.
    private static let defaultGuide = """
        You are running in Oppi: your Markdown renders in a native iPhone/iPad app.

        - Link files and folders the user may want to open (ones you made, changed or cite): [[path|label]] or [[path#L12-L18|label]]. Backticked paths, `file.ts:12` and [[file#Heading]] stay plain text.
        - Embed local images, audio, video or USDZ with ![[path]] or ![alt](path); [[path]] only links. Remote https images load on tap.
        - ```mermaid renders only flowchart/graph, sequence, class, state, ER, gantt, pie, timeline, mindmap, xychart, journey, quadrantChart, gitGraph, sankey and kanban.
        """

    /// Prompt Texts: the guide as the owner changed it, the two hints as Oppi ships them.
    private static let promptTexts: [OppiPromptText] = [
        OppiPromptText(
            name: "output-guide", path: "prompts/output-guide.md", source: .file,
            content: SettingsSweepFixtureURLProtocol.changedGuide
        ),
        OppiPromptText(
            name: "docs-hint", path: "prompts/docs-hint.md", source: .default,
            content: "Oppi's docs, for questions about Oppi itself, are in /opt/homebrew/lib/node_modules/oppi-server/dist/docs/oppi:\n- extensions.md: what Oppi loads into a session, plugins"
        ),
        OppiPromptText(
            name: "cli-hint", path: "prompts/cli-hint.md", source: .default,
            content: "Oppi CLI: `oppi session` lists, creates, inspects, messages, waits for and stops sessions. A session id can be a unique prefix (`oppi session inspect 11111111`)."
        ),
    ]

    private static let skills: [ServerSkillSummary] = [
        ServerSkillSummary(
            id: "release", name: "release", description: "Review release readiness before shipping.",
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/skills"),
            path: "/Users/preview/.pi/agent/skills/release/SKILL.md",
            state: .enabled, loadError: nil, warnings: [], editable: true
        ),
        ServerSkillSummary(
            id: "household", name: "household", description: "Chores, repairs, and the people who do them.",
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/skills"),
            path: "/Users/preview/.pi/agent/skills/household/SKILL.md",
            state: .enabled, loadError: nil, warnings: [], editable: true
        ),
        ServerSkillSummary(
            id: "school-calendar", name: "school-calendar", description: "Pickups, holidays, and permission slips.",
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/skills"),
            path: "/Users/preview/.pi/agent/skills/school-calendar/SKILL.md",
            state: .enabled, loadError: nil, warnings: [], editable: true
        ),
        ServerSkillSummary(
            id: "deep-research", name: "deep-research", description: "Source-backed, multi-step web research.",
            provenance: .init(kind: .userSettings, label: "Pi user settings"), path: nil,
            state: .disabled, loadError: nil, warnings: [], editable: false
        ),
        ServerSkillSummary(
            id: "broken", name: "release-checks", description: "Invalid frontmatter prevented this skill from loading.",
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/skills"), path: nil,
            state: .error, loadError: "Missing description in frontmatter.", warnings: [], editable: true
        ),
    ]

    private static let extensions: [ServerExtensionSummary] = [
        ServerExtensionSummary(
            id: "oppi-ask", name: "oppi-ask", description: "Ask the user structured questions.",
            kind: .builtIn, provenance: .init(kind: .builtIn, label: "Oppi built-in"), path: nil,
            state: .on, loadError: nil, warnings: [], isRemovable: false
        ),
        ServerExtensionSummary(
            id: "workflow", name: "workflow", description: "Coordinates local automation.",
            kind: .file, provenance: .init(kind: .piAgent, label: "~/.pi/agent/extensions"),
            path: "/Users/preview/.pi/agent/extensions/workflow.ts",
            state: .on, loadError: nil, warnings: [], isRemovable: true
        ),
        ServerExtensionSummary(
            id: "simplify", name: "simplify", description: "Review changed code for reuse and quality.",
            kind: .file, provenance: .init(kind: .piAgent, label: "~/.pi/agent/extensions"), path: nil,
            state: .off, loadError: nil, warnings: [], isRemovable: true
        ),
        ServerExtensionSummary(
            id: "review-helper", name: "review-helper", description: "Extension could not be loaded.",
            kind: .file, provenance: .init(kind: .userSettings, label: "Pi user settings"), path: nil,
            state: .error, loadError: "Cannot find module './review'.", warnings: [], isRemovable: true
        ),
        // Built-in plugins: one the runtime needs, and an optional one turned off that an
        // Agent may still name (a feature with a tool).
        builtInPlugin(id: "oppi-control", required: true, enabled: true, tools: ["oppi_control"]),
        builtInPlugin(id: "oppi-sql-explorer", required: false, enabled: false, tools: ["sql_query"], agentSelectable: true),
        // An Agent's own: the plugins it may name, with the tools each brings.
        ownerPlugin("notebook", description: "Keeps the household's running notes.", tools: ["notebook_todo"]),
        ownerPlugin("webtools", description: "Searches the web and reads pages.", tools: ["web_search", "web_fetch"]),
        ownerPlugin("voice", description: "Speaks out loud on this Mac.", tools: ["voice_speak", "voice_list"]),
        ownerPlugin("subagents", description: "Starts helper sessions.", tools: ["subagent"], enabled: false),
    ]

    private static func ownerPlugin(
        _ name: String,
        description: String,
        tools: [String],
        enabled: Bool = true
    ) -> ServerExtensionSummary {
        ServerExtensionSummary(
            id: "plugin-\(name)", name: name, description: description, kind: .directory,
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/plugins"),
            path: "/Users/preview/.pi/agent/plugins/\(name)", state: enabled ? .on : .off,
            loadError: nil, warnings: [], isRemovable: false, kinds: [.plugin], source: .owner,
            plugin: ServerPluginSummary(
                extensionName: name, required: false, enabled: enabled, runtimes: ["host", "sandbox"],
                tools: tools, hooks: [], sections: [], wraps: [], tasks: [], loadError: nil, kept: false
            ),
            agentSelectable: true
        )
    }

    private static func builtInPlugin(
        id: String, required: Bool, enabled: Bool, tools: [String], agentSelectable: Bool? = nil
    ) -> ServerExtensionSummary {
        ServerExtensionSummary(
            id: id, name: id, description: nil, kind: .builtIn,
            provenance: .init(kind: .builtIn, label: "Oppi"), path: nil,
            state: enabled ? .on : .off, loadError: nil, warnings: [], isRemovable: false,
            kinds: [.plugin], source: .builtIn,
            plugin: ServerPluginSummary(
                extensionName: id, required: required, enabled: enabled, runtimes: ["host"],
                tools: tools, hooks: [], sections: [], wraps: [], tasks: [], loadError: nil, kept: false
            ),
            agentSelectable: agentSelectable
        )
    }

    /// The runtime built-in's detail: what its tool and prompt sections tell the
    /// model, one section the same in every conversation and one written for each.
    private static var controlDetail: ServerExtensionDetail {
        let row = builtInPlugin(id: "oppi-control", required: true, enabled: true, tools: ["oppi_control"])
        let plugin = row.plugin.map {
            ServerPluginSummary(
                extensionName: $0.extensionName, required: true, enabled: true, runtimes: ["host", "sandbox"],
                tools: $0.tools, hooks: [], sections: ["control-guidelines", "oppi-control"], wraps: [], tasks: [],
                loadError: nil, kept: false
            )
        }
        let summary = ServerExtensionSummary(
            id: row.id, name: row.name, description: "Lets a session read and change this server's settings.",
            kind: row.kind, provenance: row.provenance,
            path: "/opt/homebrew/lib/node_modules/oppi-server/dist/plugins/control/server.js",
            state: row.state, loadError: nil, warnings: [], isRemovable: false,
            kinds: row.kinds, source: row.source, plugin: plugin
        )
        return ServerExtensionDetail(
            summary: summary,
            toolDefinitions: [ServerToolDefinition(
                name: "oppi_control",
                description: "Read or change one server setting. Each write waits for the owner's confirmation card.\nUse `get` before `set`.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "action": .object([
                            "type": .string("string"), "enum": .array([.string("get"), .string("set")]),
                            "description": .string("Read the setting, or write it."),
                        ]),
                        "key": .object(["type": .string("string"), "description": .string("The setting's key, such as `asr.sttEndpoint`.")]),
                        "value": .object(["description": .string("The new value, for `set`.")]),
                    ]),
                    "required": .array([.string("action"), .string("key")]),
                ]),
                from: .plugin
            )],
            promptSections: [
                ServerPromptSection(
                    name: "control-guidelines",
                    text: "Change server settings only when the owner asks.\n\n- Read a setting before you write it.\n- One write per confirmation card.",
                    perConversation: false
                ),
                ServerPromptSection(name: "oppi-control", perConversation: true),
            ]
        )
    }

    /// The server's merge of a capabilities patch: every sent key replaces its own, and a
    /// key sent as null goes back to the default. Nonisolated: the fixture's URL protocol
    /// answers on a loading thread, not the main actor.
    nonisolated private static func mergedCapabilities(
        _ current: AgentCapabilities?,
        _ patch: [String: Any]
    ) -> AgentCapabilities {
        var merged = current ?? AgentCapabilities()
        if let tools = patch["tools"] as? [String] {
            merged.tools = tools
        } else if patch.keys.contains("tools") {
            merged.tools = nil
        }
        if let ask = patch["ask"] as? Bool { merged.ask = ask } else if patch.keys.contains("ask") { merged.ask = nil }
        if let notify = patch["notify"] as? Bool { merged.notify = notify } else if patch.keys.contains("notify") { merged.notify = nil }
        if let subagent = patch["subagent"] as? Bool { merged.subagent = subagent } else if patch.keys.contains("subagent") { merged.subagent = nil }
        if let plugins = patch["plugins"] as? [String] {
            merged.plugins = plugins
        } else if patch.keys.contains("plugins") {
            merged.plugins = nil
        }
        if let mcp = patch["mcp"] as? [String: Any] {
            merged.mcp = mcp.compactMapValues { value in
                if let text = value as? String, text == "all" { return .all }
                if let names = value as? [String] { return .tools(names) }
                return nil
            }
        } else if patch.keys.contains("mcp") {
            merged.mcp = nil
        }
        return merged
    }

    private static func catalogExtensions(page: String) -> [ServerExtensionSummary] {
        page == "extensions-builtin-only" ? extensions.filter { $0.kind == .builtIn } : extensions
    }

    /// Providers' fixture, as a Mac server answers it: cloud providers connected with their usage and
    /// what each offers, a loopback provider and a voice service on the Mac itself, and providers still
    /// to connect for Add Provider (a few suggested).
    static let providers: [ProviderAuthProviderStatus] = {
        let oauth = ProviderAuthOAuthCapabilities(
            flowType: .oauth, supportsServerBrowserLaunch: true, supportsPhoneBrowserLaunch: true,
            supportsManualCodeInput: false, mayPromptForInput: false
        )
        func tags(_ labels: String...) -> [ProviderCapabilityTag] {
            labels.map { ProviderCapabilityTag(kind: $0.lowercased(), label: $0) }
        }
        func cloud(_ name: String) -> ModelDestination { ModelDestination(kind: .cloud, name: name) }
        func notConnected(_ id: String, _ name: String, oauth: ProviderAuthOAuthCapabilities? = nil, suggested: Bool = false) -> ProviderAuthProviderStatus {
            ProviderAuthProviderStatus(
                id: id, name: name, supportsApiKey: true, oauth: oauth, authenticated: false,
                credentialType: nil, expiresAt: nil, maskedKey: nil, destination: cloud(name),
                suggested: suggested ? true : nil
            )
        }
        return [
            ProviderAuthProviderStatus(
                id: "anthropic", name: "Anthropic", supportsApiKey: true, oauth: oauth,
                authenticated: true, credentialType: .apiKey, expiresAt: nil, maskedKey: "sk-ant-…c4f2",
                destination: cloud("Anthropic"), capabilities: tags("Chat"), suggested: true
            ),
            ProviderAuthProviderStatus(
                id: "openrouter", name: "OpenRouter", supportsApiKey: true, oauth: nil,
                authenticated: true, credentialType: .apiKey, expiresAt: nil, maskedKey: "sk-or-…8d1e",
                destination: ModelDestination(kind: .cloud, name: "OpenRouter", forwardsTo: .modelHost),
                capabilities: tags("Chat", "Image", "Voice"), suggested: true
            ),
            ProviderAuthProviderStatus(
                id: "xai", name: "xAI", supportsApiKey: true, oauth: nil,
                authenticated: true, credentialType: .apiKey, expiresAt: nil, maskedKey: "xai-…3b90",
                destination: cloud("xAI"), capabilities: tags("Chat", "Voice")
            ),
            ProviderAuthProviderStatus(
                id: "typesafe", name: "TypeSafe", supportsApiKey: true, oauth: nil,
                authenticated: true, credentialType: nil, expiresAt: nil, maskedKey: nil,
                destination: cloud("TypeSafe"),
                configuredAuth: ProviderConfiguredAuth(source: "environment", label: "TYPESAFE_API_KEY"),
                capabilities: tags("Classifier")
            ),
            ProviderAuthProviderStatus(
                id: "omlx", name: "oMLX", supportsApiKey: true, oauth: nil,
                authenticated: true, credentialType: nil, expiresAt: nil, maskedKey: nil,
                destination: ModelDestination(kind: .host, name: "This server"),
                configuredAuth: ProviderConfiguredAuth(source: "models_json", label: nil),
                endpointStatus: ProviderEndpointStatus(
                    state: "running", modelCount: 6, unlistedModelIds: nil, httpStatus: nil, checkedAt: 1_765_000_000_000
                ),
                capabilities: tags("Chat")
            ),
            // `providersEndpoint`'s own status: the page lists it once, as its endpoint.
            ProviderAuthProviderStatus(
                id: "studio-lan", name: "Studio LAN", supportsApiKey: true, oauth: nil,
                authenticated: true, credentialType: .apiKey, expiresAt: nil, maskedKey: nil,
                destination: ModelDestination(kind: .network, name: "studio.example.ts.net")
            ),
            notConnected("openai", "OpenAI", oauth: oauth, suggested: true),
            notConnected("google", "Google", suggested: true),
            notConnected("amazon-bedrock", "Amazon Bedrock"),
            notConnected("cerebras", "Cerebras"),
            notConnected("deepseek", "DeepSeek"),
            notConnected("github-copilot", "GitHub Copilot", oauth: oauth),
            notConnected("groq", "Groq"),
            notConnected("mistral", "Mistral"),
            notConnected("zai", "Z.ai"),
        ]
    }()

    /// A custom endpoint on the owner's network.
    static let providersEndpoint = ModelEndpoint(
        id: "studio-lan", name: "Studio LAN", api: .openAICompletions,
        baseUrl: "https://studio.example.ts.net:8444/v1",
        models: [ModelEndpointModel(id: "qwen4-35b-a3b"), ModelEndpointModel(id: "gemma-4-27b")],
        hasApiKey: true,
        destination: ModelDestination(kind: .network, name: "studio.example.ts.net")
    )

    /// The Mac's own voice service, as the server names it.
    static let providersLocal = ProviderLocalSection(
        title: "On this Mac",
        services: [
            ProviderLocalService(
                id: "http://127.0.0.1:7936", name: "Yuwp", state: "ready",
                serves: ["Dictation", "Read aloud", "Live Voice"], detail: nil,
                capabilities: [ProviderCapabilityTag(kind: "voice", label: "Voice")]
            ),
        ]
    )

    static var providerQuotas: ProviderQuotasInfo {
        let now = Date()
        let fetchedAt = Int(now.timeIntervalSince1970 * 1000)
        return ProviderQuotasInfo(
            providers: [
                ProviderQuota(
                    providerId: "anthropic", displayName: "Anthropic", authenticated: true,
                    planType: "Pro",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h", shortLabel: "5h", title: "5-hour window",
                            usedPercent: 62, remainingPercent: 38,
                            limitWindowSeconds: 18_000,
                            resetAt: Int(now.addingTimeInterval(3_600).timeIntervalSince1970),
                            includeWeekdayInReset: false,
                            pacing: ProviderQuota.Window.Pacing(
                                source: "server", status: "plenty", timeRemainingSeconds: 3_600,
                                supplyRatio: 1.8, targetBurnPercentPerHour: 5,
                                recentBurnPercentPerHour: 3, paceRatio: 1.8,
                                projectedExhaustionAt: nil, projectedRemainingPercent: nil
                            )
                        ),
                    ],
                    credits: nil, prepaidBalanceCents: nil, fetchedAt: fetchedAt, error: nil
                ),
            ],
            fetchedAt: fetchedAt
        )
    }

    init() {
        let environment = ProcessInfo.processInfo.environment
        ScreenshotVolatileDefaults.applyThemeScheme(environment["SCREENSHOT_COLOR_SCHEME"])
        let themeStore = ThemeStore()
        page = environment["SCREENSHOT_SWEEP_PAGE"] ?? ""
        showsWrites = environment["SCREENSHOT_SWEEP_SHOWS_WRITES"] == "1"
        SettingsSweepFixtureURLProtocol.writeDelay = environment["SCREENSHOT_SWEEP_WRITE_DELAY"].flatMap(Double.init) ?? 0

        // A reserved `.invalid` host (RFC 6761) that never resolves. Pages on the
        // installed connection still run real setup (`apiClientReady`); against a
        // reachable host, e.g. this Mac's own `oppi serve` at mac-studio.local, the
        // refused pairing fails closed and drops the fixture client. A tailnet name
        // would start the in-app Tailscale node and wait for its proxy.
        let credentials = ServerCredentials(
            host: "settings-sweep.invalid",
            port: 7749,
            token: "sk_preview",
            name: "mac-studio",
            serverFingerprint: "sha256:preview-host"
        )
        guard var server = PairedServer(from: credentials, sortOrder: 0) else {
            preconditionFailure("The sweep preview needs a server fingerprint")
        }
        // This device's pairing, so the roster marks "dev-iphone" as this device.
        server.deviceCredential = DeviceCredential(deviceId: "dev-iphone", accessToken: "preview", expiresAt: .max, refreshChallenge: nil)
        let isWireGuardPage = WireGuardPreviewFixture.covers(page)
        if isWireGuardPage { server.wireGuardProfileId = WireGuardPreviewFixture.boundProfileId(page: page) }
        self.server = server

        Self.installFixtureRoutes(page: page)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsSweepFixtureURLProtocol.self]
        let client = APIClient(
            baseURL: URL(string: "https://settings-sweep.invalid:7749") ?? URL(fileURLWithPath: "/"),
            token: "sk_preview",
            configuration: configuration
        )
        self.client = client

        let connection = ServerConnection()
        connection.setPreviewServerId(server.id)
        connection.setPreviewAPIClient(client)
        // Artwork loads through the connection's icon cache, which a preview client
        // does not install: the capture's own icon asset needs one, kept on this
        // device under the preview server's id like the app's.
        if Self.agentIconGIF != nil {
            connection.setIconAssetCacheForTesting(IconAssetCache(apiClient: client, serverId: server.id))
        }
        connection.serverResourceStore.replaceSkills(Self.skills, serverId: server.id)
        // `extensions-unavailable` has no cached catalog; its page clears the disk cache first.
        if page != "extensions-unavailable" {
            connection.serverResourceStore.replaceExtensions(
                Self.catalogExtensions(page: page),
                builtInTools: [],
                serverId: server.id
            )
        }
        connection.serverResourceStore.switchServer(to: server.id)
        self.connection = connection

        let coordinator: ConnectionCoordinator
        if isWireGuardPage {
            // Loaded from memory and saved to nothing, so choosing or deleting a
            // configuration works as in the app without touching the Keychain.
            let serverStore = ServerStore(
                loadServers: { [server] in .init(records: [server, Self.otherServer], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            serverStore.load()
            let profiles = WireGuardProfileStore(storage: .memory(WireGuardPreviewFixture.profiles(page: page)))
            profiles.load()
            coordinator = ConnectionCoordinator(serverStore: serverStore, wireGuardProfiles: profiles)
        } else {
            coordinator = ConnectionCoordinator(serverStore: ServerStore())
            coordinator.serverStore.replaceServersForPreview([server])
        }
        if ["model-providers", "model-providers-failed", "model-providers-add", "model-providers-add-search",
            "server-settings", "server-settings-warnings", "paired-devices", "paired-devices-offline", "about", "about-failed"]
            .contains(page) || VaultStatusPreviewFixture.covers(page) || ModelJobsPreviewFixture.covers(page)
            || page.hasPrefix("server-settings-wireguard") {
            // The provider and server screens wait for `apiClientReady`, so their
            // connection is a ready one whose requests the fixture answers, as
            // the Router and Metrics previews build theirs.
            let activated = coordinator.activatePreviewServer(
                server,
                apiClient: client,
                // Providers offers its custom endpoint editor in Add Provider.
                customEndpoints: page.hasPrefix("model-providers"),
                credentialVault: VaultStatusPreviewFixture.covers(page),
                modelJobs: ModelJobsPreviewFixture.covers(page)
            )
            if (VaultStatusPreviewFixture.covers(page) && page != VaultStatusPreviewFixture.unavailablePage)
                || ["model-providers", "model-providers-add", "model-providers-add-search", "server-settings"].contains(page)
                || ModelJobsPreviewFixture.covers(page) {
                // No event stream runs in the preview; a fresh catalog sync reads as online.
                activated.workspaceStore.markSyncSucceeded()
            }
        } else {
            // A page on the preview connection reads the host facilities from it.
            if let host = ConnectionCoordinator.previewHostCapability() {
                connection.setHostCapabilityForTesting(host)
            }
            coordinator.installPreviewConnection(connection, serverId: server.id)
        }

        // The app root: router modals present with these services.
        let root = AppRootEnvironment(
            coordinator: coordinator,
            navigation: SceneNavigation(),
            themeStore: themeStore,
            quickCommentTemplateStore: QuickCommentTemplateStore(templates: QuickCommentTemplate.builtInDefaults),
            composerDraftStore: ComposerDraftStore(),
            chatReaderPayloadStore: ChatReaderPayloadStore(),
            sessionRows: SessionRowDisplayStore(fixed: SessionRowDisplay())
        )

        switch page {
        case "onboarding-tailscale":
            Self.applyTailnetFixture()
        case "ssh-hosts":
            Self.seedSSHHosts()
        case "ssh-term-settings", "ssh-term-tailnet":
            Self.seedSSHHosts()
            Self.seedTailnetRex()
        case "agents":
            // Enables Schedule Recurring Run on the agent detail.
            connection.workspaceStore.workspacesByServer[server.id] = [Self.workspace]
        case "pairing-approval":
            connection.pairingApprovals.upsert(Self.pendingApproval)
        default:
            break
        }

        super.init(
            root: root,
            themeStore: themeStore,
            content: Self.makeContent(page: page, root: root, server: server, connection: connection, client: client)
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        if showsWrites { addWriteLabel() }
    }

    /// The last write the fixture server received, where the SwiftUI preview's
    /// bottom-leading overlay showed it.
    private func addWriteLabel() {
        writeLabel.font = .preferredFont(forTextStyle: .caption2)
        writeLabel.numberOfLines = 1
        writeLabel.isUserInteractionEnabled = false
        writeLabel.accessibilityIdentifier = "settingsSweep.lastWrite"
        writeLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(writeLabel)
        NSLayoutConstraint.activate([
            writeLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 4),
            writeLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -4),
            writeLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
        ])
        observeWrites()
    }

    /// The write record is shared process state (`SettingsSweepWrites`), so the
    /// label follows it the way the SwiftUI overlay's `@State` did.
    private func observeWrites() {
        withObservationTracking {
            writeLabel.text = SettingsSweepWrites.shared.lastWrite
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeWrites() }
        }
    }

    /// The page's screen: the real surfaces over the fixture server, each at the
    /// root of a router navigation controller the way the shell hosts one.
    private static func makeContent(
        page: String,
        root: AppRootEnvironment,
        server: PairedServer,
        connection: ServerConnection,
        client: APIClient
    ) -> UIViewController {
        func stack(_ screen: @escaping () -> UIViewController) -> RouterNavigationController {
            PreviewHost.screenStack(root: root, screen: screen)
        }
        /// The release Skill's SKILL.md, the route's screen at the stack root.
        func skillFilePage() -> UIViewController {
            stack {
                ServerSkillFileViewController(
                    target: .init(serverId: server.id, resourceId: "release", path: "SKILL.md"),
                    root: root,
                    connection: connection
                )
            }
        }

        switch page {
        case "workspace-create":
            return stack { WorkspaceCreateViewController(root: root, server: server) }
        case "workspace-create-configure":
            return stack {
                WorkspaceCreateViewController(
                    root: root,
                    server: server,
                    prefillName: "oppi",
                    prefillPath: "~/workspace/oppi"
                )
            }
        case "onboarding-add-server", "onboarding-tailscale":
            // The simulator has no camera; show Scan QR Code as a phone would.
            return OnboardingViewController(root: root, mode: .addServer, canScan: true)
        case "pairing-approval":
            return stack { PairingApprovalPreviewScreen(root: root) }
        // Shell routes the router hosts directly: search lives in its bar.
        case "extensions", "extensions-offline", "extensions-builtin-only":
            return stack { ServerExtensionsViewController(root: root) }
        case "extensions-unavailable":
            // The disk cache outlives launches: an earlier page's saved catalog
            // would show, so the screen mounts once it is replaced by an empty one.
            return PreviewLoadingController(
                prepare: {
                    await TimelineCache.shared.saveServerResourceCatalog(
                        ServerResourceCatalogSnapshot(
                            skills: [], extensions: [], builtInTools: [], savedAt: Date(),
                            skillsLoaded: false, extensionsLoaded: false, skillsSavedAt: nil, extensionsSavedAt: nil
                        ),
                        serverId: server.id
                    )
                },
                content: { stack { ServerExtensionsViewController(root: root) } }
            )
        case "model-providers", "model-providers-failed":
            // The status request answers 404 (`-failed`).
            return stack { ModelProvidersViewController(target: .init(serverId: server.id), root: root) }
        case "model-providers-add":
            // Add Provider over the page, once its providers loaded.
            return ModelProvidersModalPreviewHost(
                base: ModelProvidersViewController(target: .init(serverId: server.id), root: root),
                root: root
            ) { page in page.presentAddProvider() }
        case "model-providers-add-search":
            // Add Provider with a search that matches no provider.
            return ModelProvidersModalPreviewHost(
                base: ModelProvidersViewController(target: .init(serverId: server.id), root: root),
                root: root
            ) { page in
                page.presentAddProvider()
                let sheet = (page.presentedViewController as? UINavigationController)?.topViewController
                (sheet as? ModelProviderAddViewController)?.searchForPreview("zzz")
            }
        case let modelsPage where ModelJobsPreviewFixture.covers(modelsPage):
            return stack { ModelsViewController(target: .init(serverId: server.id), root: root) }
        case let vaultPage where VaultStatusPreviewFixture.covers(vaultPage):
            return VaultStatusPreviewFixture.makeController(
                page: vaultPage,
                root: root,
                server: server,
                client: client
            )
        case "server-settings", "server-settings-warnings", "server-settings-wireguard", "server-settings-wireguard-missing", "server-settings-wireguard-empty":
            return stack { ServerSettingsViewController(server: server, root: root) }
        case "wireguard-root":
            return stack { SettingsRootViewController(root: root) }
        case "wireguard", "wireguard-empty":
            return stack { WireGuardSettingsViewController(coordinator: root.coordinator, canScan: true) }
        case "wireguard-add", "wireguard-add-error":
            return stack {
                WireGuardAddViewController(
                    store: root.coordinator.wireGuardProfiles,
                    text: WireGuardPreviewFixture.pastedText(page: page)
                )
            }
        case "wireguard-detail":
            return stack { WireGuardProfileViewController(profileId: WireGuardPreviewFixture.homeId, coordinator: root.coordinator) }
        case "wireguard-full-tunnel-prompt":
            return WireGuardFullTunnelPromptPreviewController(root: root)
        case "prompt-texts":
            // Oppi's prompt texts: the guide as the owner changed it, the hints as Oppi ships them.
            // The reader's pencil needs the server's `oppiFileEditing` capability first.
            return PreviewLoadingController(
                prepare: { _ = try? await client.serverInfo() },
                content: { stack { OppiPromptTextsViewController(root: root, connection: connection) } }
            )
        case "paired-devices", "paired-devices-offline":
            // `-offline`: the devices request answers 404, so the page says why once.
            return stack {
                ServerPairedDevicesViewController(
                    model: ServerSettingsModel(coordinator: root.coordinator, serverId: server.id),
                    server: server,
                    root: root
                )
            }
        case "about", "about-failed":
            // `-failed`: the server info request answers 404, so the page says so.
            return stack {
                ServerAboutViewController(
                    model: ServerSettingsModel(coordinator: root.coordinator, serverId: server.id),
                    server: server,
                    root: root
                )
            }
        case "agent-detail-failed":
            return stack {
                AgentDetailViewController(root: root, agentId: Self.agent.id) { _ in }
            }
        case "ssh-hosts":
            return stack { SSHTerminalHostListViewController() }
        case "experiments":
            // Settings → Experiments: Live Voice's own switch and the two declared
            // ones (Rex, Herdr), all off unless the launch turns one on.
            return stack { SettingsExperimentsViewController(root: root) }
        case "ssh-term-settings":
            // Settings › Terminal: the same two hosts, and the Bottom Bar's summary.
            // App Settings sits beneath it, which is the route that pushes it, so one
            // launch walks Settings → Terminal as well as showing the page.
            let settings = SSHTerminalSettingsViewController(reach: { .none })
            settings.traitOverrides.appRootEnvironment = root
            let navigation = stack { SettingsRootViewController(root: root) }
            navigation.pushViewController(settings, animated: false)
            return navigation
        case "ssh-term-tailnet":
            return stack {
                SSHTerminalRexTailnetSettingsViewController(reach: { .systemOnly })
            }
        case "ssh-setup-install-ask":
            return stack {
                SSHPreflightViewController(
                    coordinator: root.coordinator,
                    previewReport: Self.macWithoutOppi,
                    host: "mac-mini.tail1234.ts.net",
                    asksToInstall: true
                )
            }
        case "theme-import", "theme-import-failed":
            // `-failed`: the themes request answers 404, so the list shows its
            // failed row.
            return stack { ThemeImportViewController(root: root) }
        case "schedules", "schedules-failed":
            // `-failed`: the schedules request answers 404.
            return stack { SchedulesViewController(root: root) }
        case "agents":
            return stack { AgentListViewController(root: root) }
        case "agent-editor", "agent-tools", "agent-tools-defaults":
            // The Agent editor's Tools section, and the Pi Tools page it pushes: the same page as
            // Pi's own, filled from the fixture Agent and the server's tool catalog.
            let fixtureAgent = page == "agent-tools-defaults" ? Self.agent : Self.nanny
            let draft = AgentNativeEditDraft(
                agent: fixtureAgent,
                connection: connection,
                serverName: root.windowServerName
            )
            draft.builtInTools = Self.piBuiltInTools
            draft.optionalTools = Self.piOptionalTools
            if page == "agent-tools" || page == "agent-tools-defaults" {
                return stack {
                    AgentToolSelectionViewController(
                        selection: .agent(draft, serverName: root.windowServerName)
                    )
                }
            }
            return stack {
                AgentNativeEditViewController(
                    agent: fixtureAgent,
                    apiClient: client,
                    connection: connection,
                    serverName: root.windowServerName,
                    onSaved: { _ in }
                )
            }
        case "agents-pi", "agents-pi-file":
            // Pi's prompt reader needs the server's `piFileEditing` capability
            // before its pencil can appear.
            return PreviewLoadingController(
                prepare: { _ = try? await client.serverInfo() },
                content: { stack { PiAgentDetailViewController(root: root) } }
            )
        case "extension-detail", "extension-detail-builtin":
            return stack {
                ServerExtensionDetailViewController(
                    target: .init(
                        serverId: server.id, kind: .extension,
                        resourceId: page == "extension-detail" ? "workflow" : "oppi-control"
                    ),
                    root: root,
                    connection: connection
                )
            }
        case "skill-file-review":
            return skillFilePage()
        case "skill-file-edit":
            // The editor needs the server's file-editing capability first.
            return PreviewLoadingController(
                prepare: { _ = try? await client.serverInfo() },
                content: { skillFilePage() }
            )
        case "mac-server-off", "mac-server-on", "mac-server-approval", "mac-server-cli":
            // Settings › Server on This Mac over a login item in each state macOS reports.
            let status: LoginAgentStatus = switch page {
            case "mac-server-on", "mac-server-cli": .enabled
            case "mac-server-approval": .requiresApproval
            default: .notRegistered
            }
            let agent = BundledServerAgent(
                registration: PreviewLoginAgent(status: status),
                cliInstalled: { page == "mac-server-cli" }
            )
            return stack { MacServerSettingsViewController(agent: agent) }
        case "voice-cohere-none",
             "voice-cohere-downloading",
             "voice-cohere-preparing",
             "voice-cohere-ready",
             "voice-cohere-error",
             "voice-cohere-unsupported",
             "voice-cohere-apple",
             "voice-cohere-server",
             "voice-cohere-server-nodictation",
             "voice-cohere-root":
            return stack {
                Self.makeVoiceCoherePreview(page: page, root: root, connection: connection)
            }
        default:
            return PreviewHost.unknownScreen("Unknown SCREENSHOT_SWEEP_PAGE \(page)")
        }
    }

    private static func makeVoiceCoherePreview(
        page: String,
        root: AppRootEnvironment,
        connection: ServerConnection
    ) -> UIViewController {
        // The server's Dictation Dictionary page, as a real server lists it on the voice topic.
        let dictionary = PluginScreenSidebarEntry(
            id: "dictionary", title: "Dictation Dictionary", icon: "character.book.closed",
            order: 0, scopes: ["server"], settings: .init(topic: "voice"), at: "settings"
        )
        connection.setSplitStreamCapabilitiesForTesting(
            dictationStream: page != "voice-cohere-server-nodictation",
            pluginSidebar: [dictionary]
        )
        let mode: AppPreferenceStore.Voice.EngineMode = page.hasPrefix("voice-cohere-server") ? .remote : .onDevice
        let model: AppPreferenceStore.Voice.OnDeviceModel = switch page {
        case "voice-cohere-unsupported", "voice-cohere-apple": .apple
        default: .cohereNano
        }
        ScreenshotVolatileDefaults.apply([
            AppPreferenceStore.Voice.engineModeKey: mode.rawValue,
            AppPreferenceStore.Voice.onDeviceModelKey: model.rawValue,
            AppPreferenceStore.Voice.replyModeKey: AppPreferenceStore.Voice.ReplyMode.manual.rawValue,
            AppPreferenceStore.Appearance.dictationIndicatorStyleKey: DictationIndicatorStyle.ring.rawValue,
        ])
        let storeState: CohereModelStore.State = switch page {
        case "voice-cohere-downloading":
            .downloading(
                progress: 0.34,
                downloadedBytes: 312_000_000,
                totalBytes: CohereModelCatalog.nano.totalDownloadBytes
            )
        case "voice-cohere-preparing":
            .converting(progress: 0.64)
        case "voice-cohere-ready", "voice-cohere-apple", "voice-cohere-server", "voice-cohere-server-nodictation",
             "voice-cohere-root":
            .ready(bytes: CohereModelCatalog.nano.expectedConvertedBytes)
        case "voice-cohere-error":
            .failed(
                reason: "Download stopped. Check your connection. 312 MB kept.",
                resumable: true,
                keptBytes: 312_000_000
            )
        case "voice-cohere-unsupported":
            .unsupported(reason: CohereModelStore.unsupportedReasonText)
        default:
            .notDownloaded
        }
        let store = CohereModelStore.preview(state: storeState)
        if page == "voice-cohere-root" {
            return SettingsRootViewController(root: root, cohereModels: store)
        }
        return SettingsVoiceViewController(root: root, modelStore: store, showsCohere: true)
    }

    /// A login item that stays in the state the page asked for.
    private struct PreviewLoginAgent: LoginAgentRegistration {
        let status: LoginAgentStatus
        func register() throws {}
        func unregister() throws {}
    }

    // MARK: - Fixtures

    /// A second paired server, which uses no WireGuard configuration.
    private static let otherServer: PairedServer = {
        let credentials = ServerCredentials(
            host: "settings-sweep-mini.invalid",
            port: 7749,
            token: "sk_preview",
            name: "mac-mini",
            serverFingerprint: "sha256:preview-mini"
        )
        guard let server = PairedServer(from: credentials, sortOrder: 1) else {
            preconditionFailure("The sweep preview needs a server fingerprint")
        }
        return server
    }()

    private static let tailnetPeers: [TailnetPeer] = [
        TailnetPeer(id: "n-mac-studio", hostName: "mac-studio", dnsName: "mac-studio.tail1234.ts.net", os: "macOS", tailscaleIPs: ["100.64.1.2"], isOnline: true),
        TailnetPeer(id: "n-mac-mini", hostName: "mac-mini", dnsName: "mac-mini.tail1234.ts.net", os: "macOS", tailscaleIPs: ["100.64.1.4"], isOnline: true),
        TailnetPeer(id: "n-nas", hostName: "nas", dnsName: "nas.tail1234.ts.net", os: "linux", tailscaleIPs: ["100.64.1.5"], isOnline: true),
        TailnetPeer(id: "n-devbox", hostName: "devbox", dnsName: "devbox.tail1234.ts.net", os: "linux", tailscaleIPs: ["100.64.1.6"], isOnline: true),
    ]

    private static func applyTailnetFixture() {
        TailnetNodeController.shared.applyPreviewSnapshot(
            TailnetStatusSnapshot(
                backendState: .running,
                authURL: nil,
                selfDNSName: "oppi-ios.tail1234.ts.net",
                tailnetName: "alex@example.com",
                peers: tailnetPeers
            )
        )
    }

    private static func seedSSHHosts() {
        // Argument-domain values only: no persistent defaults and no Keychain are written.
        let catalog = SSHTerminalCatalog(profiles: [
            SSHTerminalProfile(host: "mac-studio.tail1234.ts.net", username: "alex", startupCommand: "herdr"),
            SSHTerminalProfile(host: "devbox.invalid", port: 2222, username: "dev", authentication: .deviceKey),
        ])
        var values: [String: Any] = [:]
        values[SSHTerminalProfileStore.catalogKey] = try? JSONEncoder().encode(catalog)
        ScreenshotVolatileDefaults.apply(values)
    }

    /// One Rex added by its Tailscale name, in the argument domain: a capture
    /// shows it and nothing is saved for the next launch.
    private static func seedTailnetRex() {
        guard let host = RexTailnetHost(address: "rex.tail1234.ts.net"),
              let data = try? JSONEncoder().encode([host]) else { return }
        ScreenshotVolatileDefaults.apply([RexDirectStore.tailnetHostsKey: data])
    }

    /// A Mac before Oppi is installed, whose installer would add a PATH line to `~/.zprofile`.
    private static var macWithoutOppi: SSHPreflightReport {
        var report = SSHPreflightReport(
            user: "alex", kernel: "Darwin", release: "25.1.0", arch: "arm64", macOSVersion: "26.1",
            osRelease: nil, nodePath: "/opt/homebrew/bin/node", nodeVersion: "v22.19.0", oppiNodeVersion: nil,
            gitPath: "/usr/bin/git", oppiPath: nil, tailscalePath: "/opt/homebrew/bin/tailscale",
            oppiStatus: nil, oppiAnswers: false, hasCommandLineTools: true
        )
        report.profileEdit = SSHProfileEdit(profile: "~/.zprofile", path: "~/.local/bin")
        return report
    }

    private static let workspace = Workspace(
        id: "preview-ws", name: "oppi-dev", createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1)
    )

    private static let pendingApproval = PendingPairingApproval(
        id: "pa-preview", deviceName: "Alex's iPad", method: "invite", source: nil,
        requestedAt: Int64(Date().timeIntervalSince1970 * 1_000),
        expiresAt: Int64(Date().addingTimeInterval(600).timeIntervalSince1970 * 1_000),
        keyThumbprint: "thumb"
    )

    /// The Agents capture's icon: an animated GIF read from the path
    /// `SCREENSHOT_AGENT_ICON_GIF` names on this Mac, so a capture shows a real
    /// animated icon without a server holding one. Without it the Agent keeps its
    /// default icon. The id is one `IconChoice` accepts (`ia_` and 43 URL-safe
    /// characters); any other string decodes as the default icon.
    /// `SCREENSHOT_AGENT_ICON_OFFLINE=1` fails the icon's own route, so a second
    /// launch shows what this device drew on its own: the icon it kept, or the
    /// fallback symbol when it kept nothing.
    private static let agentIconAssetId = "ia_" + String(repeating: "b", count: 43)
    private static let agentIconGIF: Data? = ProcessInfo.processInfo.environment["SCREENSHOT_AGENT_ICON_GIF"]
        .flatMap { FileManager.default.contents(atPath: $0) }
    private static let agentIconFetchFails =
        ProcessInfo.processInfo.environment["SCREENSHOT_AGENT_ICON_OFFLINE"] == "1"
    private static let agentIcon: IconChoice = agentIconGIF == nil
        ? .defaultValue
        : .image(assetId: agentIconAssetId)

    private static let agent = StoredAgentDefinition(
        id: "agent-design", name: "Design Reviewer", icon: agentIcon, description: "Reviews UI changes.",
        status: .active, version: 2,
        definition: AgentDefinition(
            name: "Design Reviewer",
            // The page draws the definition's icon; the summary carries the same one.
            icon: agentIcon,
            instructions: AgentInstructions(text: "Review the change against the HIG.")
        ),
        createdAt: Date().addingTimeInterval(-12 * 86_400), updatedAt: Date().addingTimeInterval(-20 * 60), archivedAt: nil
    )

    /// A realistic restricted Agent: one MCP server narrowed to the tools it needs,
    /// another it may use whole, two Skills, and no notification.
    private static let nanny = StoredAgentDefinition(
        id: "agent-nanny", name: "Nanny", icon: .emoji("🧸"), description: "Household chores and the family calendar.",
        status: .active, version: 4,
        definition: AgentDefinition(
            name: "Nanny",
            icon: .emoji("🧸"),
            instructions: AgentInstructions(text: "Keep the household running: chores, school, and repairs."),
            capabilities: AgentCapabilities(
                tools: ["read", "bash"],
                ask: true, notify: false, subagent: false,
                plugins: ["notebook"],
                mcp: [
                    "gmail": .tools([
                        "search_emails", "read_email", "list_threads", "read_thread", "list_labels",
                        "create_draft", "list_attachments",
                    ]),
                    "coros": .all,
                ]
            ),
            context: AgentContext(skills: ["household", "school-calendar"], sessionHistory: false),
            sessionDefaults: AgentSessionDefaults(model: "anthropic/claude-sonnet-5", thinkingLevel: .medium)
        ),
        createdAt: Date().addingTimeInterval(-30 * 86_400), updatedAt: Date().addingTimeInterval(-4 * 3_600), archivedAt: nil
    )

    /// A third Agent whose icon is a symbol, so this page shows the kinds an
    /// icon can be beside Pi's mark: an image (Design Reviewer), a symbol (this
    /// one), and an emoji (Nanny). Its detail is read-only over the fixture.
    private static let triager = StoredAgentDefinition(
        id: "agent-triager", name: "Night Triager", icon: .symbol("moon.stars.fill", effect: .pulse),
        description: "Sorts the night shift's findings into a backlog.", status: .active, version: 1,
        definition: AgentDefinition(
            name: "Night Triager",
            icon: .symbol("moon.stars.fill", effect: .pulse),
            instructions: AgentInstructions(text: "Rank the night shift's findings and open the ones worth doing.")
        ),
        createdAt: Date().addingTimeInterval(-5 * 86_400), updatedAt: Date().addingTimeInterval(-2 * 3_600), archivedAt: nil
    )

    /// Pi's built-in tools as the server lists them: the four Pi starts a session with are on.
    private static let piBuiltInTools: [ServerToolSummary] = [
        ServerToolSummary(name: "read", description: "Read a file", defaultEnabled: true),
        ServerToolSummary(name: "bash", description: "Run a shell command", defaultEnabled: true),
        ServerToolSummary(name: "edit", description: "Edit a file", defaultEnabled: true),
        ServerToolSummary(name: "write", description: "Write a file", defaultEnabled: true),
        ServerToolSummary(name: "grep", description: "Search file contents", defaultEnabled: false),
        ServerToolSummary(name: "find", description: "Find files by name", defaultEnabled: false),
        ServerToolSummary(name: "ls", description: "List a folder", defaultEnabled: false),
    ]
    private static let piOptionalTools: [ServerToolSummary] = [
        ServerToolSummary(name: "codemode", description: "Batch tool calls in one script", defaultEnabled: false),
        ServerToolSummary(name: "tool_search", description: "Load a deferred tool", defaultEnabled: false),
    ]

    /// The global MCP servers an Agent may name, one narrowed by the fixture Agent.
    private static let mcpScope = McpScopeSnapshot(
        id: "global", title: "Global", kind: "global", projectTrust: nil,
        servers: [
            mcpServer("gmail", tools: [
                "search_emails", "read_email", "list_labels", "create_draft", "send_email",
                "archive_email", "trash_email", "mark_spam", "list_threads", "read_thread",
                "list_attachments", "download_attachment",
            ]),
            mcpServer("coros", tools: ["listWorkouts", "getWorkout", "getSleep", "getDailyMetrics"]),
            mcpServer("xcode", tools: ["build", "test", "open"]),
            mcpServer("strava", tools: ["list_activities", "get_activity"], enabled: false),
        ],
        inherited: nil,
        errors: []
    )

    private static func mcpServer(
        _ name: String,
        tools: [String],
        enabled: Bool = true
    ) -> McpServerSummary {
        McpServerSummary(
            name: name, transport: "stdio", config: McpServerConfig(command: name), enabled: enabled,
            exposure: .codemode, state: "connected", tools: tools, toolExposure: nil, error: nil,
            supportsOAuth: false
        )
    }

    private static let schedule = AgentSchedule(
        id: "schedule-nightly", name: "Nightly digest", status: .active,
        trigger: .every(intervalMs: 3_600_000, timeZone: "America/Los_Angeles"),
        action: .newSession(
            workspaceId: "preview-ws", prompt: "Summarize yesterday's sessions.", agentId: nil,
            model: nil, thinkingLevel: nil, worktreeId: nil, name: nil
        ),
        version: 0,
        createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), archivedAt: nil
    )

    private static func installFixtureRoutes(page: String) {
        let encoder = JSONEncoder()
        func json(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data() }

        struct Themes: Encodable { let themes: [RemoteThemeSummary] }
        struct Models: Encodable { let models: [ModelInfo] }
        struct Agents: Encodable { let agents: [AgentDefinitionSummary] }
        struct AgentBody: Encodable { let agent: StoredAgentDefinition }
        struct Schedules: Encodable { let schedules: [AgentScheduleSummary] }
        struct ScheduleBody: Encodable { let schedule: AgentSchedule }
        struct ScheduleSummaryBody: Encodable { let schedule: AgentScheduleSummary }

        let agentSummary = AgentDefinitionSummary(
            id: agent.id, name: agent.name, icon: agent.icon, description: agent.description,
            status: agent.status, version: agent.version, createdAt: agent.createdAt,
            updatedAt: agent.updatedAt, archivedAt: nil
        )
        let nannySummary = AgentDefinitionSummary(
            id: nanny.id, name: nanny.name, icon: nanny.icon, description: nanny.description,
            status: nanny.status, version: nanny.version, createdAt: nanny.createdAt,
            updatedAt: nanny.updatedAt, archivedAt: nil
        )
        let triagerSummary = AgentDefinitionSummary(
            id: triager.id, name: triager.name, icon: triager.icon, description: triager.description,
            status: triager.status, version: triager.version, createdAt: triager.createdAt,
            updatedAt: triager.updatedAt, archivedAt: nil
        )
        let scheduleSummary = AgentScheduleSummary(
            id: schedule.id, name: schedule.name, status: .active, trigger: schedule.trigger,
            action: AgentScheduleActionSummary(
                type: .newSession, workspaceId: "preview-ws", sessionId: nil, agentId: nil, promptChars: 31
            ),
            version: schedule.version,
            createdAt: schedule.createdAt, updatedAt: schedule.updatedAt, archivedAt: nil
        )
        let systemPrompt = page == "agents-pi-file"
            ? PiSystemPromptSnapshot(
                source: .file, path: "~/.pi/agent/SYSTEM.md",
                resolvedPath: "/Users/preview/.pi/agent/SYSTEM.md", content: "# System\n\nYou are a coding agent."
            )
            : PiSystemPromptSnapshot(
                source: .default, path: "~/.pi/agent/SYSTEM.md", resolvedPath: nil, content: "You are a coding agent."
            )
        // `agents-pi` is the Pi page before SYSTEM.md exists: its reader still has
        // the pencil, and the editor behind it opens on that default prompt.
        SettingsSweepFixtureURLProtocol.piSystemPromptIsAbsent = page == "agents-pi"

        SettingsSweepFixtureURLProtocol.routeStatusCodes = [:]
        SettingsSweepFixtureURLProtocol.routes = [
            "/themes": json(Themes(themes: [
                RemoteThemeSummary(name: "Solarized Night", filename: "solarized-night", colorScheme: "dark"),
                RemoteThemeSummary(name: "Paper", filename: "paper", colorScheme: "light"),
                RemoteThemeSummary(name: "Gruvbox", filename: "gruvbox", colorScheme: "dark"),
            ])),
            "/models": json(Models(models: [
                ModelInfo(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", provider: "anthropic", contextWindow: 200_000),
                ModelInfo(id: "claude-haiku-5", name: "Claude Haiku 5", provider: "anthropic", contextWindow: 200_000),
                ModelInfo(id: "gpt-5-mini", name: "GPT-5 mini", provider: "openai", contextWindow: 400_000),
            ])),
            "/server/metrics/settings": Data(#"{"enabled":true,"revision":3}"#.utf8),
            "/server/durable-sessions/settings": Data(#"{"enabled":true,"revision":1}"#.utf8),
            "/server/mobile-output-guide": Data(#"{"enabled":true,"revision":3}"#.utf8),
            "/server/oppi-docs-prompt": Data(#"{"enabled":true,"revision":1}"#.utf8),
            "/server/oppi-cli-prompt": Data(#"{"enabled":false,"revision":2}"#.utf8),
            "/server/prompt-texts": json(OppiPromptTexts(texts: Self.promptTexts)),
            "DELETE /server/prompt-texts/output-guide": json(OppiPromptText(
                name: "output-guide", path: "prompts/output-guide.md", source: .default,
                content: Self.defaultGuide
            )),
            // Server Settings' pages: the server's facts, its providers and its
            // devices. `paired-devices-offline` and `about-failed` drop one.
            "/auth/devices": Data(#"{"devices":[{"id":"dev-iphone","name":"Alex's iPhone","scope":"device","createdAt":1770000000000,"lastUsedAt":1770000900000,"revokedAt":null,"keyEnrolled":true},{"id":"dev-ipad","name":"Alex's iPad","scope":"device","createdAt":1769000000000,"lastUsedAt":1769900000000,"revokedAt":null,"keyEnrolled":true}]}"#.utf8),
            // Model Providers: the statuses and the usage the page loads.
            "/provider-auth/status": json(ProviderAuthStatusResponse(providers: providers, local: providersLocal)),
            "/server/provider-quotas": json(providerQuotas),
            "/model-endpoints": json(ModelEndpointsListResponse(endpoints: [providersEndpoint])),
            "/server/resources/pi/system-prompt": json(systemPrompt),
            "/server/resources/pi/default-tools": json(PiDefaultToolsSnapshot(defaultTools: ["+codemode"])),
            "/server/resources/extensions": json(ServerExtensionCatalog(
                extensions: catalogExtensions(page: page),
                builtInTools: Self.piBuiltInTools,
                optionalTools: Self.piOptionalTools
            )),
            // A Skill file is a host read; the fixture answers every one.
            "/files/current": Data("# Release\n\nReview release readiness.".utf8),
            // `skill-file-edit`: the server edits Skill files, read through the Skill.
            "/server/info": Data(#"{"name":"mac-studio","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"mac-studio","nodeVersion":"22","piVersion":"1","configVersion":1,"capabilities":{"currentFiles":{"version":1},"agentCapabilities":{"version":2},"workspaceFileEditing":{"version":1,"maxBytes":1048576},"skillFileEditing":{"version":1,"maxBytes":1048576},"piFileEditing":{"version":1,"maxBytes":1048576},"oppiFileEditing":{"version":1,"maxBytes":1048576},"modelJobs":{"version":1}},"stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":1,"modelCount":0}}"#.utf8),
            "PUT /files/current": Data(#"{"etag":"\"sha256-\#(String(repeating: "b", count: 64))\"","size":1,"mtimeMs":1}"#.utf8),
            "/server/resources/skills": json(ServerSkillsCatalog(skills: skills)),
            "PUT /server/resources/skills/release/enabled": json({ () -> ServerSkillSummary in
                let release = skills[0]
                return ServerSkillSummary(
                    id: release.id, name: release.name, description: release.description,
                    provenance: release.provenance, path: release.path,
                    state: .disabled, loadError: nil, warnings: [], editable: release.editable
                )
            }()),
            "/server/resources/skills/release": json(ServerSkillDetail(
                summary: skills[0],
                skillMarkdown: "# Release\n\nReview release readiness.",
                files: ["SKILL.md", "scripts/check.sh", "references/checklist.md"]
            )),
            "/server/resources/extensions/workflow": json(ServerExtensionDetail(
                summary: extensions[1],
                contributedTools: ["workflow_run", "workflow_status"],
                contributedCommands: ["/workflow"]
            )),
            "/server/resources/extensions/oppi-control": json(controlDetail),
            "/agents": json(Agents(agents: [agentSummary, nannySummary, triagerSummary])),
            "/mcp/scopes/global/servers": json(McpServersResponse(scope: mcpScope, activeSignIn: nil)),
            "/icon-assets/\(agentIconAssetId)": agentIconFetchFails ? Data() : agentIconGIF ?? Data(),
            "/schedules/\(schedule.id)/runs": Data(#"{"runs":[]}"#.utf8),
        ]
        // A record's reads and writes answer from one state, so a save is what
        // the next read shows: the editor's version, the reader's definition, and
        // the detail behind it all follow. The saved Agent keeps the fox the icon
        // capture looks for.
        final class Records: @unchecked Sendable {
            var agent: StoredAgentDefinition
            var nanny: StoredAgentDefinition
            var triager: StoredAgentDefinition
            var schedule: AgentSchedule

            init(agent: StoredAgentDefinition, nanny: StoredAgentDefinition, triager: StoredAgentDefinition, schedule: AgentSchedule) {
                self.agent = agent
                self.nanny = nanny
                self.triager = triager
                self.schedule = schedule
            }
        }
        let records = Records(agent: agent, nanny: nanny, triager: triager, schedule: schedule)
        // The list reloads after a pause, so it shows the status the pause stored.
        func currentScheduleSummary() -> AgentScheduleSummary {
            var current = scheduleSummary
            current.status = records.schedule.status
            return current
        }
        SettingsSweepFixtureURLProtocol.recordHandler = { method, path, body in
            if page == "models", let saved = ModelJobsPreviewFixture.answer(method: method, path: path, body: body) {
                return saved
            }
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            if path == "/agents/\(triager.id)", method == "GET" {
                return json(AgentBody(agent: records.triager))
            }
            if path == "/agents/\(nanny.id)" {
                switch method {
                case "GET":
                    return json(AgentBody(agent: records.nanny))
                case "PATCH":
                    var saved = records.nanny
                    if let capabilities = object["capabilities"] as? [String: Any] {
                        saved.definition.capabilities = Self.mergedCapabilities(saved.definition.capabilities, capabilities)
                    }
                    if let context = object["context"] as? [String: Any] {
                        var merged = saved.definition.context ?? AgentContext()
                        if let skills = context["skills"] as? [String] {
                            merged.skills = skills
                        } else if context.keys.contains("skills") {
                            merged.skills = nil
                        }
                        if let contextFiles = context["contextFiles"] as? Bool { merged.contextFiles = contextFiles }
                        if let history = context["sessionHistory"] as? Bool { merged.sessionHistory = history }
                        saved.definition.context = merged
                    }
                    saved.version = records.nanny.version + 1
                    records.nanny = saved
                    return json(AgentBody(agent: saved))
                default:
                    return nil
                }
            }
            if path == "/agents/\(agent.id)" {
                switch method {
                case "GET":
                    return json(AgentBody(agent: records.agent))
                case "PATCH":
                    var saved = records.agent
                    if let instructions = object["instructions"] as? [String: Any] {
                        saved.definition.instructions = AgentInstructions(
                            mode: (instructions["mode"] as? String) == "replace" ? .replace : .append,
                            text: instructions["text"] as? String ?? ""
                        )
                    } else if object.keys.contains("instructions") {
                        saved.definition.instructions = nil
                    }
                    saved.icon = .emoji("🦊")
                    saved.definition.icon = .emoji("🦊")
                    saved.version = records.agent.version + 1
                    records.agent = saved
                    return json(AgentBody(agent: saved))
                default:
                    return nil
                }
            }
            // `schedules-failed`: no answer, so the list's request answers 404.
            if path == "/schedules", method == "GET", page != "schedules-failed" {
                return json(Schedules(schedules: [currentScheduleSummary()]))
            }
            if path == "/schedules/\(schedule.id)/pause", method == "POST" {
                records.schedule.status = .paused
                return json(ScheduleSummaryBody(schedule: currentScheduleSummary()))
            }
            if path == "/schedules/\(schedule.id)" {
                switch method {
                case "GET":
                    return json(ScheduleBody(schedule: records.schedule))
                case "PATCH":
                    if case .newSession(let workspaceId, let prompt, let agentId, let model, let thinkingLevel, let worktreeId, let name) = records.schedule.action,
                       let action = object["action"] as? [String: Any],
                       let newPrompt = action["prompt"] as? String {
                        records.schedule.action = .newSession(
                            workspaceId: workspaceId,
                            prompt: newPrompt,
                            agentId: agentId,
                            model: model,
                            thinkingLevel: thinkingLevel,
                            worktreeId: worktreeId,
                            name: name
                        )
                        _ = prompt
                    }
                    records.schedule.version = (records.schedule.version ?? 0) + 1
                    records.schedule.updatedAt = Date()
                    var saved = currentScheduleSummary()
                    saved.version = records.schedule.version
                    saved.updatedAt = records.schedule.updatedAt
                    if case .newSession(_, let prompt, _, _, _, _, _) = records.schedule.action {
                        saved.action.promptChars = prompt.count
                    }
                    return json(ScheduleSummaryBody(schedule: saved))
                default:
                    return nil
                }
            }
            return nil
        }
        // The catalog request answers 404, so a sync fails.
        if page == "extensions-offline" || page == "extensions-unavailable" {
            SettingsSweepFixtureURLProtocol.routes["/server/resources/extensions"] = nil
        }
        // The failure captures: the page's own request answers 404, so the list
        // shows what it says when its load fails.
        if page == "model-providers-failed" {
            SettingsSweepFixtureURLProtocol.routes["/provider-auth/status"] = nil
        }
        if ModelJobsPreviewFixture.covers(page) {
            ModelJobsPreviewFixture.install(
                page: page,
                routes: &SettingsSweepFixtureURLProtocol.routes,
                statusCodes: &SettingsSweepFixtureURLProtocol.routeStatusCodes
            )
        }
        if let vaultStatus = VaultStatusPreviewFixture.status(for: page) {
            SettingsSweepFixtureURLProtocol.routes["/vault/status"] = json(vaultStatus)
        }
        if let vaultApprovals = VaultStatusPreviewFixture.approvalsResponse(for: page) {
            SettingsSweepFixtureURLProtocol.routes["/vault/approvals"] = json(vaultApprovals)
        }
        if VaultStatusPreviewFixture.returnsNoApproverOnSealedPut(page: page) {
            SettingsSweepFixtureURLProtocol.routes["POST /vault/sealed-put"] = Data(#"{"error":"No vault approver is enrolled"}"#.utf8)
            SettingsSweepFixtureURLProtocol.routeStatusCodes["POST /vault/sealed-put"] = 409
        }
        if VaultStatusPreviewFixture.failsProviderAuthStatus(page: page) {
            SettingsSweepFixtureURLProtocol.routes["/provider-auth/status"] = Data(#"{"error":"Credential vault unavailable"}"#.utf8)
            SettingsSweepFixtureURLProtocol.routeStatusCodes["/provider-auth/status"] = 500
        }
        if page == "agent-detail-failed" {
            SettingsSweepFixtureURLProtocol.routes["/agents/\(agent.id)"] = nil
        }
        if page == "theme-import-failed" {
            SettingsSweepFixtureURLProtocol.routes["/themes"] = nil
        }
        // The feature switches answer as `/server/info` lists them (`SCREENSHOT_FEATURES_OFF`).
        let off = Set((ProcessInfo.processInfo.environment["SCREENSHOT_FEATURES_OFF"] ?? "").split(separator: ",").map(String.init))
        let switches = Dictionary(uniqueKeysWithValues: ServerFeature.allCases.map { ($0.rawValue, !off.contains($0.rawValue)) })
        SettingsSweepFixtureURLProtocol.routes["/server/features"] = try? JSONEncoder().encode(switches)
        // Paired Devices with a read that fails: the kit's one failed row.
        if page == "paired-devices-offline" {
            SettingsSweepFixtureURLProtocol.routes["/auth/devices"] = nil
        }
        // About This Server with a server that cannot be read: its failed row.
        if page == "about-failed" {
            SettingsSweepFixtureURLProtocol.routes["/server/info"] = nil
        }
        // Server Settings with an active server-level warning from `/server/info`.
        if page == "server-settings-warnings" {
            SettingsSweepFixtureURLProtocol.routes["/server/info"] = Data(#"{"name":"mac-studio","version":"1.4.2","uptime":86400,"os":"darwin","arch":"arm64","hostname":"mac-studio","nodeVersion":"24.1.0","piVersion":"0.85.1","configVersion":1,"warnings":[{"kind":"plugin_disabled","plugin":"flaky-plugin","at":"2026-12-10T22:00:00.000Z","message":"Plugin flaky-plugin crashed the server at 2026-12-10T22:00:00.000Z (TypeError: cannot read properties of undefined) and was turned off. Fix it, then run `oppi extensions enable flaky-plugin`."}],"capabilities":{"currentFiles":{"version":1},"agentCapabilities":{"version":2},"workspaceFileEditing":{"version":1,"maxBytes":1048576},"skillFileEditing":{"version":1,"maxBytes":1048576},"piFileEditing":{"version":1,"maxBytes":1048576},"oppiFileEditing":{"version":1,"maxBytes":1048576},"modelJobs":{"version":1}},"stats":{"workspaceCount":3,"activeSessionCount":1,"totalSessionCount":42,"skillCount":12,"modelCount":9}}"#.utf8)
        }
    }
}

/// The last write (`POST`, `PUT`, `PATCH`, `DELETE`) the fixture server
/// received, as `METHOD path {sorted JSON body}`.
@MainActor @Observable
final class SettingsSweepWrites {
    static let shared = SettingsSweepWrites()
    var lastWrite = "none"

    /// Back to a fresh process's record (`HarnessLaunchReset`).
    static func resetForTesting() {
        shared.lastWrite = "none"
    }
}

/// Answers `APIClient` requests from a fixed path → JSON table, where a
/// `"METHOD /path"` key answers that method first. Anything else is a 404.
final class SettingsSweepFixtureURLProtocol: URLProtocol {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var routeStatusCodes: [String: Int] = [:]
    /// Answers a record's reads and writes from the state its writes change, so
    /// a save is what the next read shows. Nil falls through to `routes`.
    nonisolated(unsafe) static var recordHandler: ((_ method: String, _ path: String, _ body: Data) -> Data?)?
    /// The editor's tagged read: a strong ETag on every `origin=skill` GET.
    private static let skillSourceETag = "\"sha256-\(String(repeating: "a", count: 64))\""
    /// `agents-pi` has no `SYSTEM.md`: its `origin=pi` read is the empty creatable
    /// base a first save would write, not a tagged document.
    nonisolated(unsafe) static var piSystemPromptIsAbsent = false
    /// The Mobile Output Guide as the owner changed it (`prompts/output-guide.md`).
    static let changedGuide =
        "You are running in Oppi on my phone. Keep answers short, link every file you change as [[path]], and put a table before a long list."
    nonisolated(unsafe) static var writeDelay: TimeInterval = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let method = request.httpMethod, method != "GET" else {
            answer()
            return
        }
        let summary = "\(method) \(request.url?.path ?? "") \(Self.sortedJSONBody(of: request))"
        Task { @MainActor in SettingsSweepWrites.shared.lastWrite = summary }
        guard Self.writeDelay > 0 else {
            answer()
            return
        }
        // URLProtocol is not Sendable; the loading system never touches this
        // instance again until `answer()` reports through its client.
        nonisolated(unsafe) let fixture = self
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.writeDelay) {
            fixture.answer()
        }
    }

    private func answer() {
        let path = request.url?.path ?? ""
        let methodPrefix = "\(request.httpMethod ?? "GET") "
        // Only a write asks the handler: a read answers from `routes`, or a
        // record's read would come back as the write's summary shape.
        if let recordHandler = Self.recordHandler,
           let answered = recordHandler(request.httpMethod ?? "GET", path, Self.requestBody(of: request)) {
            let response = HTTPURLResponse(
                url: request.url ?? URL(fileURLWithPath: "/"),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )
            if let response {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            client?.urlProtocol(self, didLoad: answered)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var headers = ["Content-Type": "application/json"]
        var body = Self.routes.first { $0.key.hasPrefix(methodPrefix) && path.hasSuffix($0.key.dropFirst(methodPrefix.count)) }?.value
            ?? Self.routes.first { $0.key.hasPrefix("/") && path.hasSuffix($0.key) }?.value
        if request.httpMethod == "GET",
           let query = request.url?.query,
           query.contains("origin=skill") || query.contains("origin=pi") || query.contains("origin=oppi") {
            headers["ETag"] = Self.skillSourceETag
        }
        // Oppi's prompt text the owner changed: the guide's file.
        if request.httpMethod == "GET", request.url?.query?.contains("origin=oppi") == true {
            body = Data(Self.changedGuide.utf8)
        }
        // Pi's own file that does not exist: no tag, no bytes, and the offer to
        // create it, which is what puts a pencil on the reader.
        if request.httpMethod == "GET",
           Self.piSystemPromptIsAbsent,
           request.url?.query?.contains("origin=pi") == true {
            headers["ETag"] = nil
            headers[workspaceFileCreatableHeader] = "1"
            body = Data()
        }
        let matchedStatusCode = Self.routeStatusCodes.first { $0.key.hasPrefix(methodPrefix) && path.hasSuffix($0.key.dropFirst(methodPrefix.count)) }?.value
            ?? Self.routeStatusCodes.first { $0.key.hasPrefix("/") && path.hasSuffix($0.key) }?.value
        let response = HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"),
            statusCode: body == nil ? 404 : (matchedStatusCode ?? 200),
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
        if let response {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: body ?? Data(#"{"error":"not found"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a protocol its body as a stream.
    private static func requestBody(of request: URLRequest) -> Data {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
        }
        return data
    }

    /// URLSession hands a protocol its body as a stream.
    private static func sortedJSONBody(of request: URLRequest) -> String {
        let data = requestBody(of: request)
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return ""
        }
        return String(decoding: sorted, as: UTF8.self)
    }
}

/// `pairing-approval`: an empty screen over which the approval sheet presents, the way the
/// app root presents it, for the fixture server's one pending approval.
@MainActor
final class PairingApprovalPreviewScreen: UIViewController {
    private let root: AppRootEnvironment
    private let controller = PairingApprovalController()
    private lazy var presentation = PairingApprovalPresentation(controller: controller, root: root, anchor: self)

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
        title = "Pairing approval host"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = root.themeStore.backgroundColor
        controller.startSyncing(coordinator: root.coordinator)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentation.anchorDidAppear()
    }

    override func updateProperties() {
        super.updateProperties()
        presentation.update()
    }
}

#endif
