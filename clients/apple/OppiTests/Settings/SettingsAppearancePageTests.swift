import Testing
@testable import Oppi

@Suite("Settings appearance page")
@MainActor
struct SettingsAppearancePageTests {
    @Test("Custom Themes shows only where the server has theme files")
    func customThemesSection() {
        let root = makeTestAppRoot()
        let connection = root.windowConnectionOrStandIn
        connection.setSplitStreamCapabilitiesForTesting()
        let page = SettingsAppearanceViewController(root: root)
        func isOffered() -> Bool { page.sections().contains { $0.id == .custom } }
        #expect(isOffered())

        connection.serverCapabilities?.places = .init(version: 2)
        #expect(!isOffered())
    }
}
