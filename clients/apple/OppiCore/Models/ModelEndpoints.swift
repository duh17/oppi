import Foundation

/// Wire API dialect supported by user-configured custom model endpoints.
enum CustomEndpointApi: String, Codable, Sendable, CaseIterable, Hashable {
    case openAICompletions = "openai-completions"
    case anthropicMessages = "anthropic-messages"

    var displayName: String {
        switch self {
        case .openAICompletions: "OpenAI Chat Completions"
        case .anthropicMessages: "Anthropic Messages"
        }
    }
}

/// One model entry declared on a user-configured custom endpoint.
struct ModelEndpointModel: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    var name: String?
    var contextWindow: Int?
    var maxTokens: Int?
    var reasoning: Bool?

    init(
        id: String,
        name: String? = nil,
        contextWindow: Int? = nil,
        maxTokens: Int? = nil,
        reasoning: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.reasoning = reasoning
    }
}

/// Non-secret configuration and host-derived metadata for a user-configured custom endpoint.
/// Matches `ModelEndpoint` in `server/src/types/protocol.ts`.
struct ModelEndpoint: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    let api: CustomEndpointApi
    let baseUrl: String
    let models: [ModelEndpointModel]
    let compat: [String: JSONValue]?
    let hasApiKey: Bool?
    let destination: ModelDestination?

    init(
        id: String,
        name: String,
        api: CustomEndpointApi,
        baseUrl: String,
        models: [ModelEndpointModel],
        compat: [String: JSONValue]? = nil,
        hasApiKey: Bool? = nil,
        destination: ModelDestination? = nil
    ) {
        self.id = id
        self.name = name
        self.api = api
        self.baseUrl = baseUrl
        self.models = models
        self.compat = compat
        self.hasApiKey = hasApiKey
        self.destination = destination
    }
}

/// Request body for `PUT /model-endpoints/{id}`. Secrets never appear here.
struct PutModelEndpointRequest: Codable, Sendable, Equatable {
    let name: String
    let api: CustomEndpointApi
    let baseUrl: String
    let models: [ModelEndpointModel]
    let compat: [String: JSONValue]?

    init(
        name: String,
        api: CustomEndpointApi,
        baseUrl: String,
        models: [ModelEndpointModel],
        compat: [String: JSONValue]? = nil
    ) {
        self.name = name
        self.api = api
        self.baseUrl = baseUrl
        self.models = models
        self.compat = compat
    }
}

/// Response body for `GET /model-endpoints`.
struct ModelEndpointsListResponse: Codable, Sendable, Equatable {
    let endpoints: [ModelEndpoint]
}

/// Response body for `PUT /model-endpoints/{id}`.
struct ModelEndpointResponse: Codable, Sendable, Equatable {
    let endpoint: ModelEndpoint
}

/// Request body for `POST /model-endpoints/probe`.
struct ProbeModelEndpointRequest: Codable, Sendable, Equatable {
    let api: CustomEndpointApi
    let baseUrl: String
    let apiKey: String?
    let endpointId: String?

    init(
        api: CustomEndpointApi,
        baseUrl: String,
        apiKey: String? = nil,
        endpointId: String? = nil
    ) {
        self.api = api
        self.baseUrl = baseUrl
        self.apiKey = apiKey
        self.endpointId = endpointId
    }
}

/// Response body for `POST /model-endpoints/probe`.
struct ProbeModelEndpointResponse: Codable, Sendable, Equatable {
    let modelIds: [String]
    let destination: ModelDestination
}
