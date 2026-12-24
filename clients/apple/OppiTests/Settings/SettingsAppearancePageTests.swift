import Testing
@testable import Oppi

@Suite("Settings appearance page")
@MainActor
struct SettingsAppearancePageTests {
    @Test("Custom Themes offers to describe a theme only where a session can write one")
    func customThemesFooter() throws {
        let root = makeTestAppRoot()
        let connection = root.windowConnectionOrStandIn
        connection.setSplitStreamCapabilitiesForTesting()
        let page = SettingsAppearanceViewController(root: root)
        func footer() throws -> String { try #require(page.sections().first { $0.id == .custom }?.footer) }
        #expect(try footer().contains("describe a new one"))

        connection.serverCapabilities?.places = .init(version: 2)
        #expect(try !footer().contains("describe"))
        #expect(try footer().hasPrefix("Import themes from your server. Themes are JSON files"))
    }
}
