import Foundation

/// One model entry from the bundled `@earendil-works/pi-ai` catalog (`anthropic-models.json`),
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
        case missingCatalog

        public var description: String {
            switch self {
            case .missingCatalog:
                "anthropic-models.json is missing from PiDeviceKit resources"
            }
        }
    }

    /// Default on-device Anthropic model (the bundled catalog's newest Sonnet).
    public static let defaultAnthropicModelId = "claude-sonnet-5-5"

    private struct CatalogFile: Decodable {
        let models: [PiDeviceCatalogModel]
    }

    public static func anthropicModels() throws -> [PiDeviceCatalogModel] {
        guard let url = Bundle.module.url(forResource: "anthropic-models", withExtension: "json") else {
            throw Failure.missingCatalog
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CatalogFile.self, from: data).models
    }
}
