import Foundation
import PiDeviceKit

/// Typed errors surfaced by `DeviceModelEndpointsHandler`. Never includes secret values.
enum DeviceModelEndpointsError: LocalizedError, Equatable, Sendable {
    case badRequest(String)
    case notFound(String)
    case badGateway(String)
    case internalError(String)

    var statusCode: Int {
        switch self {
        case .badRequest: 400
        case .notFound: 404
        case .badGateway: 502
        case .internalError: 500
        }
    }

    var errorDescription: String? {
        switch self {
        case .badRequest(let message),
             .notFound(let message),
             .badGateway(let message),
             .internalError(let message):
            message
        }
    }
}

/// Validates user-entered `compat` JSON objects against pi-ai's OpenAI Completions /
/// Anthropic Messages compat field types before persistence. `PiDeviceKit` also runs
/// pi-ai's full `CompatSchemasByApi` validator when constructing the runtime provider.
enum ModelEndpointCompatValidator {
    private static let validThinkingFormats: Set<String> = [
        "openai", "openrouter", "deepseek", "ant-ling", "together", "baseten",
        "zai", "qwen", "chat-template", "qwen-chat-template", "string-thinking",
    ]
    private static let validMaxTokensFields: Set<String> = ["max_completion_tokens", "max_tokens"]
    private static let validBudgetFields: Set<String> = [
        "thinking_token_budget", "thinking_budget", "thinking_budget_tokens",
    ]
    private static let validPromptCacheKeyModes: Set<String> = ["auto", "enabled", "disabled"]
    private static let validSessionAffinityFormats: Set<String> = ["openai", "openai-nosession", "openrouter"]
    private static let validTemplateVars: Set<String> = [
        "thinking.enabled", "thinking.effort", "thinking.budget",
    ]

    private static let openAIBoolKeys: Set<String> = [
        "supportsStore", "supportsDeveloperRole", "supportsReasoningEffort",
        "supportsUsageInStreaming", "supportsFinishReason", "requiresToolResultName",
        "requiresAssistantAfterToolResult", "requiresNonNullAssistantContent",
        "requiresToolsWithToolHistory", "requiresThinkingAsText",
        "requiresReasoningContentOnAssistantMessages", "zaiToolStream",
        "supportsThinkingTokenBudget", "supportsOpenAIGrammarTools",
        "supportsMidConvoSystemMessages", "supportsMidConvoToolAdditions",
        "supportsStrictMode", "sendSessionAffinityHeaders", "supportsLongCacheRetention",
    ]

    private static let anthropicBoolKeys: Set<String> = [
        "supportsEagerToolInputStreaming", "supportsLongCacheRetention",
        "sendSessionAffinityHeaders", "supportsCacheControlOnTools",
        "supportsTemperature", "forceAdaptiveThinking", "allowEmptySignature",
        "supportsStrictTools", "supportsMidConvoEffort", "supportsMidConvoSystemMessages",
        "supportsMidConvoToolChanges", "supportsMessageThreads",
    ]

    /// Parses an optional raw JSON string (from the UI form) into a validated compat dictionary.
    static func parseAndValidate(
        jsonString: String?,
        api: CustomEndpointApi
    ) -> Result<[String: JSONValue]?, DeviceModelEndpointsError> {
        guard let raw = jsonString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .success(nil)
        }
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .failure(.badRequest("Compat must be valid JSON."))
        }
        guard case .object(let object) = decoded else {
            return .failure(.badRequest("Compat must be a JSON object (for example {\"maxTokensField\": \"max_tokens\"})."))
        }
        if let error = validate(object, api: api) {
            return .failure(error)
        }
        return .success(object.isEmpty ? nil : object)
    }

    /// Validates a decoded compat object for `api`, returning `nil` when valid.
    static func validate(_ compat: [String: JSONValue], api: CustomEndpointApi) -> DeviceModelEndpointsError? {
        switch api {
        case .openAICompletions:
            return validateOpenAI(compat)
        case .anthropicMessages:
            return validateAnthropic(compat)
        }
    }

    private static func validateOpenAI(_ compat: [String: JSONValue]) -> DeviceModelEndpointsError? {
        for (key, value) in compat {
            if openAIBoolKeys.contains(key) {
                guard case .bool = value else {
                    return .badRequest("compat.\(key) must be a boolean.")
                }
                continue
            }
            switch key {
            case "maxTokensField":
                guard case .string(let s) = value, validMaxTokensFields.contains(s) else {
                    return .badRequest("compat.maxTokensField must be \"max_tokens\" or \"max_completion_tokens\".")
                }
            case "thinkingFormat":
                guard case .string(let s) = value, validThinkingFormats.contains(s) else {
                    return .badRequest("compat.thinkingFormat is not a supported thinking format.")
                }
            case "thinkingTokenBudgetField":
                guard case .string(let s) = value, validBudgetFields.contains(s) else {
                    return .badRequest("compat.thinkingTokenBudgetField is not a supported budget field.")
                }
            case "cacheControlFormat":
                guard case .string("anthropic") = value else {
                    return .badRequest("compat.cacheControlFormat must be \"anthropic\".")
                }
            case "sessionAffinityFormat":
                guard case .string(let s) = value, validSessionAffinityFormats.contains(s) else {
                    return .badRequest("compat.sessionAffinityFormat must be \"openai\", \"openai-nosession\", or \"openrouter\".")
                }
            case "promptCacheKeyMode":
                guard case .string(let s) = value, validPromptCacheKeyModes.contains(s) else {
                    return .badRequest("compat.promptCacheKeyMode must be \"auto\", \"enabled\", or \"disabled\".")
                }
            case "vllmPriority":
                guard case .number = value else {
                    return .badRequest("compat.vllmPriority must be a number.")
                }
            case "chatTemplateKwargs", "chatTemplateArgs":
                if let error = validateTemplateMap(value, key: key) { return error }
            case "openRouterRouting":
                if let error = validateOpenRouterRouting(value) { return error }
            case "vercelGatewayRouting":
                if let error = validateVercelGatewayRouting(value) { return error }
            default:
                break
            }
        }
        return nil
    }

    private static func validateAnthropic(_ compat: [String: JSONValue]) -> DeviceModelEndpointsError? {
        for (key, value) in compat {
            if anthropicBoolKeys.contains(key) {
                guard case .bool = value else {
                    return .badRequest("compat.\(key) must be a boolean.")
                }
                continue
            }
            switch key {
            case "sessionAffinityFormat":
                guard case .string("openrouter") = value else {
                    return .badRequest("compat.sessionAffinityFormat must be \"openrouter\".")
                }
            case "allowedFallbackModels":
                if let error = validateAllowedFallbackModels(value) { return error }
            default:
                break
            }
        }
        return nil
    }

    private static func validateStringArray(_ value: JSONValue, path: String) -> DeviceModelEndpointsError? {
        guard case .array(let items) = value,
              items.allSatisfy({ if case .string = $0 { return true }; return false }) else {
            return .badRequest("\(path) must be an array of strings.")
        }
        return nil
    }

    private static func validatePercentileCutoffs(_ value: JSONValue, path: String) -> DeviceModelEndpointsError? {
        if case .number = value { return nil }
        guard case .object(let obj) = value else {
            return .badRequest("\(path) must be a number or percentile cutoffs object.")
        }
        for key in ["p50", "p75", "p90", "p99"] {
            if let v = obj[key] {
                guard case .number = v else {
                    return .badRequest("\(path).\(key) must be a number.")
                }
            }
        }
        return nil
    }

    private static func validateOpenRouterRouting(_ value: JSONValue) -> DeviceModelEndpointsError? {
        guard case .object(let routing) = value else {
            return .badRequest("compat.openRouterRouting must be a JSON object.")
        }
        let boolKeys: Set<String> = [
            "allow_fallbacks", "require_parameters", "zdr", "enforce_distillable_text",
        ]
        let stringArrayKeys: Set<String> = ["order", "only", "ignore", "quantizations"]
        for (key, field) in routing {
            if boolKeys.contains(key) {
                guard case .bool = field else {
                    return .badRequest("compat.openRouterRouting.\(key) must be a boolean.")
                }
                continue
            }
            if stringArrayKeys.contains(key) {
                if let error = validateStringArray(field, path: "compat.openRouterRouting.\(key)") {
                    return error
                }
                continue
            }
            switch key {
            case "data_collection":
                guard case .string(let s) = field, s == "deny" || s == "allow" else {
                    return .badRequest("compat.openRouterRouting.data_collection must be \"deny\" or \"allow\".")
                }
            case "sort":
                switch field {
                case .string:
                    break
                case .object(let sortObj):
                    if let by = sortObj["by"] {
                        guard case .string = by else {
                            return .badRequest("compat.openRouterRouting.sort.by must be a string.")
                        }
                    }
                    if let partition = sortObj["partition"] {
                        switch partition {
                        case .string, .null: break
                        default:
                            return .badRequest("compat.openRouterRouting.sort.partition must be a string or null.")
                        }
                    }
                default:
                    return .badRequest("compat.openRouterRouting.sort must be a string or JSON object.")
                }
            case "max_price":
                guard case .object(let priceObj) = field else {
                    return .badRequest("compat.openRouterRouting.max_price must be a JSON object.")
                }
                for priceKey in ["prompt", "completion", "image", "audio", "request"] {
                    if let priceVal = priceObj[priceKey] {
                        switch priceVal {
                        case .number, .string: break
                        default:
                            return .badRequest("compat.openRouterRouting.max_price.\(priceKey) must be a number or string.")
                        }
                    }
                }
            case "preferred_min_throughput", "preferred_max_latency":
                if let error = validatePercentileCutoffs(field, path: "compat.openRouterRouting.\(key)") {
                    return error
                }
            default:
                break
            }
        }
        return nil
    }

    private static func validateVercelGatewayRouting(_ value: JSONValue) -> DeviceModelEndpointsError? {
        guard case .object(let routing) = value else {
            return .badRequest("compat.vercelGatewayRouting must be a JSON object.")
        }
        for key in ["only", "order"] {
            if let field = routing[key] {
                if let error = validateStringArray(field, path: "compat.vercelGatewayRouting.\(key)") {
                    return error
                }
            }
        }
        return nil
    }

    private static func validateModelCostRates(_ obj: [String: JSONValue], path: String) -> DeviceModelEndpointsError? {
        for rateKey in ["input", "output", "cacheRead", "cacheWrite"] {
            guard let v = obj[rateKey], case .number = v else {
                return .badRequest("\(path).\(rateKey) must be a number.")
            }
        }
        return nil
    }

    private static func validateAllowedFallbackModels(_ value: JSONValue) -> DeviceModelEndpointsError? {
        guard case .array(let items) = value, items.count <= 3 else {
            return .badRequest("compat.allowedFallbackModels must be an array of at most 3 models.")
        }
        for (index, item) in items.enumerated() {
            let itemPath = "compat.allowedFallbackModels[\(index)]"
            guard case .object(let entry) = item else {
                return .badRequest("\(itemPath) must be a JSON object with provider, model, and cost.")
            }
            guard case .string(let provider) = entry["provider"], !provider.isEmpty else {
                return .badRequest("\(itemPath).provider must be a non-empty string.")
            }
            guard case .string(let model) = entry["model"], !model.isEmpty else {
                return .badRequest("\(itemPath).model must be a non-empty string.")
            }
            guard case .object(let cost) = entry["cost"] else {
                return .badRequest("\(itemPath).cost must be a JSON object.")
            }
            if let error = validateModelCostRates(cost, path: "\(itemPath).cost") {
                return error
            }
            if let imageOutput = cost["imageOutput"] {
                guard case .number = imageOutput else {
                    return .badRequest("\(itemPath).cost.imageOutput must be a number.")
                }
            }
            if let tiers = cost["tiers"] {
                guard case .array(let tierItems) = tiers else {
                    return .badRequest("\(itemPath).cost.tiers must be an array.")
                }
                for (tierIndex, tier) in tierItems.enumerated() {
                    let tierPath = "\(itemPath).cost.tiers[\(tierIndex)]"
                    guard case .object(let tierObj) = tier else {
                        return .badRequest("\(tierPath) must be a JSON object.")
                    }
                    guard let threshold = tierObj["inputTokensAbove"], case .number = threshold else {
                        return .badRequest("\(tierPath).inputTokensAbove must be a number.")
                    }
                    if let error = validateModelCostRates(tierObj, path: tierPath) {
                        return error
                    }
                }
            }
        }
        return nil
    }

    private static func validateTemplateMap(_ value: JSONValue, key: String) -> DeviceModelEndpointsError? {
        guard case .object(let map) = value else {
            return .badRequest("compat.\(key) must be a JSON object.")
        }
        for (entryKey, entryValue) in map {
            switch entryValue {
            case .string, .number, .bool, .null:
                continue
            case .object(let nested):
                guard case .string(let variable) = nested["$var"],
                      validTemplateVars.contains(variable) else {
                    return .badRequest("compat.\(key).\(entryKey) must be a primitive or {\"$var\": \"thinking.enabled|effort|budget\"}.")
                }
                if let omit = nested["omitWhenOff"], case .bool = omit {
                    continue
                } else if nested["omitWhenOff"] != nil {
                    return .badRequest("compat.\(key).\(entryKey).omitWhenOff must be a boolean.")
                }
            case .array:
                return .badRequest("compat.\(key).\(entryKey) cannot be an array.")
            }
        }
        return nil
    }
}

/// Mountable `/model-endpoints*` handler for the on-device Pi host:
/// - `GET /model-endpoints`
/// - `PUT /model-endpoints/{id}`
/// - `DELETE /model-endpoints/{id}`
/// - `POST /model-endpoints/probe`
struct DeviceModelEndpointsHandler: Sendable {
    typealias ProbeFetcher = @Sendable (
        _ request: URLRequest,
        _ normalizedHost: String
    ) async throws -> (Data, HTTPURLResponse)

    private static let reservedIds = PiDeviceCatalog.reservedCustomEndpointIds
    private static let maxEndpointIdLength = 64
    private static let probeTimeoutSeconds: TimeInterval = 15
    static let probeMaxResponseBytes = 1_048_576

    private let endpointStore: any DeviceModelEndpointStoring
    private let credentialStore: any DeviceProviderCredentialStoring
    private let proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?
    private let networkInterfacesProvider: @Sendable () -> [PiNetworkInterfaceAddress]
    private let probeFetcher: ProbeFetcher?
    private let onEndpointsChanged: (@Sendable ([StoredModelEndpoint]) async -> Void)?

    init(
        endpointStore: any DeviceModelEndpointStoring,
        credentialStore: any DeviceProviderCredentialStoring,
        proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)? = nil,
        networkInterfacesProvider: @escaping @Sendable () -> [PiNetworkInterfaceAddress] = PiEndpointURLPolicy.currentNetworkInterfaces,
        probeFetcher: ProbeFetcher? = nil,
        onEndpointsChanged: (@Sendable ([StoredModelEndpoint]) async -> Void)? = nil
    ) {
        self.endpointStore = endpointStore
        self.credentialStore = credentialStore
        self.proxyRouteProvider = proxyRouteProvider
        self.networkInterfacesProvider = networkInterfacesProvider
        self.probeFetcher = probeFetcher
        self.onEndpointsChanged = onEndpointsChanged
    }

    // MARK: - Typed Operations

    func listEndpoints() throws -> [ModelEndpoint] {
        let credentials = (try? credentialStore.list()) ?? []
        let keyedProviders = Set(credentials.map(\.providerId))
        return endpointStore.list().map { stored in
            stored.wireEndpoint(hasApiKey: keyedProviders.contains(stored.id))
        }
    }

    func putEndpoint(id rawId: String, request: PutModelEndpointRequest) async throws -> ModelEndpoint {
        let id = try Self.validateEndpointId(rawId)
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DeviceModelEndpointsError.badRequest("Endpoint name is required.")
        }

        let baseUrl = try Self.validateAndNormalizeBaseURL(request.baseUrl)
        let models = try Self.validateModels(request.models)

        let compat: [String: JSONValue]?
        if let rawCompat = request.compat, !rawCompat.isEmpty {
            if let error = ModelEndpointCompatValidator.validate(rawCompat, api: request.api) {
                throw error
            }
            compat = rawCompat
        } else {
            compat = nil
        }

        let existing = endpointStore.get(id: id)
        let hostChanged = existing.map { Self.didChangeHost(from: $0.baseUrl, to: baseUrl) } ?? false

        let stored = StoredModelEndpoint(
            id: id,
            name: name,
            api: request.api,
            baseUrl: baseUrl,
            models: models,
            compat: compat
        )
        do {
            try endpointStore.upsert(stored)
        } catch {
            throw DeviceModelEndpointsError.internalError("Failed to save custom endpoint.")
        }
        // When an endpoint's host changes, drop any previously saved API key before notifying
        // open runtimes so the old key is never sent to the new host. If the caller supplies a
        // new key as part of the save, it writes that key next via PUT /provider-auth/api-key.
        if hostChanged {
            try? credentialStore.delete(for: id)
        }
        await onEndpointsChanged?(endpointStore.list())

        let hasKey = (try? credentialStore.list().contains { $0.providerId == id }) ?? false
        return stored.wireEndpoint(hasApiKey: hasKey)
    }

    func deleteEndpoint(id rawId: String) async throws {
        let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.lowercased() != "probe" else {
            throw DeviceModelEndpointsError.badRequest("Invalid endpoint id.")
        }
        let removed: Bool
        do {
            removed = try endpointStore.delete(id: id)
        } catch {
            throw DeviceModelEndpointsError.internalError("Failed to delete custom endpoint.")
        }
        guard removed else {
            throw DeviceModelEndpointsError.notFound("Endpoint not found.")
        }
        // Best-effort cleanup of any Keychain API key stored for this endpoint.
        try? credentialStore.delete(for: id)
        await onEndpointsChanged?(endpointStore.list())
    }

    func probe(_ request: ProbeModelEndpointRequest) async throws -> ProbeModelEndpointResponse {
        let validation: PiEndpointURLValidation
        switch PiEndpointURLPolicy.validate(urlString: request.baseUrl) {
        case .success(let validated):
            validation = validated
        case .failure(let failure):
            throw DeviceModelEndpointsError.badRequest(failure.message)
        }

        let activeRoute = proxyRouteProvider?(validation.normalizedHost)
        let routedOverTailscale = (activeRoute?.routesOverTailscale == true) && (activeRoute?.proxyConfigurations.isEmpty == false)
        if let tailscaleRefusal = PiEndpointURLPolicy.verifyTailscaleTransport(
            for: validation,
            routedOverEmbeddedTailnet: routedOverTailscale,
            interfaces: networkInterfacesProvider
        ) {
            throw DeviceModelEndpointsError.badRequest(tailscaleRefusal)
        }

        let normalizedBase = Self.stripTrailingSlash(validation.url.absoluteString)
        guard let modelsURL = URL(string: "\(normalizedBase)/models") else {
            throw DeviceModelEndpointsError.badRequest("Invalid endpoint base URL.")
        }

        // Resolve API key from request body first. Only fall back to a stored Keychain key when
        // endpointId names a saved custom endpoint (never a built-in provider id) whose saved
        // base URL has the same scheme, host, and port as the probe URL; otherwise send no key.
        let explicitKey = request.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKey: String?
        if let explicitKey, !explicitKey.isEmpty {
            resolvedKey = explicitKey
        } else if let endpointId = request.endpointId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !endpointId.isEmpty,
                  !Self.reservedIds.contains(endpointId),
                  let savedEndpoint = endpointStore.get(id: endpointId),
                  let savedURL = URL(string: savedEndpoint.baseUrl),
                  Self.sameOrigin(savedURL, validation.url),
                  case .apiKey(let storedKey)? = try? credentialStore.read(for: endpointId) {
            resolvedKey = storedKey
        } else {
            resolvedKey = nil
        }

        var urlRequest = URLRequest(url: modelsURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = Self.probeTimeoutSeconds
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let resolvedKey, !resolvedKey.isEmpty {
            switch request.api {
            case .openAICompletions:
                urlRequest.setValue("Bearer \(resolvedKey)", forHTTPHeaderField: "Authorization")
            case .anthropicMessages:
                urlRequest.setValue(resolvedKey, forHTTPHeaderField: "x-api-key")
                urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
        } else if request.api == .anthropicMessages {
            urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }

        let (data, httpResponse): (Data, HTTPURLResponse)
        do {
            if let probeFetcher {
                (data, httpResponse) = try await probeFetcher(urlRequest, validation.normalizedHost)
            } else {
                (data, httpResponse) = try await performLiveProbe(
                    request: urlRequest,
                    normalizedHost: validation.normalizedHost
                )
            }
        } catch let error as DeviceModelEndpointsError {
            throw error
        } catch {
            throw DeviceModelEndpointsError.badGateway("Could not reach endpoint: \(error.localizedDescription)")
        }

        guard (200 ... 299).contains(httpResponse.statusCode) else {
            let detail: String
            switch httpResponse.statusCode {
            case 401, 403:
                detail = "Endpoint rejected authentication (HTTP \(httpResponse.statusCode)). Check the API key."
            case 404:
                detail = "Endpoint did not serve /models (HTTP 404). You can still enter model IDs manually."
            default:
                detail = "Endpoint returned HTTP \(httpResponse.statusCode)."
            }
            throw DeviceModelEndpointsError.badGateway(detail)
        }

        guard data.count <= Self.probeMaxResponseBytes else {
            throw DeviceModelEndpointsError.badGateway("Endpoint response exceeded 1 MB limit.")
        }

        let modelIds = Self.parseModelIds(from: data)
        let destKind: ModelDestination.Kind = validation.destinationKind == .network ? .network : .cloud
        return ProbeModelEndpointResponse(
            modelIds: modelIds,
            destination: ModelDestination(kind: destKind, name: validation.normalizedHost)
        )
    }

    // MARK: - HTTP Route Dispatch

    func handle(
        method: String,
        path: String,
        body: Data? = nil
    ) async -> DeviceHostRouteResponse? {
        let cleanPath = DeviceHostRoutePath.stripQuery(from: path)
        guard cleanPath == "/model-endpoints" || cleanPath.hasPrefix("/model-endpoints/") else {
            return nil
        }

        let upperMethod = method.uppercased()
        do {
            if cleanPath == "/model-endpoints", upperMethod == "GET" {
                let endpoints = try listEndpoints()
                return .json(ModelEndpointsListResponse(endpoints: endpoints))
            }

            if cleanPath == "/model-endpoints/probe", upperMethod == "POST" {
                let request = try Self.decodeBody(ProbeModelEndpointRequest.self, from: body)
                let response = try await probe(request)
                return .json(response)
            }

            if let rawSegment = Self.singleSegmentAfterPrefix(cleanPath) {
                guard let id = rawSegment.removingPercentEncoding else {
                    throw DeviceModelEndpointsError.badRequest("Invalid endpoint id.")
                }
                if upperMethod == "PUT" {
                    let request = try Self.decodeBody(PutModelEndpointRequest.self, from: body)
                    let endpoint = try await putEndpoint(id: id, request: request)
                    return .json(ModelEndpointResponse(endpoint: endpoint))
                }
                if upperMethod == "DELETE" {
                    try await deleteEndpoint(id: id)
                    return .json(OKResponse(ok: true))
                }
            }

            return nil
        } catch let error as DeviceModelEndpointsError {
            return .error(statusCode: error.statusCode, message: error.localizedDescription)
        } catch {
            return .error(statusCode: 500, message: "Internal error")
        }
    }

    // MARK: - Live Probe Session

    private func performLiveProbe(
        request: URLRequest,
        normalizedHost: String
    ) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.probeTimeoutSeconds
        config.timeoutIntervalForResource = Self.probeTimeoutSeconds
        config.httpCookieStorage = nil
        config.urlCache = nil

        let activeRoute = proxyRouteProvider?(normalizedHost)
        let activeProxyCacheKey: String?
        if let activeRoute, !activeRoute.proxyConfigurations.isEmpty {
            config.proxyConfigurations = activeRoute.proxyConfigurations
            activeProxyCacheKey = activeRoute.cacheKey
        } else {
            activeProxyCacheKey = nil
        }

        let delegate = ProbeSessionDelegate(
            activeProxyCacheKey: activeProxyCacheKey,
            maxResponseBytes: Self.probeMaxResponseBytes,
            proxyRouteProvider: proxyRouteProvider,
            networkInterfacesProvider: networkInterfacesProvider
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return try await delegate.run(request: request, on: session)
    }

    static func normalizedHost(from baseUrl: String) -> String? {
        guard let url = URL(string: baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              let rawHost = url.host(percentEncoded: false) else {
            return nil
        }
        let normalized = PiEndpointURLPolicy.normalizeHost(rawHost)
        return normalized.isEmpty ? nil : normalized
    }

    static func didChangeHost(from oldBaseUrl: String, to newBaseUrl: String) -> Bool {
        guard let oldHost = normalizedHost(from: oldBaseUrl),
              let newHost = normalizedHost(from: newBaseUrl) else {
            return oldBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                != newBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return oldHost != newHost
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int?) {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
            let host = url.host(percentEncoded: false).map(PiEndpointURLPolicy.normalizeHost) ?? ""
            return (scheme, host, port)
        }
        let a = origin(first)
        let b = origin(second)
        return a.0 == b.0 && !a.1.isEmpty && a.1 == b.1 && a.2 == b.2
    }

    // MARK: - Validation & Parsing Helpers

    static func validateEndpointId(_ raw: String) throws -> String {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty, id.count <= maxEndpointIdLength else {
            throw DeviceModelEndpointsError.badRequest("Endpoint id must be 1–\(maxEndpointIdLength) characters.")
        }
        guard !reservedIds.contains(id) else {
            throw DeviceModelEndpointsError.badRequest("Endpoint id \"\(id)\" is reserved.")
        }
        let validChars = id.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || scalar == "-" || scalar == "_" || scalar == "."
        }
        guard validChars, let first = id.unicodeScalars.first,
              (first.value >= 0x61 && first.value <= 0x7A) || (first.value >= 0x30 && first.value <= 0x39) else {
            throw DeviceModelEndpointsError.badRequest(
                "Endpoint id must start with a letter or digit and use only letters, digits, '-', '_', or '.'."
            )
        }
        return id
    }

    private static func validateAndNormalizeBaseURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch PiEndpointURLPolicy.validate(urlString: trimmed) {
        case .success(let validated):
            return stripTrailingSlash(validated.url.absoluteString)
        case .failure(let failure):
            throw DeviceModelEndpointsError.badRequest(failure.message)
        }
    }

    private static func validateModels(_ rawModels: [ModelEndpointModel]) throws -> [ModelEndpointModel] {
        var seen: Set<String> = []
        var result: [ModelEndpointModel] = []
        for entry in rawModels {
            let modelId = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modelId.isEmpty else {
                throw DeviceModelEndpointsError.badRequest("Model id cannot be empty.")
            }
            if let ctx = entry.contextWindow, ctx <= 0 {
                throw DeviceModelEndpointsError.badRequest("Model \(modelId) contextWindow must be positive.")
            }
            if let maxTokens = entry.maxTokens, maxTokens <= 0 {
                throw DeviceModelEndpointsError.badRequest("Model \(modelId) maxTokens must be positive.")
            }
            if seen.insert(modelId).inserted {
                let trimmedName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(ModelEndpointModel(
                    id: modelId,
                    name: (trimmedName?.isEmpty == false) ? trimmedName : nil,
                    contextWindow: entry.contextWindow,
                    maxTokens: entry.maxTokens,
                    reasoning: entry.reasoning
                ))
            }
        }
        guard !result.isEmpty else {
            throw DeviceModelEndpointsError.badRequest("Add at least one model ID.")
        }
        return result
    }

    static func parseModelIds(from data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        func extractIds(from array: [Any]) -> [String] {
            var seen: Set<String> = []
            var out: [String] = []
            for element in array {
                let rawId: String?
                if let str = element as? String {
                    rawId = str
                } else if let obj = element as? [String: Any], let id = obj["id"] as? String {
                    rawId = id
                } else {
                    rawId = nil
                }
                if let trimmed = rawId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmed.isEmpty,
                   seen.insert(trimmed).inserted {
                    out.append(trimmed)
                }
            }
            return out
        }

        if let dict = root as? [String: Any] {
            if let dataArray = dict["data"] as? [Any] {
                return extractIds(from: dataArray)
            }
            if let modelsArray = dict["models"] as? [Any] {
                return extractIds(from: modelsArray)
            }
        } else if let topArray = root as? [Any] {
            return extractIds(from: topArray)
        }
        return []
    }

    private static func stripTrailingSlash(_ value: String) -> String {
        var result = value
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private struct OKResponse: Encodable {
        let ok: Bool
    }

    private static func decodeBody<T: Decodable>(_ type: T.Type, from data: Data?) throws -> T {
        let payload = data.flatMap { $0.isEmpty ? nil : $0 } ?? Data("{}".utf8)
        guard let decoded = try? JSONDecoder().decode(type, from: payload) else {
            throw DeviceModelEndpointsError.badRequest("Invalid request body.")
        }
        return decoded
    }

    private static func singleSegmentAfterPrefix(_ path: String) -> String? {
        let prefix = "/model-endpoints/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = path.dropFirst(prefix.count)
        guard !remainder.isEmpty, !remainder.contains("/") else { return nil }
        return String(remainder)
    }
}

/// Enforces `PiEndpointURLPolicy`, redirect route checks, auth stripping on cross-origin redirects,
/// and a hard response body byte cap during live endpoint probing.
private final class ProbeSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let activeProxyCacheKey: String?
    private let maxResponseBytes: Int
    private let proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?
    private let networkInterfacesProvider: @Sendable () -> [PiNetworkInterfaceAddress]
    private let lock = NSLock()
    private var didRejectRedirect = false
    private var didExceedSizeLimit = false
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var activeTask: URLSessionDataTask?

    init(
        activeProxyCacheKey: String?,
        maxResponseBytes: Int,
        proxyRouteProvider: (@Sendable (_ host: String) -> PiRuntimeProxyRoute?)?,
        networkInterfacesProvider: @escaping @Sendable () -> [PiNetworkInterfaceAddress]
    ) {
        self.activeProxyCacheKey = activeProxyCacheKey
        self.maxResponseBytes = maxResponseBytes
        self.proxyRouteProvider = proxyRouteProvider
        self.networkInterfacesProvider = networkInterfacesProvider
    }

    func run(request: URLRequest, on session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                lock.withLock {
                    self.continuation = continuation
                    self.activeTask = task
                }
                task.resume()
            }
        } onCancel: { [weak self] in
            let task = self?.lock.withLock { self?.activeTask }
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url,
              case .success(let validated) = PiEndpointURLPolicy.validate(target) else {
            lock.withLock { didRejectRedirect = true }
            completionHandler(nil)
            return
        }
        let nextRoute = proxyRouteProvider?(validated.normalizedHost)
        let nextProxyKey = (nextRoute?.proxyConfigurations.isEmpty == false) ? nextRoute?.cacheKey : nil
        if nextProxyKey != activeProxyCacheKey {
            lock.withLock { didRejectRedirect = true }
            completionHandler(nil)
            return
        }
        let nextRoutedOverTailscale = (nextRoute?.routesOverTailscale == true) && (nextRoute?.proxyConfigurations.isEmpty == false)
        if PiEndpointURLPolicy.verifyTailscaleTransport(
            for: validated,
            routedOverEmbeddedTailnet: nextRoutedOverTailscale,
            interfaces: networkInterfacesProvider
        ) != nil {
            lock.withLock { didRejectRedirect = true }
            completionHandler(nil)
            return
        }
        var sanitized = request
        if let original = task.originalRequest?.url, !DeviceModelEndpointsHandler.sameOrigin(original, target) {
            for name in (sanitized.allHTTPHeaderFields ?? [:]).keys {
                let lowered = name.lowercased()
                if lowered == "authorization" || lowered == "x-api-key" {
                    sanitized.setValue(nil, forHTTPHeaderField: name)
                }
            }
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(maxResponseBytes) {
            lock.withLock { didExceedSizeLimit = true }
            completionHandler(.cancel)
            return
        }
        lock.withLock {
            self.response = response as? HTTPURLResponse
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflowed: Bool = lock.withLock {
            if didExceedSizeLimit || buffer.count + data.count > maxResponseBytes {
                didExceedSizeLimit = true
                return true
            }
            buffer.append(data)
            return false
        }
        if overflowed {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, rejected, exceeded, httpResponse, data) = lock.withLock {
            let cont = self.continuation
            self.continuation = nil
            self.activeTask = nil
            return (cont, didRejectRedirect, didExceedSizeLimit, response, buffer)
        }
        guard let continuation else { return }
        if rejected {
            continuation.resume(throwing: DeviceModelEndpointsError.badGateway("Endpoint redirected to an unsupported URL."))
            return
        }
        if exceeded {
            continuation.resume(throwing: DeviceModelEndpointsError.badGateway("Endpoint response exceeded 1 MB limit."))
            return
        }
        if let error {
            continuation.resume(throwing: error)
            return
        }
        guard let httpResponse else {
            continuation.resume(throwing: DeviceModelEndpointsError.badGateway("Endpoint returned a non-HTTP response."))
            return
        }
        continuation.resume(returning: (data, httpResponse))
    }
}
