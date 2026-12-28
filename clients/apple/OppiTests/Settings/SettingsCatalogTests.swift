import Foundation
import Testing
@testable import Oppi

@Suite("Settings catalog")
struct SettingsCatalogTests {
    @Test("Every setting has its own id, and no two settings share a place in storage")
    func identitiesAreUnique() {
        let ids = SettingsCatalog.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        let places = SettingsCatalog.all.map { "\($0.storage)|\($0.key)" }
        #expect(Set(places).count == places.count)
    }

    @Test("A setting's scope follows its storage and the names it is shown under")
    func scopeFollowsStorage() {
        #expect(SettingStorage.device(perServer: false).scope(serverName: "mac-studio", workspaceName: nil) == .device)
        #expect(SettingStorage.device(perServer: true).scope(serverName: "mac-studio", workspaceName: nil) == .deviceOnServer("mac-studio"))
        #expect(SettingStorage.server(.serverMetrics, revisioned: true).scope(serverName: "mac-studio", workspaceName: nil) == .server("mac-studio"))
        #expect(SettingStorage.workspace(field: "name").scope(serverName: "mac-studio", workspaceName: "oppi") == .workspace("oppi"))
        #expect(SettingStorage.deviceOnServer(.serverMetrics, field: "x").scope(serverName: "mac-studio", workspaceName: nil) == .deviceOnServer("mac-studio"))
        #expect(SettingStorage.piOwned(.serverMetrics, level: .global).scope(serverName: "mac-studio", workspaceName: nil) == .server("mac-studio"))
    }

    /// The size setting covers the session list and the Agents list. Not every
    /// server has Agents, so its footer names neither, and it stays on the key and the page it already had: a rename is not a
    /// migration.
    @Test("Icon Size speaks of lists in general, and keeps its stored place")
    func iconSizeNamesNoList() throws {
        let setting = SettingsCatalog.sessionIconSize
        #expect(setting.id == "settings.sessionRows.iconSize")
        #expect(setting.key == AppPreferenceStore.Appearance.sessionIconSizeKey)
        #expect(setting.copy.title == "Icon Size")
        let footer = try #require(setting.copy.footer)
        #expect(footer.contains("icons in lists"))
        #expect(!footer.contains("Agent"))
    }
}
