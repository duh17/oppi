import Foundation
import Testing
import UIKit
@testable import Oppi

/// Plugin views in the chat top bar's list: its stored form, its place in a
/// saved layout, its Edit row, its bar button and its … menu item.
@Suite("Chat top bar views", .serialized)
@MainActor
struct ChatTopBarViewsTests {
    private static let almanac = #"{"id":"acme.almanac","title":"Almanac","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","size":"wide","inMenu":true}"#
    private static let tides = #"{"id":"acme.tides","title":"Tides","icon":"no.such.symbol","order":1,"scopes":["session"],"at":"chat","opens":"pane","size":"regular","inMenu":true}"#

    private static func listing(_ json: String) throws -> PluginScreenSidebarEntry {
        try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(json.utf8))
    }

    private static func menuItems(_ rig: ChatRig) -> [UIAction] {
        rig.chat.barItems.hiddenTopBarItems()
            .flatMap { ($0 as? UIMenu)?.children ?? [] }
            .compactMap { $0 as? UIAction }
    }

    private static func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { descendants(of: $0, type) }
    }

    /// The button the horizontal bar draws for `identifier`, if it is on the bar now.
    private static func drawnButton(_ identifier: String, in chat: ChatViewController) -> UIButton? {
        guard let stack = chat.navigationItem.rightBarButtonItems?.compactMap(\.customView).first as? UIStackView else { return nil }
        guard let button = descendants(of: stack, UIButton.self).first(where: { $0.accessibilityIdentifier == identifier }) else { return nil }
        return !button.isHidden && stack.arrangedSubviews.contains(button) ? button : nil
    }


    private static func preserveTopBarDefaults() -> () -> Void {
        let defaults = UserDefaults.standard
        let oldOrder = defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey)
        let oldShown = defaults.stringArray(forKey: AppPreferences.ChatTopBar.shownKey)
        return {
            if let oldOrder {
                defaults.set(oldOrder, forKey: AppPreferences.ChatTopBar.orderKey)
            } else {
                defaults.removeObject(forKey: AppPreferences.ChatTopBar.orderKey)
            }
            if let oldShown {
                defaults.set(oldShown, forKey: AppPreferences.ChatTopBar.shownKey)
            } else {
                defaults.removeObject(forKey: AppPreferences.ChatTopBar.shownKey)
            }
            NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        }
    }

    private static func almanac(titled title: String) -> String {
        #"{"id":"acme.almanac","title":"\#(title)","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","size":"wide","inMenu":true}"#
    }

    private static func showOnlyViewInDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(["files", "context", "view.acme.almanac"], forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set(["view.acme.almanac"], forKey: AppPreferences.ChatTopBar.shownKey)
        NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
    }

    @Test func rawValuesRoundTripAndBuiltInsKeepTheirNames() {
        #expect(ChatTopBarAction(rawValue: "view.acme.almanac") == .view("acme.almanac"))
        #expect(ChatTopBarAction.view("acme.almanac").rawValue == "view.acme.almanac")
        #expect(ChatTopBarAction(rawValue: "view.") == nil)
        #expect(ChatTopBarAction(rawValue: "view") == nil)
        #expect(ChatTopBarAction.allCases.map(\.rawValue) == ["files", "git", "outline", "context", "terminal"])
        for action in ChatTopBarAction.allCases {
            #expect(ChatTopBarAction(rawValue: action.rawValue) == action)
        }
        let view = ChatTopBarAction.view("acme.almanac")
        #expect(view.accessibilityIdentifier == "chat.toolbar.view.acme.almanac")
        #expect(view.menuIdentifier == "chat.toolbar.menu.view.acme.almanac")
        // No entry: the id stands in and there is no picture.
        #expect(view.label == "acme.almanac")
        #expect(view.accessibilityLabel == "acme.almanac")
        #expect(view.menuTitle(filesOpen: false) == "acme.almanac")
        #expect(view.image(textStyle: .body) == nil)
    }

    @Test func theBuiltInsReadAsTheSameWordsAsTheirTabsAndEditRows() {
        #expect(ChatTopBarAction.git.label == "Changes")
        #expect(ChatTopBarAction.context.label == "Session Info")
        #expect(ChatTopBarAction.git.menuTitle(filesOpen: false) == "Changes")
        #expect(ChatTopBarAction.context.menuTitle(filesOpen: false) == "Session Info")
        #expect(ChatTopBarAction.git.row(views: [])?.title == "Changes")
        #expect(ChatTopBarAction.context.row(views: [])?.title == "Session Info")
        #expect(ChatTopBarAction.git.accessibilityLabel == "Open Changes")
        #expect(ChatTopBarAction.context.accessibilityLabel == "Open Session Info")
    }

    @Test func aViewMissingOnThisServerKeepsItsStoredPlaceWhenAnotherRowChanges() throws {
        let defaults = try makeSettingsDefaults()
        let views = try [Self.almanac, Self.tides].map(Self.listing)
        defaults.set(["view.gone.one", "files", "context"], forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set(["view.gone.one", "files", "context"], forKey: AppPreferences.ChatTopBar.shownKey)

        let surface = BarSurface<ChatTopBarAction>.chatTopBar(views: views, defaults: defaults)
        let layout = surface.layout()
        let viewActions: [ChatTopBarAction] = views.map { .view($0.id) }
        let available = Set(ChatTopBarAction.allCases + viewActions)
        let placement = layout.placement(available: available, capacity: 9, slots: { [$0] })
        #expect(!placement.bar.contains(.view("gone.one")))
        #expect(!placement.menu.contains(.view("gone.one")))

        surface.save(layout.setting(.git, shown: true))
        let stored = AppPreferences.ChatTopBar.preference.layout(in: defaults)
        #expect(stored.storedOrder.first == "view.gone.one")
        #expect(stored.isShown(.view("gone.one")))
        #expect(stored.isShown(.git))
    }

    @Test func aViewTheLayoutHasNeverSeenIsAppendedSwitchedOff() throws {
        let defaults = try makeSettingsDefaults()
        let view = try Self.listing(Self.almanac)
        AppPreferences.ChatTopBar.preference.save(
            ChatTopBarLayout(order: ChatTopBarAction.allCases, shown: [.context, .files]), in: defaults
        )
        let surface = BarSurface<ChatTopBarAction>.chatTopBar(views: [view], defaults: defaults)
        let layout = surface.layout()
        #expect(layout.order.last == .view("acme.almanac"))
        #expect(!layout.isShown(.view("acme.almanac")))
        #expect(layout.order.dropLast() == ChatTopBarAction.allCases)
    }

    /// The ring is around the icon of a chat with tabs. One without them (a split pane) has it as its button, until
    /// somebody turns that off.
    @Test func aChatWithoutTabsKeepsTheRingsButtonUntilItIsTurnedOff() throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let defaults = try makeSettingsDefaults()
        #expect(AppPreferences.ChatTopBar.layout(in: defaults, hasTabs: true).shown.isEmpty)
        #expect(AppPreferences.ChatTopBar.layout(in: defaults, hasTabs: false).shown == [.context])

        let edit = BarSurface<ChatTopBarAction>.chatTopBar(defaults: defaults, behindAdd: false)
        #expect(edit.layout().isShown(.context) && edit.layout() == edit.defaultLayout())
        edit.save(edit.layout().setting(.context, shown: false))
        #expect(!edit.layout().isShown(.context), "its switch turns it off")
        #expect(AppPreferences.ChatTopBar.layout(in: defaults, hasTabs: false).shown.isEmpty)
        edit.reset()
        #expect(edit.layout().isShown(.context))
    }

    @Test func aChatOutsideTheTabsPaneDrawsTheRingsButton() async throws {
        let restore = Self.preserveTopBarDefaults()
        defer { restore() }
        AppPreferences.ChatTopBar.preference.reset(in: .standard)
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let rig = try await ChatRig()
        defer { rig.close() }
        #expect(!rig.chat.usesTabs)
        #expect(rig.chat.barItems.placement(of: rig.chat).bar == [.context])
    }

    @Test func theEditSurfaceListsViewsAndResetPutsThemLastAndOff() throws {
        let defaults = try makeSettingsDefaults()
        let views = try [Self.almanac, Self.tides].map(Self.listing)

        let plain = BarSurface<ChatTopBarAction>.chatTopBar(views: [], defaults: defaults)
        #expect(plain.layout().order.filter(plain.isListed).count == 5)
        #expect(plain.layout().order.allSatisfy { plain.isListed($0) })

        let withViews = BarSurface<ChatTopBarAction>.chatTopBar(views: views, defaults: defaults)
        let listed = withViews.layout().order.filter(withViews.isListed)
        #expect(listed.count == 7)
        #expect(listed.suffix(2) == [.view("acme.almanac"), .view("acme.tides")])
        #expect(!withViews.isListed(.view("gone.one")))
        #expect(withViews.isListed(.files))
        let row = withViews.row(.view("acme.almanac"))
        #expect(row.title == "Almanac")
        #expect(row.image != nil)
        #expect(ChatTopBarAction.view("gone.one").row(views: views)?.title == nil)

        let before = withViews.layout()
        withViews.save(before.setting(.view("acme.almanac"), shown: true))
        #expect(withViews.layout().isShown(.view("acme.almanac")))
        withViews.reset()
        let reset = withViews.layout()
        #expect(reset.order.suffix(2) == [.view("acme.almanac"), .view("acme.tides")])
        #expect(!reset.isShown(.view("acme.almanac")))
        #expect(!reset.isShown(.view("acme.tides")))
        #expect(reset == withViews.defaultLayout())
    }

    @Test func aViewSwitchedOnDrawsItsButtonAndTurnedOffOrCrowdedOutIsInTheMenu() async throws {
        let defaults = UserDefaults.standard
        let oldOrder = defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey)
        let oldShown = defaults.stringArray(forKey: AppPreferences.ChatTopBar.shownKey)
        defer {
            if let oldOrder {
                defaults.set(oldOrder, forKey: AppPreferences.ChatTopBar.orderKey)
            } else {
                defaults.removeObject(forKey: AppPreferences.ChatTopBar.orderKey)
            }
            if let oldShown {
                defaults.set(oldShown, forKey: AppPreferences.ChatTopBar.shownKey)
            } else {
                defaults.removeObject(forKey: AppPreferences.ChatTopBar.shownKey)
            }
            NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        }
        defaults.set(["files", "context", "view.acme.almanac"], forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set(["view.acme.almanac"], forKey: AppPreferences.ChatTopBar.shownKey)

        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { rig.chat.session?.engine == .durable })
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        rig.chat.timelineWidth = 390
        rig.chat.updateProperties()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) != nil
        }, "the bar draws the switched-on view")
        let button = try #require(Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat))
        #expect(button.accessibilityLabel == "Almanac")
        #expect(button.configuration?.image != nil)
        #expect(!Self.menuItems(rig).contains { $0.accessibilityIdentifier == "chat.toolbar.menu.view.acme.almanac" })

        // Switched off, it leaves the bar and moves to the menu.
        defaults.set([], forKey: AppPreferences.ChatTopBar.shownKey)
        NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) == nil
        }, "the bar stops drawing the switched-off view")
        let off = try #require(Self.menuItems(rig).first { $0.accessibilityIdentifier == "chat.toolbar.menu.view.acme.almanac" })
        #expect(off.title == "Almanac")
        #expect(off.image != nil)

        // Crowded out, it is in the menu as well.
        defaults.set(["files", "git", "context", "view.acme.almanac"], forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set(["files", "git", "context", "view.acme.almanac"], forKey: AppPreferences.ChatTopBar.shownKey)
        NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        rig.chat.timelineWidth = 390
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) == nil
                && Self.menuItems(rig).contains { $0.accessibilityIdentifier == "chat.toolbar.menu.view.acme.almanac" }
        }, "a view crowded out of the bar is in the menu")
    }

    @Test func aViewTheServerStopsListingLosesItsButtonAndRailItemWhileDrawn() async throws {
        let restore = Self.preserveTopBarDefaults()
        defer { restore() }
        Self.showOnlyViewInDefaults()

        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { rig.chat.session?.engine == .durable })
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        rig.chat.timelineWidth = 390
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) != nil
        }, "the bar draws the listed view")
        let rail = try #require(rig.chat.barItems.controls(for: .view("acme.almanac"))?.rail)
        #expect(!rail.isHidden)

        rig.connection.serverCapabilities?.pluginChat = []
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) == nil
        }, "a view the server stops listing leaves the bar")
        #expect(rail.isHidden)
        #expect(!Self.menuItems(rig).contains { $0.accessibilityIdentifier == "chat.toolbar.menu.view.acme.almanac" })
    }

    @Test func aRenamedViewUpdatesItsDrawnButtonAndRailTitle() async throws {
        let restore = Self.preserveTopBarDefaults()
        defer { restore() }
        Self.showOnlyViewInDefaults()

        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { rig.chat.session?.engine == .durable })
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        rig.chat.timelineWidth = 390
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) != nil
        }, "the bar draws the listed view")
        let button = try #require(Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat))
        let rail = try #require(rig.chat.barItems.controls(for: .view("acme.almanac"))?.rail)
        #expect(button.accessibilityLabel == "Almanac")
        #expect(rail.title == "Almanac")

        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac(titled: "Almanac Revised"))]
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            button.accessibilityLabel == "Almanac Revised" && rail.title == "Almanac Revised"
        }, "the drawn button and rail item follow the view's new title")
        #expect(rail.accessibilityLabel == "Almanac Revised")
    }

    @Test func aTapOnItsBarButtonOpensBesideSelectedAndASecondTapClosesIt() async throws {
        let restore = Self.preserveTopBarDefaults()
        defer { restore() }
        Self.showOnlyViewInDefaults()

        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { rig.chat.session?.engine == .durable })
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]

        let stack = try #require(rig.chat.navigationController)
        rig.present(UIViewController())
        let panes = PaneHostController(primary: stack, panes: rig.root.navigation.panes)
        panes.traitOverrides.horizontalSizeClass = .regular
        rig.present(panes)
        let window = try #require(panes.view.window)
        window.frame = CGRect(x: 0, y: 0, width: 1000, height: 900)
        window.layoutIfNeeded()
        try #require(rig.chat.opensPanelsBeside)
        rig.chat.updateProperties()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat) != nil
        }, "the bar draws the listed view")
        let button = try #require(Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat))
        #expect(!button.accessibilityTraits.contains(.selected))

        button.sendActions(for: .primaryActionTriggered)
        #expect(rig.chat.model.panel == .panel("acme.almanac", page: nil))
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat)?.accessibilityTraits.contains(.selected) == true
        }, "the open view's button shows as selected beside the chat")

        let again = try #require(Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat))
        again.sendActions(for: .primaryActionTriggered)
        #expect(rig.chat.model.panel == nil, "a second tap closes the view open beside the chat")
        rig.chat.updateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            Self.drawnButton("chat.toolbar.view.acme.almanac", in: rig.chat)?.accessibilityTraits.contains(.selected) == false
        }, "the closed view's button is no longer selected")
    }

    @Test func theChatSettingsTopBarRowFollowsTheServersViewTitles() async throws {
        let restore = Self.preserveTopBarDefaults()
        defer { restore() }
        Self.showOnlyViewInDefaults()

        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        let page = SettingsChatViewController(root: rig.root)
        rig.present(UINavigationController(rootViewController: page))
        page.loadViewIfNeeded()
        #expect(page.inputs(of: .topBar) == AnyHashable("Almanac"))
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac(titled: "Almanac Revised"))]
        #expect(page.inputs(of: .topBar) == AnyHashable("Almanac Revised"))
    }

}
