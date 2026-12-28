import Foundation

/// What the Models sheet lists and saves when a host keeps each person's short list (`capabilities.modelList`).
enum ModelPickerListPolicy {
    enum ProviderChoice: Equatable {
        case all
        case none
        case some
    }

    /// No query lists the short list, with the model in use always shown; editing lists every model; searching finds
    /// every model (the hidden ones are marked by the sheet) and sorts by score.
    static func listed(
        _ models: [ModelInfo],
        query: String,
        editing: Bool,
        currentModel: String?
    ) -> [ModelInfo] {
        guard query.isEmpty, !editing else { return models }
        return models.filter { $0.shown || ModelCatalogLookup.matches(currentModel, model: $0) }
    }

    /// Models checked when Edit opens: the ones the short list keeps. Without a list, every model.
    static func initialChoice(_ models: [ModelInfo]) -> Set<String> {
        Set(models.filter(\.shown).map(ModelCatalogLookup.fullID))
    }

    /// One provider's state for the edit-mode header: "All", "None" or some.
    static func state(of providerModels: [ModelInfo], chosen: Set<String>) -> ProviderChoice {
        let ids = providerModels.map(ModelCatalogLookup.fullID)
        let count = ids.filter(chosen.contains).count
        if count == 0 { return .none }
        if count == ids.count { return .all }
        return .some
    }

    /// Tapping a provider in Edit: all of it checked unless it was all, then none.
    static func toggleAll(providerModels: [ModelInfo], chosen: Set<String>) -> Set<String> {
        let ids = providerModels.map(ModelCatalogLookup.fullID)
        let wasAll = !ids.isEmpty && ids.allSatisfy(chosen.contains)
        var next = chosen
        if wasAll {
            for id in ids { next.remove(id) }
        } else {
            next.formUnion(ids)
        }
        return next
    }

    /// What Done sends of each provider listed: all of it, or the ids of the checked models.
    static func savedList(_ chosen: Set<String>, models: [ModelInfo]) -> [String: APIClient.ShownModels] {
        Dictionary(grouping: models, by: \.provider).mapValues { models in
            state(of: models, chosen: chosen) == .all
                ? .all
                : .only(models.map(ModelCatalogLookup.fullID).filter(chosen.contains))
        }
    }

    /// Whether the sheet has a short list to show all of.
    static func hasShortList(_ models: [ModelInfo]) -> Bool {
        models.contains { !$0.shown }
    }

    /// Whether a model found by search is outside the short list and marked so; the model in use is never hidden.
    static func marksHidden(_ model: ModelInfo, editing: Bool, currentModel: String?) -> Bool {
        !editing && !model.shown && !ModelCatalogLookup.matches(currentModel, model: model)
    }
}
