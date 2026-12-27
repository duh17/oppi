import Foundation
import Testing
import UIKit
@testable import Oppi

/// Customize, the one screen every customizable bar uses, over the real page
/// and a `UserDefaults` suite of its own (the chat's top bar here): the rows are
/// the stored order, a switch and a drag write the layout the bar reads, and
/// Reset to Default shows only while the layout differs from the default.
@Suite("Bar Customize page", .serialized)
@MainActor
struct BarCustomizePageTests {
    private typealias Page = BarCustomizeViewController<ChatTopBarAction, Never>

    private func show(
        on defaults: UserDefaults,
        views: [PluginScreenSidebarEntry] = []
    ) async throws -> (page: Page, window: UIWindow) {
        let page = Page(surface: .chatTopBar(views: views, defaults: defaults))
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        #expect(await waitForMainActorCondition {
            page.view.layoutIfNeeded()
            return page.collectionView.visibleCells.count >= ChatTopBarAction.allCases.count + views.count
        }, "the page must draw a row for every button")
        return (page, window)
    }

    private func toggle(_ action: ChatTopBarAction, in page: Page) throws -> UISwitch {
        let cell = try #require(page.indexPath(for: .action(action)).flatMap { page.collectionView.cellForItem(at: $0) })
        let found = Self.switches(in: cell)
        #expect(found.count == 1, "\(action)'s row must carry one switch")
        let toggle = try #require(found.first)
        #expect(toggle.accessibilityIdentifier == "settings.chat.topBar.\(action.rawValue)")
        return toggle
    }

    private static func switches(in view: UIView) -> [UISwitch] {
        ((view as? UISwitch).map { [$0] } ?? []) + view.subviews.flatMap(switches)
    }

    private static func buttons(in view: UIView) -> [UIButton] {
        ((view as? UIButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
    }

    @Test("A switch and a drag write the layout; Reset to Default appears once it differs and brings the default back")
    func switchesAndDragsWriteTheLayoutAndResetRestoresIt() async throws {
        let defaults = try makeSettingsDefaults()
        let h = try await show(on: defaults)
        defer { hideTestWindow(h.window) }

        #expect(h.page.shownItems == ChatTopBarAction.allCases.map(Page.Row.action), "nothing saved reads as the default bar")
        #expect(!h.page.shownItems.contains(.reset), "the default bar offers no reset")
        #expect(try toggle(.context, in: h.page).isOn)

        let outline = try toggle(.outline, in: h.page)
        outline.isOn = true
        outline.sendActions(for: .valueChanged)
        var written = AppPreferences.ChatTopBar.layout(in: defaults)
        #expect(written.shown == [.outline, .context])
        #expect(written.order == ChatTopBarAction.allCases, "a switch must not move its row")

        // What the list calls when a drag on a handle drops the row.
        let dataSource = try #require(h.page.dataSource)
        let from = try #require(h.page.indexPath(for: .action(.terminal)))
        let to = try #require(h.page.indexPath(for: .action(.files)))
        dataSource.collectionView(h.page.collectionView, moveItemAt: from, to: to)
        written = AppPreferences.ChatTopBar.layout(in: defaults)
        #expect(written.order == [.terminal, .files, .git, .outline, .context])
        #expect(written.shown == [.outline, .context], "a drag must not change which buttons are on")

        #expect(await waitForMainActorCondition {
            h.page.updatePropertiesIfNeeded()
            return h.page.shownItems.contains(.reset)
        }, "a customized bar offers Reset to Default")
        let resetPath = try #require(h.page.indexPath(for: .reset))
        h.page.view.layoutIfNeeded()
        let resetCell = try #require(h.page.collectionView.cellForItem(at: resetPath))
        let reset = try #require(Self.buttons(in: resetCell).first { $0.accessibilityIdentifier == "settings.chat.topBar.reset" })
        reset.sendActions(for: .touchUpInside)
        #expect(AppPreferences.ChatTopBar.layout(in: defaults) == .defaultValue)
        #expect(defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey) == nil, "Reset forgets the saved layout")
        #expect(await waitForMainActorCondition {
            h.page.updatePropertiesIfNeeded()
            return !h.page.shownItems.contains(.reset) && h.page.shownItems.first == .action(.files)
        }, "the page reads the default back")
    }

    /// A plugin view is one more row, with its title and picture, off until
    /// switched on; Reset to Default puts it back at the end and off.
    @Test func aPluginsViewHasItsRowAndResetPutsItLastAndOff() async throws {
        let defaults = try makeSettingsDefaults()
        let almanac = try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(
            #"{"id":"acme.almanac","title":"Almanac","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","size":"wide","inMenu":true}"#.utf8
        ))
        let h = try await show(on: defaults, views: [almanac])
        defer { hideTestWindow(h.window) }
        let page = h.page
        #expect(page.shownItems.last == .action(.view("acme.almanac")), "the view sits at the end, where the layout places it")
        let path = try #require(page.indexPath(for: .action(.view("acme.almanac"))))
        page.view.layoutIfNeeded()
        let cell = try #require(page.collectionView.cellForItem(at: path))
        let content = try #require(cell.contentConfiguration as? UIListContentConfiguration)
        #expect(content.text == "Almanac")
        #expect(content.image != nil, "the row carries the view's picture")

        let viewToggle = try toggle(.view("acme.almanac"), in: page)
        #expect(!viewToggle.isOn, "a view the layout has never seen is off")
        viewToggle.isOn = true
        viewToggle.sendActions(for: .valueChanged)
        #expect(AppPreferences.ChatTopBar.layout(in: defaults).isShown(.view("acme.almanac")))
        #expect(await waitForMainActorCondition {
            page.updatePropertiesIfNeeded()
            return page.shownItems.contains(.reset)
        }, "Reset to Default appears once the view is switched on")

        let resetPath = try #require(page.indexPath(for: .reset))
        page.view.layoutIfNeeded()
        let resetCell = try #require(page.collectionView.cellForItem(at: resetPath))
        let reset = try #require(Self.buttons(in: resetCell).first { $0.accessibilityIdentifier == "settings.chat.topBar.reset" })
        reset.sendActions(for: .touchUpInside)
        #expect(defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey) == nil, "Reset forgets the saved layout")
        #expect(await waitForMainActorCondition {
            page.updatePropertiesIfNeeded()
            return !page.shownItems.contains(.reset)
                && page.shownItems.last == .action(.view("acme.almanac"))
        }, "the default bar puts the view back last")
        page.view.layoutIfNeeded()
        #expect(!(try toggle(.view("acme.almanac"), in: page).isOn), "and off")
    }

    /// Every bar's menu opens the one screen under the one word, so a person
    /// who learned it in the chat finds the same item on the reader's bar.
    @Test func everyBarOpensTheSameEditItemAndSheetTitle() {
        #expect(BarCustomizeEntry.title == "Edit")
        let item = BarCustomizeEntry.item(identifier: "menu.customize", opens: {})
        #expect(item.title == "Edit")
        #expect(item.accessibilityIdentifier == "menu.customize")
        #expect(item.image != nil, "the item carries its icon beside the other rows'")
        #expect(item.image?.isSymbolImage == true)
        #expect(BarSurface<ReaderBarAction>.readerBar().title == "Edit")
        #expect(BarSurface<ChatTopBarAction>.chatTopBar().title == "Edit")
    }

    /// The reader's sheet, opened from a bar on plain command output, lists the
    /// actions that bar can offer: no Outline, no Source or Preview, no Find. A
    /// switch writes its own row, and a row the sheet left out keeps the switch
    /// and place the person gave it.
    @Test func theReaderSheetListsOnlyWhatItsBarOffers() async throws {
        let defaults = try makeSettingsDefaults()
        let page = BarCustomizeViewController<ReaderBarAction, Never>(
            surface: .readerBar(defaults: defaults, listed: [.copy, .share, .viewingOptions])
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        #expect(await waitForMainActorCondition {
            page.view.layoutIfNeeded()
            return page.shownItems.count == 3
        }, "the sheet lists the three actions this bar offers")
        #expect(page.shownItems == [.action(.copy), .action(.share), .action(.viewingOptions)])
        #expect(page.title == "Edit", "the sheet is titled with the item that opened it")

        let outline = AppPreferences.ReaderBar.layout(in: defaults).isShown(.outline)
        #expect(outline, "the default Reader Bar has Outline on")
        let copyPath = try #require(page.indexPath(for: .action(.copy)))
        page.view.layoutIfNeeded()
        let cell = try #require(page.collectionView.cellForItem(at: copyPath))
        let toggle = try #require(Self.switches(in: cell).first)
        toggle.isOn = false
        toggle.sendActions(for: .valueChanged)

        let saved = AppPreferences.ReaderBar.layout(in: defaults)
        #expect(!saved.isShown(.copy), "the switch wrote its own row")
        #expect(saved.isShown(.outline), "a row the sheet left out keeps its stored switch")
        #expect(saved.order == ReaderBarAction.allCases, "and its place")
    }
}
