import Foundation

// MARK: - Models and provider auth

extension APIClient {
    /// Fetch available models from the server.
    func listModels() async throws -> [ModelInfo] {
        struct Response: Decodable { let models: [ModelInfo] }
        return try await get("/models", as: Response.self).models
    }

    /// List provider auth status (OAuth/API key) from the server.
    func listProviderAuthStatus() async throws -> [ProviderAuthProviderStatus] {
        try await get("/provider-auth/status", as: ProviderAuthStatusResponse.self).providers
    }

    /// The Providers page's read: every provider's status with configured providers' own endpoints probed
    /// (`endpointStatus`), and what runs on the host's own machine (`local`, absent from older hosts).
    func providersPageStatus() async throws -> ProviderAuthStatusResponse {
        try await get("/provider-auth/status?endpoints=1", as: ProviderAuthStatusResponse.self)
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

    /// Submit response for a provider flow prompt.
    func submitProviderAuthPromptResponse(flowId: String, value: String) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable { let value: String }
        return try await post(
            "/provider-auth/flows/\(flowId)/prompt-response",
            body: Body(value: value),
            as: FlowResponse.self
        ).flow
    }

    /// Submit manually pasted callback URL/code for a provider flow.
    func submitProviderAuthManualCode(flowId: String, input: String) async throws -> ProviderAuthFlowSnapshot {
        struct Body: Encodable { let input: String }
        return try await post(
            "/provider-auth/flows/\(flowId)/manual-code",
            body: Body(input: input),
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

    // MARK: - Model jobs

    /// The Models page's sections and jobs on hosts advertising `capabilities.modelJobs`.
    func listModelJobs() async throws -> ModelJobsResponse {
        try await get("/model-jobs", as: ModelJobsResponse.self)
    }

    /// Saves job `id`'s value; the host answers with the job as it now reads.
    func setModelJob(id: String, value: ModelJobValue) async throws -> ModelJob {
        let encodedId = try percentEncodePathSegment(id)
        return try await put("/model-jobs/\(encodedId)", body: PutModelJobRequest(value: value), as: ModelJob.self)
    }

    // MARK: - Custom model endpoints

    /// List user-configured custom model endpoints on hosts advertising `capabilities.customEndpoints`.
    func listModelEndpoints() async throws -> [ModelEndpoint] {
        try await get("/model-endpoints", as: ModelEndpointsListResponse.self).endpoints
    }

    /// Create or update a user-configured custom model endpoint.
    func putModelEndpoint(id: String, request: PutModelEndpointRequest) async throws -> ModelEndpoint {
        let encodedId = try percentEncodePathSegment(id)
        return try await put("/model-endpoints/\(encodedId)", body: request, as: ModelEndpointResponse.self).endpoint
    }

    /// Delete a user-configured custom model endpoint.
    func deleteModelEndpoint(id: String) async throws {
        let encodedId = try percentEncodePathSegment(id)
        _ = try await delete("/model-endpoints/\(encodedId)")
    }

    /// Probe a custom model endpoint (`GET {baseUrl}/models`) and return discovered model ids and destination.
    func probeModelEndpoint(_ request: ProbeModelEndpointRequest) async throws -> ProbeModelEndpointResponse {
        try await post("/model-endpoints/probe", body: request, as: ProbeModelEndpointResponse.self)
    }
}
