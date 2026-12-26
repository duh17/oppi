import Foundation

/// OAuth/device-code flow behavior exposed by `/provider-auth/status`.
struct ProviderAuthOAuthCapabilities: Codable, Sendable, Equatable {
    enum FlowType: String, Codable, Sendable {
        case oauthCallback = "oauth_callback"
        case deviceCode = "device_code"
        case oauth
    }

    let flowType: FlowType
    let supportsServerBrowserLaunch: Bool
    let supportsPhoneBrowserLaunch: Bool
    let supportsManualCodeInput: Bool
    let mayPromptForInput: Bool
    /// Wording the provider's sign-in terms require, shown as given.
    let presentation: ProviderSignInPresentation?

    init(
        flowType: FlowType,
        supportsServerBrowserLaunch: Bool,
        supportsPhoneBrowserLaunch: Bool,
        supportsManualCodeInput: Bool,
        mayPromptForInput: Bool,
        presentation: ProviderSignInPresentation? = nil
    ) {
        self.flowType = flowType
        self.supportsServerBrowserLaunch = supportsServerBrowserLaunch
        self.supportsPhoneBrowserLaunch = supportsPhoneBrowserLaunch
        self.supportsManualCodeInput = supportsManualCodeInput
        self.mayPromptForInput = mayPromptForInput
        self.presentation = presentation
    }
}

/// Wording a provider's sign-in program requires wherever it is offered (`oauth.presentation`):
/// the sign-in action's title, the line shown with its models, a first-use notice, the page
/// where the user manages the plan's usage, and the errors that mean its usage limit was reached.
/// The app adds only its own generic labels ("Got it", "Manage usage").
struct ProviderSignInPresentation: Codable, Sendable, Equatable, Hashable {
    struct Notice: Codable, Sendable, Equatable, Hashable {
        let title: String
        let message: String
    }

    let actionTitle: String
    let planLabel: String?
    /// Shown once, after the first sign-in.
    let notice: Notice?
    let manageUsageUrl: String?
    let usageLimitErrorCodes: [String]?

    /// `manageUsageUrl` when it is an https link.
    var manageUsageURL: URL? {
        guard let manageUsageUrl, let url = URL(string: manageUsageUrl), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// The usage page, when a chat error is one of the provider's usage-limit errors: `code` is the code the host
    /// sent with it, `message` its text (a code can be left in the text instead).
    func manageUsageURL(forError message: String, code: String?) -> URL? {
        guard let url = manageUsageURL, let codes = usageLimitErrorCodes,
              codes.contains(where: { $0 == code || message.contains($0) }) else { return nil }
        return url
    }
}

/// Where the host's Pi finds a provider's key when no stored credential holds it (`configuredAuth`).
/// `source` is `models_json`, `models_json_command`, `environment`, or `extension`; a newer host may
/// send another, which the app shows generically.
struct ProviderConfiguredAuth: Codable, Sendable, Equatable, Hashable {
    let source: String
    /// What the source is named by, such as an environment variable; never a key.
    let label: String?
}

/// How a configured provider's own OpenAI-compatible endpoint answered `GET <baseUrl>/models`
/// (`endpointStatus`). `state` is `checking`, `running`, `error`, or `unreachable`; `checking`
/// means the host's first probe has not answered yet, so the app asks again shortly.
struct ProviderEndpointStatus: Codable, Sendable, Equatable, Hashable {
    let state: String
    let modelCount: Int?
    /// Model ids the endpoint lists that the provider's configuration lacks.
    let unlistedModelIds: [String]?
    let httpStatus: Int?
    let checkedAt: Double?

    var isChecking: Bool { state == "checking" }
}

/// What a connected provider offers on its host (`capabilities`): `kind` is `chat`, `image`, `classifier`, or
/// `voice`, and a newer host may send another; the app shows `label` as sent.
struct ProviderCapabilityTag: Codable, Sendable, Equatable, Hashable {
    let kind: String
    let label: String
}

/// A voice service on the host's own machine (`local.services`), named and described by the host.
/// `state` is a voice backend state (`ready`, `checking`, `unreachable`, `needs_credentials`,
/// `not_configured`); `serves` lists the voice features it serves, as display labels.
struct ProviderLocalService: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    let state: String
    let serves: [String]
    let detail: String?
    let capabilities: [ProviderCapabilityTag]?
}

/// What runs on the host's own machine: the section's title ("On this Mac") and its voice services. Its
/// loopback providers are the status rows whose destination is the host.
struct ProviderLocalSection: Codable, Sendable, Equatable {
    let title: String
    let services: [ProviderLocalService]
}

/// A place of a server with places (`capabilities.places`), and what people call it.
struct ProviderPlace: Codable, Sendable, Equatable, Hashable {
    let id: String
    let title: String
}

/// What a signed sign-in is for (`capabilities.providerSignIn`), as the server said it: the app shows
/// `place` and `address` before it starts, and sends and signs all of it (`ProviderSignInSigning`).
struct ProviderSignInTarget: Codable, Sendable, Equatable, Hashable {
    /// Where the provider is, or will be.
    let place: ProviderPlace
    /// The server's own word for providers of this sort. It means nothing here.
    let kind: String
    /// The provider to sign in to again; nil makes a new one.
    let thing: String?
    /// Where its requests go, when that isn't the provider's own address.
    let address: String?
}

/// What Add Provider offers on a server with `capabilities.providerSignIn`, for a new provider in `place`.
struct ProviderAdding: Codable, Sendable, Equatable {
    let place: ProviderPlace
    let providers: [ProviderAuthProviderStatus]
}

/// `GET /provider-auth/status`. An older server sends no `local`.
struct ProviderAuthStatusResponse: Codable, Sendable, Equatable {
    let providers: [ProviderAuthProviderStatus]
    let local: ProviderLocalSection?
    /// Nil: Add Provider offers the `providers` that aren't connected, or this person may add none.
    let adding: ProviderAdding?

    init(providers: [ProviderAuthProviderStatus], local: ProviderLocalSection? = nil, adding: ProviderAdding? = nil) {
        self.providers = providers
        self.local = local
        self.adding = adding
    }
}

/// Provider-level auth status exposed by `/provider-auth/status`.
struct ProviderAuthProviderStatus: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let name: String
    let supportsApiKey: Bool
    let oauth: ProviderAuthOAuthCapabilities?
    let authenticated: Bool
    let credentialType: CredentialType?
    let expiresAt: Double?
    let maskedKey: String?
    /// Where text sent through this provider goes, supplied by the host for Providers row subtitles.
    let destination: ModelDestination?
    /// Present when the provider's key comes from the host's configuration, not a stored credential.
    let configuredAuth: ProviderConfiguredAuth?
    /// Present for a configured provider with its own OpenAI-compatible endpoint.
    let endpointStatus: ProviderEndpointStatus?
    /// What a connected provider offers on the host, in display order; absent from an older host.
    let capabilities: [ProviderCapabilityTag]?
    /// One of the few providers Add Provider suggests first.
    let suggested: Bool?
    /// What a sign-in is for on a server with `capabilities.providerSignIn`; nil where this person may not.
    let signIn: ProviderSignInTarget?
    /// Its sign-in stopped working: it needs a new one.
    let needsSignIn: Bool?
    /// Why this person can't sign in to it from here and where they can, in the server's words.
    let signInNote: String?

    init(
        id: String,
        name: String,
        supportsApiKey: Bool,
        oauth: ProviderAuthOAuthCapabilities?,
        authenticated: Bool,
        credentialType: CredentialType?,
        expiresAt: Double?,
        maskedKey: String?,
        destination: ModelDestination? = nil,
        configuredAuth: ProviderConfiguredAuth? = nil,
        endpointStatus: ProviderEndpointStatus? = nil,
        capabilities: [ProviderCapabilityTag]? = nil,
        suggested: Bool? = nil,
        signIn: ProviderSignInTarget? = nil,
        needsSignIn: Bool? = nil,
        signInNote: String? = nil
    ) {
        self.id = id
        self.name = name
        self.supportsApiKey = supportsApiKey
        self.oauth = oauth
        self.authenticated = authenticated
        self.credentialType = credentialType
        self.expiresAt = expiresAt
        self.maskedKey = maskedKey
        self.destination = destination
        self.configuredAuth = configuredAuth
        self.endpointStatus = endpointStatus
        self.capabilities = capabilities
        self.suggested = suggested
        self.signIn = signIn
        self.needsSignIn = needsSignIn
        self.signInNote = signInNote
    }

    enum CredentialType: String, Codable, Sendable {
        case oauth
        case apiKey = "api_key"
    }

    var expiresAtDate: Date? {
        guard let expiresAt else { return nil }
        return Date(timeIntervalSince1970: expiresAt / 1000)
    }
}

/// Snapshot of an in-flight provider auth flow.
struct ProviderAuthFlowSnapshot: Codable, Sendable, Identifiable, Equatable {
    let flowId: String
    let providerId: String
    let flowType: ProviderAuthOAuthCapabilities.FlowType
    let launchMode: LaunchMode
    let status: Status
    let auth: AuthInfo?
    let prompt: Prompt?
    let lastProgress: String?
    let error: String?
    let createdAt: Double
    let updatedAt: Double
    let expiresAt: Double

    var id: String { flowId }

    enum LaunchMode: String, Codable, Sendable {
        case serverBrowser = "server_browser"
        case phoneBrowser = "phone_browser"
        case none
    }

    enum Status: String, Codable, Sendable {
        case pending
        case awaitingExternal = "awaiting_external"
        case awaitingPrompt = "awaiting_prompt"
        case awaitingManualCode = "awaiting_manual_code"
        case completed
        case failed
        case cancelled
        case expired

        var isTerminal: Bool {
            switch self {
            case .completed, .failed, .cancelled, .expired:
                return true
            case .pending, .awaitingExternal, .awaitingPrompt, .awaitingManualCode:
                return false
            }
        }
    }

    struct AuthInfo: Codable, Sendable, Equatable {
        let url: String
        let instructions: String?
    }

    struct Prompt: Codable, Sendable, Equatable {
        struct Option: Codable, Sendable, Equatable, Identifiable {
            let id: String
            let label: String
        }

        let message: String
        let placeholder: String?
        let allowEmpty: Bool?
        let options: [Option]?
        /// Which question this is, for its answer to name (`capabilities.providerSignIn`).
        let id: String?
        /// The answer is a key: the field is masked.
        let secret: Bool?

        init(
            message: String, placeholder: String?, allowEmpty: Bool?, options: [Option]?,
            id: String? = nil, secret: Bool? = nil
        ) {
            self.message = message
            self.placeholder = placeholder
            self.allowEmpty = allowEmpty
            self.options = options
            self.id = id
            self.secret = secret
        }
    }
}
