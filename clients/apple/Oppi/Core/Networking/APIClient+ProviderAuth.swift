import Foundation

// MARK: - Models and provider auth

extension APIClient {
    /// Fetch available models from the server.
    func listModels() async throws -> [ModelInfo] {
        try await modelCatalog().models
    }

    struct ModelCatalog: Decodable, Sendable {
        let models: [ModelInfo]
        /// Absent when no plugin is set to a model of its own, and from older servers.
        let sideModels: [SideModel]?
    }

    func modelCatalog() async throws -> ModelCatalog {
        try await get("/models", as: ModelCatalog.self)
    }

    /// The models of one provider the person wants to see.
    enum ShownModels: Encodable, Equatable, Sendable {
        /// All of them, also ones it gets later.
        case all
        case only([String])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .all: try container.encode("all")
            case .only(let ids): try container.encode(ids)
            }
        }
    }

    /// Saves the models the person wants to see (`capabilities.modelList`), by provider id; one left out stays as it was.
    func setShownModels(_ providers: [String: ShownModels]) async throws {
        struct Body: Encodable { let providers: [String: ShownModels] }
        _ = try await put("/models/shown", body: Body(providers: providers))
    }

    /// What a session made in a workspace without a choice starts with
    /// (`ServerConnection.keepsSessionDefaults`).
    struct SessionDefaults: Decodable, Sendable, Equatable {
        let model: String?
        /// Nil where neither the workspace nor a place above it sets one.
        let thinking: ThinkingLevel?
    }

    func sessionDefaults(workspaceId: String) async throws -> SessionDefaults {
        struct Response: Decodable { let defaults: SessionDefaults }
        let query = try makePercentEncodedQuery([URLQueryItem(name: "place", value: workspaceId)]) ?? ""
        return try await get("/models?\(query)", as: Response.self).defaults
    }

    /// List provider auth status (OAuth/API key) from the server.
    func listProviderAuthStatus() async throws -> [ProviderAuthProviderStatus] {
        try await get("/provider-auth/status?signIn=1", as: ProviderAuthStatusResponse.self).providers
    }

    /// The Providers page's read: every provider's status with configured providers' own endpoints probed
    /// (`endpointStatus`), and what runs on the host's own machine (`local`, absent from older hosts). On a
    /// server with places, those in effect at `placeId`, and what can be added there (`adding`).
    func providersPageStatus(placeId: String? = nil) async throws -> ProviderAuthStatusResponse {
        var query = [URLQueryItem(name: "endpoints", value: "1"), URLQueryItem(name: "signIn", value: "1")]
        if let placeId { query.append(URLQueryItem(name: "place", value: placeId)) }
        return try await get("/provider-auth/status?\(try makePercentEncodedQuery(query) ?? "")", as: ProviderAuthStatusResponse.self)
    }

    /// Starts a sign-in that this device signs for (`capabilities.providerSignIn`): asks for a challenge and
    /// answers it. Every other step names the flow it gets, which the server tells no other device.
    func startProviderAuthFlow(
        for target: ProviderSignInTarget, method: ProviderSignInMethod, as signer: DeviceSigner
    ) async throws -> ProviderAuthFlowSnapshot {
        struct Asked: Encodable { let signIn: ProviderSignInTarget, method: ProviderSignInMethod }
        struct Challenge: Decodable { let nonce: String, person: String }
        struct Signed: Encodable { let signIn: ProviderSignInTarget, method: ProviderSignInMethod, nonce: String, signature: String }
        let challenge = try await post("/provider-auth/challenge", body: Asked(signIn: target, method: method), as: Challenge.self)
        let signature = try signer.sign(target.signedLines(
            method: method, person: challenge.person, device: signer.deviceId, server: signer.server, nonce: challenge.nonce
        ))
        return try await post(
            "/provider-auth/flows",
            body: Signed(signIn: target, method: method, nonce: challenge.nonce, signature: signature),
            as: FlowResponse.self
        ).flow
    }

    /// The response of every provider-flow route.
    private struct FlowResponse: Decodable { let flow: ProviderAuthFlowSnapshot }

    /// Start an OAuth/device-code flow for a provider.
    func startProviderAuthFlow(
        providerId: String,
        launchMode: ProviderAuthFlowSnapshot.LaunchMode = .serverBrowser
    ) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable {
            let providerId: String
            let launchMode: ProviderAuthFlowSnapshot.LaunchMode
        }
        return try await post(
            "/provider-auth/flows",
            body: Body(providerId: providerId, launchMode: launchMode),
            as: FlowResponse.self
        ).flow
    }

    /// Fetch latest state for an in-flight provider auth flow.
    func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
        try await get("/provider-auth/flows/\(flowId)", as: FlowResponse.self).flow
    }

    /// Submit response for a provider flow prompt. `question`: the prompt's `id`, where it has one.
    func submitProviderAuthPromptResponse(
        flowId: String, value: String, question: String? = nil
    ) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable { let value: String, prompt: String? }
        return try await post(
            "/provider-auth/flows/\(flowId)/prompt-response",
            body: Body(value: value, prompt: question),
            as: FlowResponse.self
        ).flow
    }

    /// Submit manually pasted callback URL/code for a provider flow.
    func submitProviderAuthManualCode(
        flowId: String, input: String, question: String? = nil
    ) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable { let input: String, prompt: String? }
        return try await post(
            "/provider-auth/flows/\(flowId)/manual-code",
            body: Body(input: input, prompt: question),
            as: FlowResponse.self
        ).flow
    }

    /// Cancel an in-flight provider auth flow.
    func cancelProviderAuthFlow(flowId: String, reason: String? = nil) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable { let reason: String? }
        return try await post(
            "/provider-auth/flows/\(flowId)/cancel",
            body: Body(reason: reason),
            as: FlowResponse.self
        ).flow
    }

    /// Save an API key credential for a provider.
    func setProviderAPIKey(providerId: String, key: String) async throws {
        struct Body: Encodable {
            let providerId: String
            let key: String
        }
        _ = try await put(
            "/provider-auth/api-key",
            body: Body(providerId: providerId, key: key)
        )
    }

    /// Remove saved credential for a provider.
    func removeProviderCredential(providerId: String) async throws {
        _ = try await delete("/provider-auth/\(providerId)")
    }
}
