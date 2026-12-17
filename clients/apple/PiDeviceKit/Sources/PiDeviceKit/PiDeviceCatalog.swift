import Foundation

/// One model entry from a bundled `@earendil-works/pi-ai` provider catalog (`<provider>-models.json`),
/// generated alongside `pi-device.js` by `scripts/build-bundle.ts` so the app's model picker
/// stays locked to the exact models the bundled runtime can run.
public struct PiDeviceCatalogModel: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let provider: String
    public let contextWindow: Int
    public let thinkingLevels: [String]?

    public init(
        id: String,
        name: String,
        provider: String,
        contextWindow: Int,
        thinkingLevels: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.contextWindow = contextWindow
        self.thinkingLevels = thinkingLevels
    }
}

/// Bundled provider catalogs shipped inside `PiDeviceKit`.
public enum PiDeviceCatalog {
    public enum Failure: Error, CustomStringConvertible {
        case missingCatalog(String)

        public var description: String {
            switch self {
            case .missingCatalog(let resource):
                "\(resource).json is missing from PiDeviceKit resources"
            }
        }
    }

    /// Built-in provider ids whose model catalogs ship inside `PiDeviceKit`.
    public static let builtInProviderIds: [String] = ["anthropic", "openai", "openrouter"]

    /// Provider ids reserved by the runtime and endpoint routes (`builtInProviderIds`, plus
    /// `"faux"` and `"probe"`). Custom endpoints must never claim these ids.
    public static let reservedCustomEndpointIds: Set<String> = Set(builtInProviderIds).union(["faux", "probe"])

    /// Default on-device Anthropic model (the bundled catalog's newest Sonnet).
    public static let defaultAnthropicModelId = "claude-sonnet-5-5"

    /// Default on-device OpenAI model (Pi's own default for the provider).
    public static let defaultOpenAIModelId = "gpt-6.2-sol"

    /// Default on-device OpenRouter model (an Anthropic Sonnet from the bundled catalog,
    /// not a floating `~...-latest` alias).
    public static let defaultOpenRouterModelId = "anthropic/claude-sonnet-5.5"

    private struct CatalogFile: Decodable {
        let models: [PiDeviceCatalogModel]
    }

    /// Loads the bundled catalog for a single built-in provider (`<providerId>-models.json`).
    public static func models(forProvider providerId: String) throws -> [PiDeviceCatalogModel] {
        let resource = "\(providerId)-models"
        guard let url = Bundle.module.url(forResource: resource, withExtension: "json") else {
            throw Failure.missingCatalog(resource)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CatalogFile.self, from: data).models
    }

    /// Loads bundled catalogs across the given built-in providers, in order.
    public static func allModels(
        forProviders providerIds: [String] = builtInProviderIds
    ) throws -> [PiDeviceCatalogModel] {
        try providerIds.flatMap { try models(forProvider: $0) }
    }

    public static func anthropicModels() throws -> [PiDeviceCatalogModel] {
        try models(forProvider: "anthropic")
    }

    public static func openrouterModels() throws -> [PiDeviceCatalogModel] {
        try models(forProvider: "openrouter")
    }
}
