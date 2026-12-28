import Foundation

/// Finds a model by the id the app has, or by one the server says the model had before (`ModelInfo.formerIds`).
enum ModelCatalogLookup {
    static func fullID(_ model: ModelInfo) -> String {
        model.id.hasPrefix("\(model.provider)/") ? model.id : "\(model.provider)/\(model.id)"
    }

    static func model(matching id: String?, in models: [ModelInfo]) -> ModelInfo? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return models.first { $0.id == trimmed || fullID($0) == trimmed }
            ?? models.first { $0.formerIds.contains(trimmed) }
    }

    /// The id to send and compare: the model's current id when `id` names one, now or before.
    static func canonicalID(_ id: String?, in models: [ModelInfo]) -> String? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return model(matching: trimmed, in: models).map(fullID) ?? trimmed
    }

    /// Whether `current` names `model`, now or before.
    static func matches(_ current: String?, model: ModelInfo) -> Bool {
        Self.model(matching: current, in: [model]) != nil
    }
}
