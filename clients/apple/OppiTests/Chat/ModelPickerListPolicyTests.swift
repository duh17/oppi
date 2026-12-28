import Foundation
import os
import Testing
import UIKit
@testable import Oppi

private struct EditListState: Sendable {
    var hidden: Set<String>
    var bodies: [Data] = []
}

private struct EditListCatalog: Encodable, Sendable {
    let models: [ModelInfo]
}

private nonisolated func editListRoutes(
    state: OSAllocatedUnfairLock<EditListState>,
    catalog: [ModelInfo]
) -> TestURLProtocol.RouteScope {
    TestURLProtocol.routeScope(mockPageRoutes { request in
        guard let path = request.url?.path else { return nil }
        switch (request.httpMethod ?? "GET", path) {
        case ("GET", "/models"):
            let hidden = state.withLock { $0.hidden }
            let models = catalog.map { model in
                ModelInfo(
                    id: model.id, name: model.name, provider: model.provider,
                    contextWindow: model.contextWindow, providerName: model.providerName,
                    shown: !hidden.contains(ModelSwitchPolicy.fullModelID(for: model))
                )
            }
            return try mockJSONResponse(encoding: EditListCatalog(models: models), for: request)
        case ("PUT", "/models/shown"):
            let body = request.sentBody
            let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let providers = object?["providers"] as? [String: Any] ?? [:]
            let hidden = catalog.filter { model in
                guard let kept = providers[model.provider] as? [String] else { return false }
                return !kept.contains(ModelSwitchPolicy.fullModelID(for: model))
            }.map(ModelSwitchPolicy.fullModelID(for:))
            state.withLock { state in
                state.bodies.append(body)
                state.hidden = Set(hidden)
            }
            return try mockJSONResponse(json: #"{"ok":true}"#, for: request)
        case ("GET", "/provider-auth/status"):
            return try mockJSONResponse(json: #"{"providers":[]}"#, for: request)
        case ("GET", "/server/provider-quotas"):
            return try mockJSONResponse(json: #"{"providers":[],"fetchedAt":0}"#, for: request)
        default:
            return nil
        }
    })
}

@Suite("Model picker list policy")
struct ModelPickerListPolicyTests {
    private static func model(_ id: String, provider: String, shown: Bool = true, formerIds: [String] = []) -> ModelInfo {
        ModelInfo(id: id, name: id, provider: provider, contextWindow: 128_000, shown: shown, formerIds: formerIds)
    }

    @Test func onlyAnIDTheServerNamesFindsAModelByItsOldID() {
        let models = [
            Self.model("openrouter/openai/gpt-oss-120b", provider: "openrouter"),
            Self.model("omlx/gpt-oss-120b", provider: "omlx", formerIds: ["compatible-endpoint/gpt-oss-120b"]),
            Self.model("meadow/gpt-oss-120b", provider: "meadow", formerIds: ["compatible-endpoint-2/gpt-oss-120b"]),
        ]
        #expect(ModelCatalogLookup.model(matching: "compatible-endpoint/gpt-oss-120b", in: models)?.id == "omlx/gpt-oss-120b")
        #expect(ModelCatalogLookup.canonicalID("compatible-endpoint-2/gpt-oss-120b", in: models) == "meadow/gpt-oss-120b")
        #expect(models.map { ModelCatalogLookup.matches("compatible-endpoint/gpt-oss-120b", model: $0) } == [false, true, false])
        // An older plugin names no old ids: nothing is guessed.
        let older = [models[0], Self.model("compatible-endpoint/muse-1", provider: "compatible-endpoint"), Self.model("compatible-endpoint-2/muse-1", provider: "compatible-endpoint-2")]
        #expect(ModelCatalogLookup.model(matching: "compatible-endpoint/gpt-oss-120b", in: older) == nil)
        #expect(ModelCatalogLookup.canonicalID("compatible-endpoint/gpt-oss-120b", in: older) == "compatible-endpoint/gpt-oss-120b")
        #expect(older.map { ModelCatalogLookup.matches("compatible-endpoint/muse-1", model: $0) } == [false, true, false])
    }

    @Test func theListShowsOnlyTheShortListAndAlwaysTheModelInUse() {
        let shown = Self.model("omlx/muse-1", provider: "omlx")
        let hidden = Self.model("omlx/qwen3-32b", provider: "omlx", shown: false, formerIds: ["compatible-endpoint/qwen3-32b"])
        let models = [shown, hidden]
        #expect(ModelPickerListPolicy.listed(models, query: "", editing: false, currentModel: "omlx/muse-1").map(\.id) == ["omlx/muse-1"])
        #expect(ModelPickerListPolicy.listed(models, query: "", editing: false, currentModel: "compatible-endpoint/qwen3-32b").map(\.id) == ["omlx/muse-1", "omlx/qwen3-32b"])
        #expect(ModelPickerListPolicy.listed(models, query: "qwen", editing: false, currentModel: "omlx/muse-1").map(\.id) == ["omlx/muse-1", "omlx/qwen3-32b"])
        #expect(ModelPickerListPolicy.listed(models, query: "", editing: true, currentModel: "omlx/muse-1").map(\.id) == ["omlx/muse-1", "omlx/qwen3-32b"])
        #expect(ModelPickerListPolicy.marksHidden(hidden, editing: false, currentModel: "omlx/muse-1"))
        #expect(ModelPickerListPolicy.marksHidden(hidden, editing: true, currentModel: "omlx/muse-1") == false)
        // The model in use is never marked hidden, even when left out of the list.
        #expect(ModelPickerListPolicy.marksHidden(hidden, editing: false, currentModel: "omlx/qwen3-32b") == false)
        #expect(ModelPickerListPolicy.marksHidden(hidden, editing: false, currentModel: "compatible-endpoint/qwen3-32b") == false)
        #expect(ModelPickerListPolicy.hasShortList(models))
        #expect(ModelPickerListPolicy.hasShortList([shown]) == false)
    }

    @Test func editChecksModelsAndEachProviderTogglesAllOrNone() {
        let models = [
            Self.model("omlx/muse-1", provider: "omlx"),
            Self.model("omlx/qwen3-32b", provider: "omlx", shown: false),
            Self.model("faux/faux-1", provider: "faux"),
            Self.model("faux/faux-thinking", provider: "faux", shown: false),
        ]
        var chosen = ModelPickerListPolicy.initialChoice(models)
        #expect(chosen == ["omlx/muse-1", "faux/faux-1"])
        let omlx = Array(models.prefix(2))
        let faux = Array(models.suffix(2))
        #expect(ModelPickerListPolicy.state(of: omlx, chosen: chosen) == .some)
        #expect(ModelPickerListPolicy.state(of: faux, chosen: chosen) == .some)
        chosen = ModelPickerListPolicy.toggleAll(providerModels: omlx, chosen: chosen)
        #expect(ModelPickerListPolicy.state(of: omlx, chosen: chosen) == .all)
        chosen = ModelPickerListPolicy.toggleAll(providerModels: omlx, chosen: chosen)
        #expect(ModelPickerListPolicy.state(of: omlx, chosen: chosen) == .none)
        chosen = ModelPickerListPolicy.toggleAll(providerModels: faux, chosen: chosen)
        #expect(ModelPickerListPolicy.state(of: faux, chosen: chosen) == .all)
        // A provider checked whole is saved so, not as the models it has today.
        chosen.formUnion(omlx.map(ModelCatalogLookup.fullID))
        #expect(ModelPickerListPolicy.savedList(chosen, models: models) == ["omlx": .all, "faux": .all])
        chosen.remove("omlx/qwen3-32b")
        #expect(ModelPickerListPolicy.savedList(chosen, models: models) == ["omlx": .only(["omlx/muse-1"]), "faux": .all])
        // Only what the sheet listed.
        #expect(ModelPickerListPolicy.savedList([], models: omlx) == ["omlx": .only([])])
    }

    @Test func savingSendsAllOrTheCheckedIDsOfEachProvider() async throws {
        let bodies = OSAllocatedUnfairLock<[String]>(initialState: [])
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/models/shown", request.httpMethod == "PUT" else { return nil }
            bodies.withLock { $0.append(String(decoding: request.sentBody, as: UTF8.self)) }
            return try mockJSONResponse(json: #"{"ok":true}"#, for: request)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "models.test")
        try await client.setShownModels(["omlx": .only(["omlx/muse-1"]), "faux": .all, "meadow": .only([])])
        let sent = bodies.withLock { $0 }
        #expect(sent.count == 1)
        let body = try #require(JSONSerialization.jsonObject(with: Data(sent[0].utf8)) as? NSDictionary)
        #expect(body == ["providers": ["omlx": ["omlx/muse-1"], "faux": "all", "meadow": []]] as NSDictionary)
    }

    @MainActor
    @Test func editChecksModelsAndDoneSavesTheShortList() async throws {
        let catalog = [
            ModelInfo(id: "omlx/muse-1", name: "Muse 1", provider: "omlx", contextWindow: 128_000, providerName: "omlx"),
            ModelInfo(id: "omlx/qwen3-32b", name: "Qwen3 32B", provider: "omlx", contextWindow: 32_768, providerName: "omlx"),
            ModelInfo(id: "faux/faux-1", name: "Faux 1", provider: "faux", contextWindow: 8_000),
        ]
        let state = OSAllocatedUnfairLock(initialState: EditListState(hidden: ["omlx/qwen3-32b"]))
        let routes = editListRoutes(state: state, catalog: catalog)
        defer { routes.end() }

        let chatState = ChatSessionState()
        chatState.cachedModels = catalog.map { model in
            ModelInfo(
                id: model.id, name: model.name, provider: model.provider,
                contextWindow: model.contextWindow, providerName: model.providerName,
                shown: model.id != "omlx/qwen3-32b"
            )
        }
        let client = makeTestURLProtocolClient(host: "models-edit.test")
        let picker = ModelPickerViewController(
            currentModel: "omlx/muse-1",
            chatState: chatState,
            apiClient: { client },
            onSelect: { _ in },
            onSetDefault: nil,
            canEditModelList: true
        )
        let window = makeSceneWindow()
        window.rootViewController = UINavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        func collectionView() -> UICollectionView? {
            Self.collectionView(in: picker.view)
        }
        func indexPath(ofRow id: String, in list: UICollectionView) -> IndexPath? {
            for cell in list.visibleCells where Self.view(withIdentifier: "model.picker.row.\(id)", in: cell) != nil {
                return list.indexPath(for: cell)
            }
            return nil
        }
        func header(_ fragment: String, in list: UICollectionView) -> ModelPickerHeaderView? {
            for indexPath in list.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
                if let header = list.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath) as? ModelPickerHeaderView,
                   header.accessibilityLabel?.contains(fragment) == true {
                    return header
                }
            }
            return nil
        }
        func hasShowAll(in list: UICollectionView) -> Bool {
            list.indexPathsForVisibleItems.contains { indexPath in
                guard let cell = list.cellForItem(at: indexPath) else { return false }
                return Self.view(withIdentifier: "model.picker.showAll", in: cell) != nil
            }
        }
        func settle() {
            picker.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            collectionView()?.layoutIfNeeded()
        }
        func pressBarButton() {
            guard let item = picker.navigationItem.rightBarButtonItem, let action = item.action else { return }
            UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle()
            guard let list = collectionView(), let edit = picker.navigationItem.rightBarButtonItem else { return false }
            // Listed by the server too: nothing replaces the models from here on.
            return chatState.modelsCacheReady && edit.title == "Edit" && indexPath(ofRow: "omlx/muse-1", in: list) != nil
        }, "the short list never showed")
        let list = try #require(collectionView())
        #expect(indexPath(ofRow: "omlx/qwen3-32b", in: list) == nil, "a hidden model shows before search")

        pressBarButton()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return picker.isEditing && list.indexPathsForSelectedItems?.count == 2
        }, "Edit never opened with the short list checked")

        let some = try #require(header("omlx, Some", in: list))
        #expect(some.accessibilityActivate())
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return list.indexPathsForSelectedItems?.count == 3 && header("omlx, All", in: list) != nil
        }, "the provider's All check never appeared")
        #expect(try #require(header("omlx, All", in: list)).accessibilityActivate())
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return list.indexPathsForSelectedItems?.count == 1 && header("omlx, None", in: list) != nil
        }, "the provider's None check never appeared")

        let muse = try #require(indexPath(ofRow: "omlx/muse-1", in: list))
        list.selectItem(at: muse, animated: false, scrollPosition: [])
        picker.collectionView(list, didSelectItemAt: muse)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return list.indexPathsForSelectedItems?.count == 2 && header("omlx, Some", in: list) != nil
        }, "checking one model again never updated the provider")

        // A sign-in that is listed only now: it comes checked, and Done saves it so.
        chatState.cachedModels.append(ModelInfo(id: "meadow/clover", name: "Clover", provider: "meadow", contextWindow: 8_000, providerName: "meadow"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return list.indexPathsForSelectedItems?.count == 3 && header("meadow, All", in: list) != nil
        }, "a provider that came during Edit is not checked")

        pressBarButton()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle()
            return !picker.isEditing && state.withLock { $0.bodies.count } == 1
        }, "Done never saved and closed Edit")
        let savedBody = try #require(state.withLock { $0.bodies.first })
        let saved = try #require(JSONSerialization.jsonObject(with: savedBody) as? NSDictionary)
        #expect(saved == ["providers": ["omlx": ["omlx/muse-1"], "faux": "all", "meadow": "all"]] as NSDictionary)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            guard let list = collectionView() else { return false }
            return hasShowAll(in: list)
                && indexPath(ofRow: "omlx/qwen3-32b", in: list) == nil
                && indexPath(ofRow: "omlx/muse-1", in: list) != nil
        }, "the short list and Show All Models never showed")

        settle()
        let lastSection = list.numberOfSections - 1
        #expect(lastSection >= 0)
        let showAll = IndexPath(item: list.numberOfItems(inSection: lastSection) - 1, section: lastSection)
        let showAllCell = try #require(list.cellForItem(at: showAll))
        #expect(Self.view(withIdentifier: "model.picker.showAll", in: showAllCell) != nil)
        picker.collectionView(list, didSelectItemAt: showAll)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle()
            return !hasShowAll(in: list) && indexPath(ofRow: "omlx/qwen3-32b", in: list) != nil
        }, "Show All Models never showed the hidden ones")
        #expect(state.withLock { $0.bodies.count } == 1, "looking at all models changed the saved list")
        pressBarButton()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            settle()
            return picker.isEditing && list.indexPathsForSelectedItems?.count == 2
        }, "the saved list was not what Edit opened with")
    }

    private static func collectionView(in root: UIView) -> UICollectionView? {
        if let list = root as? UICollectionView { return list }
        for child in root.subviews {
            if let found = collectionView(in: child) { return found }
        }
        return nil
    }

    private static func view(withIdentifier identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews {
            if let found = view(withIdentifier: identifier, in: child) { return found }
        }
        return nil
    }

}
