import Observation
import Testing
import SwiftUI
import UIKit
@testable import Oppi

@Suite("Settings kit")
@MainActor
struct SettingsKitTests {
    @Test("A section says its scope only when it differs from the page's")
    func scopeSentenceAppearsOnlyWhereTheSectionDiffers() {
        let page = SettingsScope.device
        // The page's own scope, and no scope at all, leave the footer alone.
        #expect(SettingsScope.footer("Footer.", scope: nil, pageScope: page) == "Footer.")
        #expect(SettingsScope.footer("Footer.", scope: .device, pageScope: page) == "Footer.")
        #expect(SettingsScope.footer(nil, scope: nil, pageScope: page) == nil)
        // A page with no scope of its own says nothing of its own; a section that
        // declares one still does.
        #expect(SettingsScope.footer("Footer.", scope: nil, pageScope: nil) == "Footer.")
        #expect(SettingsScope.footer("Footer.", scope: .device, pageScope: nil) == "Saved on this device. Footer.")
        // A differing scope puts its sentence in front, or stands alone.
        #expect(
            SettingsScope.footer("Footer.", scope: .server("mac-studio"), pageScope: page)
                == "Applies to every device on mac-studio. Footer."
        )
        #expect(SettingsScope.footer(nil, scope: .workspace("oppi"), pageScope: page) == "Applies to this workspace.")
        #expect(SettingsScope.footer("", scope: .workspace("oppi"), pageScope: page) == "Applies to this workspace.")
        #expect(
            SettingsScope.footer("Footer.", scope: .device, pageScope: .server("mac-studio"))
                == "Saved on this device. Footer."
        )
        #expect(
            SettingsScope.footer(nil, scope: .deviceOnServer("mac-studio"), pageScope: page)
                == "For this device, kept on mac-studio."
        )
    }

    @Test("A page's footer shows the scope sentence of a section that differs")
    func pageFooterCarriesTheScopeSentence() async throws {
        let page = ScopedPage()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }

        var footers: [String] = []
        for _ in 0..<100 {
            page.view.layoutIfNeeded()
            footers = Self.footerTexts(in: page.collectionView)
            if footers.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(footers.sorted() == ["Applies to every device on mac-studio. Kept on the server.", "Kept here."])
    }

    @Test("A failure row's button retries; a message row has nothing to press")
    func stateRowButton() throws {
        let cell = SettingsStateRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 80))
        let button = try #require(cell.accessibilityElements?.first as? UIButton)
        var retried = 0
        cell.configure(.failure("Could not load.", retry: { retried += 1 }), identifier: "test.retry")
        #expect(button.isUserInteractionEnabled)
        #expect(button.accessibilityIdentifier == "test.retry")
        button.sendActions(for: .touchUpInside)
        #expect(retried == 1)

        cell.configure(.failure("Could not load.", retry: nil))
        #expect(!button.isUserInteractionEnabled)
        cell.configure(.message("Nothing here."))
        #expect(!button.isUserInteractionEnabled)
        // A reused cell does not keep the retry it had.
        button.sendActions(for: .touchUpInside)
        #expect(retried == 1)
    }

    @Test("A kit row draws the artwork it is given, and a reused row drops it")
    func rowsDrawTheirArtwork() throws {
        let artwork = EntityIcon.image(.workspace(.emoji("🛠️"), sandbox: false), size: 22)

        let index = SettingsIndexRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        index.configure(title: "Workspace", image: .artwork(artwork), value: "oppi", identifier: "test.index") {}
        index.layoutIfNeeded()
        #expect(Self.draws(artwork, in: index), "the index row did not draw its artwork")
        index.prepareForReuse()
        #expect(!Self.draws(artwork, in: index), "a reused index row kept the artwork")

        let selection = SettingsSelectionRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        selection.configure(title: "oppi", image: artwork, isChosen: true, identifier: "test.selection") {}
        selection.layoutIfNeeded()
        #expect(Self.draws(artwork, in: selection), "the selection row did not draw its artwork")
        selection.prepareForReuse()
        #expect(!Self.draws(artwork, in: selection), "a reused selection row kept the artwork")

        // A menu row's own artwork, and the artwork on each choice it lists.
        let menu = SettingsMenuRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        menu.configure(
            title: "Workspace", image: artwork, identifier: "test.menu.artwork", value: "oppi",
            menu: {
                [
                    SettingsMenuOption(title: "oppi", image: artwork, selected: true) {},
                    SettingsMenuOption(title: "Other", image: EntityIcon.image(.workspace(nil, sandbox: false), size: 22)) {},
                ]
            }
        )
        menu.layoutIfNeeded()
        #expect(Self.draws(artwork, in: menu), "the menu row did not draw its artwork")
        let button = try #require(menu.accessibilityElements?.first as? UIButton)
        let choices = KitMenuRow.actions(of: button)
        #expect(choices.count == 2)
        #expect(choices.first?.image?.pngData() == artwork.pngData(), "a menu choice did not carry its artwork")
        #expect(choices.first?.state == .on)
        #expect(choices.last?.state == .off)
        menu.prepareForReuse()
        #expect(!Self.draws(artwork, in: menu), "a reused menu row kept the artwork")
    }

    @Test("A menu row builds its rows when the menu opens, so a pass never replaces the menu")
    func menuRowBuildsItsRowsOnOpen() throws {
        let cell = SettingsMenuRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        var shown = "One"
        cell.configure(title: "Choice", identifier: "test.menu.live", value: shown) {
            [SettingsMenuOption(title: shown, selected: true) {}]
        }
        let button = try #require(cell.accessibilityElements?.first as? UIButton)
        let menu = try #require(button.menu)
        #expect(menu.children.contains { $0 is UIDeferredMenuElement }, "the rows are resolved when the menu opens")
        shown = "Two"
        // A pass (a theme change, a Genmoji landing) keeps the menu the row
        // presented and only changes what the next open shows.
        cell.configure(title: "Choice", identifier: "test.menu.live", value: shown) {
            [SettingsMenuOption(title: shown, selected: true) {}]
        }
        #expect(button.menu === menu, "a reconfigure replaced the menu and would dismiss it")
        #expect(KitMenuRow.actions(of: button).map(\.title) == ["Two"])
    }

    @Test("A disabled or busy action row cannot be pressed and says so")
    func actionRowStaysStillWhenDisabledOrBusy() throws {
        let cell = SettingsActionRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        let button = try #require(cell.accessibilityElements?.first as? UIButton)
        var ran = 0
        cell.configure(title: "Connect", identifier: "test.action") { ran += 1 }
        #expect(button.isEnabled)
        button.sendActions(for: .touchUpInside)
        #expect(ran == 1)

        cell.configure(title: "Connect", identifier: "test.action", isEnabled: false) { ran += 1 }
        #expect(!button.isEnabled)
        #expect(button.accessibilityTraits.contains(.notEnabled))
        cell.configure(title: "Connect", identifier: "test.action", isBusy: true) { ran += 1 }
        #expect(!button.isEnabled)
        #expect(button.accessibilityValue != nil)
    }

    @Test("The card is whichever of the system card and bgHighlight reads better against bg")
    func cardColorFollowsTheThemeWithEnoughContrast() {
        let system = UIColor.secondarySystemGroupedBackground
        func color(_ hex: Int) -> ThemeColor {
            ThemeColor.themeSRGB(
                Double((hex >> 16) & 0xFF) / 255,
                Double((hex >> 8) & 0xFF) / 255,
                Double(hex & 0xFF) / 255
            )
        }

        // A built-in dark theme: its highlight reads better than the system card.
        let dark = ThemeID.dark.palette
        let darkStyle = SettingsStyle(palette: dark, isDark: true)
        #expect(darkStyle.card == dark.bgHighlight)
        // Every built-in dark theme's card reads against its page.
        for id in [ThemeID.dark, .oled, .night] {
            let style = SettingsStyle(palette: id.palette, isDark: true)
            #expect(SettingsStyle.contrast(style.card, style.page, isDark: true) >= SettingsStyle.minimumCardContrast, "\(id)")
        }
        // Whichever color is chosen reads at least as well as the one passed over.
        for id in [ThemeID.dark, .oled, .night, .light] {
            let isDark = id != .light
            let palette = id.palette
            let style = SettingsStyle(palette: palette, isDark: isDark)
            let other = style.card == system ? palette.bgHighlight : system
            let chosen = SettingsStyle.contrast(style.card, style.page, isDark: isDark)
            let passedOver = SettingsStyle.contrast(other, style.page, isDark: isDark)
            if isDark {
                #expect(chosen >= passedOver, "\(id) passed over a color that reads better")
            } else if style.card == system {
                // A light theme keeps white while it reads, or while nothing reads better.
                #expect(chosen >= SettingsStyle.minimumCardContrast || chosen >= passedOver, "\(id)")
            } else {
                #expect(chosen > passedOver, "\(id) left white for a color that reads no better")
            }
        }

        // A dark bg near #1C1C1E is the system card's own color: any highlight that
        // differs more wins, and one that does not leaves the system card.
        let nearSystem = palette(dark, bg: color(0x1C1C1E), bgHighlight: color(0x2C2C30))
        #expect(SettingsStyle(palette: nearSystem, isDark: true).card == nearSystem.bgHighlight)
        let systemCardBg = palette(dark, bg: color(0x1C1C1E), bgHighlight: color(0x1C1C1E))
        #expect(SettingsStyle(palette: systemCardBg, isDark: true).card == system)

        // A light theme keeps the system (white) card when it reads against bg...
        #expect(SettingsStyle(palette: ThemeID.light.palette, isDark: false).card == system)

        // ...and takes bgHighlight when bg is white itself and the highlight reads better.
        let white = palette(ThemeID.light.palette, bg: color(0xFFFFFF), bgHighlight: color(0xE8E8EC))
        #expect(SettingsStyle(palette: white, isDark: false).card == white.bgHighlight)
    }

    @Test("A section's state row is the list's LoadState, with its identifier and its Retry")
    func sectionStateRow() async throws {
        let page = StateRowsPage()
        page.state = .failed(
            title: "Could not load.", message: nil, retry: RetryAction { [weak page] in page?.retry() }
        )
        let window = try show(page)
        defer { hideTestWindow(window); window.rootViewController = nil }

        // The failed state: one button whose label is the state's words, under the
        // page's identifier, and a tap runs the Retry.
        var retry: UIButton?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            retry = Self.button(withIdentifier: "test.state", in: page.collectionView)
            return retry != nil
        })
        let button = try #require(retry)
        #expect(button.accessibilityLabel == "Could not load.")
        #expect(button.accessibilityTraits.contains(.button))
        button.sendActions(for: .touchUpInside)
        #expect(page.retries == 1)

        // The empty state is a line of text with nothing to press; the loading
        // state keeps the spinner's row.
        page.state = .empty(title: "Nothing here.", systemImage: "tray")
        page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            let row = Self.button(withIdentifier: "test.state", in: page.collectionView)
            return row?.accessibilityLabel == "Nothing here." && row?.isUserInteractionEnabled == false
        })
        page.state = .loading("Loading things…")
        page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return Self.button(withIdentifier: "test.state", in: page.collectionView)?.accessibilityLabel
                == "Loading things…"
        })
    }

    @Test("A page that edits text dismisses the keyboard on a drag, as the lists that built their own did")
    func draggingDismissesTheKeyboard() {
        let page = DraggingPage()
        page.loadViewIfNeeded()
        #expect(page.collectionView.keyboardDismissMode == .interactive)
        #expect(page.collectionView.alwaysBounceVertical, "a short list can still be dragged")

        let plain = ScopedPage()
        plain.loadViewIfNeeded()
        #expect(plain.collectionView.keyboardDismissMode == .none, "a page that does not opt in keeps UIKit's default")
    }

    /// The kit redraws only the rows whose `inputs(of:)` changed, so a page that
    /// keys its field row by what the row draws (nothing) keeps the field alive
    /// across the passes a typed notice causes: the row is never configured
    /// again (the probe below), so focus, text, and selection stay, and the
    /// notice still arrives and rewrites while it stays.
    @Test("A typed notice arrives and rewrites without configuring the field again")
    func typedNoticeKeepsTheFieldFocus() async throws {
        var connected: ServerCredentials?
        let page = ManualEntryViewController(deviceModel: "iPhone") { _, credentials in connected = credentials }
        let window = try show(page)
        defer { hideTestWindow(window); window.rootViewController = nil }

        let link = try await Self.choose(.link, in: page, field: "onboarding.manual.link")
        #expect(link.becomeFirstResponder())
        // A field's configure restores its placeholder, so the test stamps its own:
        // a placeholder that survives a pass is a row the kit left alone.
        let probe = "typed-row-probe"
        link.placeholder = probe

        // Text that is not a pairing link at all: the notice arrives under the
        // field while the keyboard is up.
        link.text = "hello"
        link.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return Self.notice(in: page) == "This is not an Oppi pairing link."
        })
        #expect(link.placeholder == probe, "adding the notice configured the field again")
        #expect(link.isFirstResponder, "adding the notice took the keyboard from the field")
        #expect(link.text == "hello")

        // A pass of its own (a theme repaint, artwork landing) leaves the field
        // where the person left it: the caret's range is still theirs.
        let start = try #require(link.position(from: link.beginningOfDocument, offset: 1))
        let end = try #require(link.position(from: link.beginningOfDocument, offset: 4))
        link.selectedTextRange = try #require(link.textRange(from: start, to: end))
        page.setNeedsUpdateProperties()
        try await Task.sleep(for: .milliseconds(150))
        page.view.layoutIfNeeded()
        #expect(link.placeholder == probe, "a pass of its own configured the field again")
        #expect(link.isFirstResponder, "a pass of its own took the keyboard from the field")
        #expect(link.text == "hello", "a pass of its own rewrote what the person typed")
        #expect(Self.selection(in: link) == 1..<4, "a pass of its own moved the selection")

        // The same field, now a signed-shaped but unsigned link: the notice
        // rewrites in place and the field keeps everything it had.
        let unsigned = "oppi://connect?v=3&payload=%7B%22v%22:3,%22host%22:%22127.0.0.1%22,%22port%22:1,"
            + "%22token%22:%22%22,%22pairingToken%22:%22pt_none%22,%22name%22:%22Unsigned%22%7D"
        link.text = unsigned
        link.sendActions(for: .editingChanged)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return Self.notice(in: page) == OnboardingPairingFailure.message(for: .unsigned)
        })
        #expect(link.placeholder == probe, "rewriting the notice configured the field again")
        #expect(link.isFirstResponder, "rewriting the notice took the keyboard from the field")
        #expect(link.text == unsigned)
        #expect(page.indexPath(for: .link) != nil, "the field row stays where it was")
        #expect(connected == nil, "nothing is paired while the link is unsigned")
    }

    /// Manual entry shows one method at a time, each keeping its text, and
    /// Return acts on the field's own method: a signed link typed under Link
    /// does not pair from an unfinished code, and does from the link's field.
    @Test("Return in a manual entry field acts on that field's method")
    func manualEntryReturnActsOnTheShownMethod() async throws {
        var connected: [ServerCredentials] = []
        let page = ManualEntryViewController(deviceModel: "iPhone") { _, credentials in connected.append(credentials) }
        let window = try show(page)
        defer { hideTestWindow(window); window.rootViewController = nil }

        let invite = try PairingCodeEntryTests.signedInvite(host: "review.example.test", pairingToken: "pt_link")
        let link = try await Self.choose(.link, in: page, field: "onboarding.manual.link")
        #expect(page.indexPath(for: .address) == nil, "Link shows the link alone")
        link.text = "oppi://connect?v=3&invite=\(invite.envelope)"
        link.sendActions(for: .editingChanged)

        let code = try await Self.choose(.code, in: page, field: "onboarding.manual.code")
        #expect(page.indexPath(for: .link) == nil, "Code shows the address and code alone")
        code.text = "ABCD-EFGH"
        code.sendActions(for: .editingChanged)
        code.sendActions(for: .editingDidEndOnExit)
        try await Task.sleep(for: .milliseconds(150))
        #expect(connected.isEmpty, "Return under Code must not pair the link")

        let linkAgain = try await Self.choose(.link, in: page, field: "onboarding.manual.link")
        #expect(linkAgain.text == "oppi://connect?v=3&invite=\(invite.envelope)", "the link keeps its text")
        linkAgain.sendActions(for: .editingDidEndOnExit)
        #expect(connected.map(\.pairingToken) == ["pt_link"])

        let codeAgain = try await Self.choose(.code, in: page, field: "onboarding.manual.code")
        #expect(codeAgain.text == "ABCD-EFGH", "the code keeps its text")
    }

    @Test("A page shows a header only on the sections it names")
    func headerPerSection() async throws {
        let page = HeaderPage()
        let window = try show(page)
        defer { hideTestWindow(window); window.rootViewController = nil }

        #expect(page.showsHeader(for: .titled))
        #expect(!page.showsHeader(for: .plain))

        var headers: [String?] = []
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            headers = Self.headerTexts(in: page.collectionView)
            return headers.compactMap { $0 } == ["With Heading"]
        })
        #expect(headers.compactMap { $0 } == ["With Heading"], "the section the page does not name has no header at all")
    }

    @Test("A page with no rows at all is its whole-screen state; a row takes the screen back")
    func wholeScreenStateWhenThereAreNoRows() async throws {
        let page = WholeScreenStatePage()
        let window = try show(page)
        defer { hideTestWindow(window); window.rootViewController = nil }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return page.contentUnavailableConfiguration != nil
        }, "a page with no rows shows its state over the whole screen")
        #expect(page.shownItems.isEmpty)

        page.hasRow = true
        page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return page.contentUnavailableConfiguration == nil && page.shownItems == [1]
        }, "a page with a row is its rows, whatever its state says")
    }

    private static func headerTexts(in collectionView: UICollectionView) -> [String?] {
        let kind = UICollectionView.elementKindSectionHeader
        return collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind).compactMap { indexPath in
            guard let view = collectionView.supplementaryView(forElementKind: kind, at: indexPath)
                as? UICollectionViewListCell else { return nil }
            return (view.contentConfiguration as? UIListContentConfiguration)?.text
        }
    }

    /// The notice the page shows under its field, as it reads now.
    private static func notice(in page: ManualEntryViewController) -> String? {
        guard let indexPath = page.indexPath(for: .invalidLink),
              let cell = page.collectionView.cellForItem(at: indexPath) else { return nil }
        return (cell.contentConfiguration as? UIListContentConfiguration)?.text
    }

    private static func textField(withIdentifier identifier: String, in view: UIView) -> UITextField? {
        control(UITextField.self, withIdentifier: identifier, in: view)
    }

    private static func control<Control: UIView>(_ type: Control.Type, withIdentifier identifier: String, in view: UIView) -> Control? {
        if let control = view as? Control, control.accessibilityIdentifier == identifier { return control }
        for subview in view.subviews {
            if let found = control(type, withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }

    /// Picks `method` in manual entry's switch, as a tap does, and returns its `field` once shown.
    private static func choose(
        _ method: ManualEntryViewController.Method,
        in page: ManualEntryViewController,
        field identifier: String
    ) async throws -> UITextField {
        var switcher: UISegmentedControl?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            switcher = control(UISegmentedControl.self, withIdentifier: "onboarding.manual.method", in: page.collectionView)
            return switcher != nil
        })
        let control = try #require(switcher)
        if control.selectedSegmentIndex != method.rawValue {
            control.selectedSegmentIndex = method.rawValue
            control.sendActions(for: .valueChanged)
        }
        var found: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            found = textField(withIdentifier: identifier, in: page.collectionView)
            return found != nil
        })
        return try #require(found)
    }

    /// The field's selected characters, as offsets from the start of its text.
    private static func selection(in field: UITextField) -> Range<Int>? {
        guard let range = field.selectedTextRange else { return nil }
        let start = field.offset(from: field.beginningOfDocument, to: range.start)
        let end = field.offset(from: field.beginningOfDocument, to: range.end)
        return start..<end
    }

    private static func button(withIdentifier identifier: String, in list: UICollectionView) -> UIButton? {
        for cell in list.visibleCells {
            if let button = button(withIdentifier: identifier, inside: cell) { return button }
        }
        return nil
    }

    private static func button(withIdentifier identifier: String, inside view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(withIdentifier: identifier, inside: subview) { return found }
        }
        return nil
    }

    private func show(_ page: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = page
        window.makeKeyAndVisible()
        return window
    }

    private static func footerTexts(in collectionView: UICollectionView) -> [String] {
        let kind = UICollectionView.elementKindSectionFooter
        return collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind).compactMap { indexPath in
            let view = collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? UICollectionViewListCell
            return (view?.contentConfiguration as? UIListContentConfiguration)?.text
        }
    }

    /// A palette like `base` with a different page and highlight: checking the
    /// card's fallback needs colours no built-in theme has, and a palette's
    /// colours are `let`.
    private func palette(_ base: ThemePalette, bg: ThemeColor, bgHighlight: ThemeColor) -> ThemePalette {
        ThemePalette(
            bg: bg,
            bgDark: base.bgDark,
            bgHighlight: bgHighlight,
            fg: base.fg,
            fgDim: base.fgDim,
            comment: base.comment,
            blue: base.blue,
            cyan: base.cyan,
            green: base.green,
            orange: base.orange,
            purple: base.purple,
            red: base.red,
            yellow: base.yellow,
            thinkingText: base.thinkingText,
            userMessageBg: base.userMessageBg,
            userMessageText: base.userMessageText,
            assistantMessageBg: base.assistantMessageBg,
            userMessageAccent: base.userMessageAccent,
            toolPendingBg: base.toolPendingBg,
            toolSuccessBg: base.toolSuccessBg,
            toolErrorBg: base.toolErrorBg,
            toolTitle: base.toolTitle,
            toolOutput: base.toolOutput,
            mdHeading: base.mdHeading,
            mdLink: base.mdLink,
            mdLinkUrl: base.mdLinkUrl,
            mdCode: base.mdCode,
            mdCodeBlock: base.mdCodeBlock,
            mdCodeBlockBorder: base.mdCodeBlockBorder,
            mdQuote: base.mdQuote,
            mdQuoteBorder: base.mdQuoteBorder,
            mdHr: base.mdHr,
            mdListBullet: base.mdListBullet,
            toolDiffAdded: base.toolDiffAdded,
            toolDiffRemoved: base.toolDiffRemoved,
            toolDiffContext: base.toolDiffContext,
            syntaxComment: base.syntaxComment,
            syntaxKeyword: base.syntaxKeyword,
            syntaxFunction: base.syntaxFunction,
            syntaxVariable: base.syntaxVariable,
            syntaxString: base.syntaxString,
            syntaxNumber: base.syntaxNumber,
            syntaxType: base.syntaxType,
            syntaxOperator: base.syntaxOperator,
            syntaxPunctuation: base.syntaxPunctuation,
            thinkingOff: base.thinkingOff,
            thinkingMinimal: base.thinkingMinimal,
            thinkingLow: base.thinkingLow,
            thinkingMedium: base.thinkingMedium,
            thinkingHigh: base.thinkingHigh,
            thinkingXhigh: base.thinkingXhigh,
        )
    }
}

/// A page on the device whose second section lives on a server.
private final class ScopedPage: ListScreenController<ScopedPage.Section, Int> {
    enum Section: Hashable, Sendable { case local, remote }

    init() {
        super.init(title: "Scoped", listIdentifier: "test.scoped.list", scope: .device, footers: true)
    }

    override func sections() -> [ListSection<Section, Int>] {
        [
            ListSection(.local, footer: "Kept here.", items: [1]),
            ListSection(.remote, footer: "Kept on the server.", scope: .server("mac-studio"), items: [2]),
        ]
    }
}

/// A page whose whole content is a state: the base draws it from `LoadState`.
private final class StateRowsPage: ListScreenController<StateRowsPage.Section, Int> {
    enum Section: Hashable, Sendable { case only }

    var state: LoadState = .loading("Loading things…")
    /// How often the state's Retry ran.
    private(set) var retries = 0

    init() {
        super.init(title: "States", listIdentifier: "test.state.list")
    }

    func retry() { retries += 1 }

    override func sections() -> [ListSection<Section, Int>] {
        [ListSection(.only, items: [], state: ListStateRow(state: state, identifier: "test.state"))]
    }
}

/// A page that has only its own state: no rows, so the base paints it over the
/// whole screen instead of in a row.
private final class WholeScreenStatePage: ListScreenController<WholeScreenStatePage.Section, Int> {
    enum Section: Hashable, Sendable { case only }

    var hasRow = false

    init() {
        super.init(title: "Whole", listIdentifier: "test.whole.list")
    }

    override func sections() -> [ListSection<Section, Int>] {
        hasRow ? [ListSection(.only, items: [1])] : []
    }

    override func wholeScreenState() -> LoadState? {
        .loading("Loading the resource…")
    }
}

/// A page whose list dismisses the keyboard when dragged.
private final class DraggingPage: ListScreenController<DraggingPage.Section, Int> {
    enum Section: Hashable, Sendable { case only }

    init() {
        super.init(
            title: "Drag", listIdentifier: "test.drag.list",
            endsAtKeyboard: true, dismissesKeyboardOnDrag: true
        )
    }

    override func sections() -> [ListSection<Section, Int>] { [ListSection(.only, items: [1])] }
}

/// A page with two sections, only one of which carries a heading.
private final class HeaderPage: ListScreenController<HeaderPage.Section, Int> {
    enum Section: Hashable, Sendable { case titled, plain }

    init() {
        super.init(title: "Headers", listIdentifier: "test.headers.list", headers: true)
    }

    override func sections() -> [ListSection<Section, Int>] {
        [ListSection(.titled, header: "With Heading", items: [1]), ListSection(.plain, items: [2])]
    }

    override func showsHeader(for section: Section) -> Bool {
        if case .titled = section { return true }
        return false
    }
}

// MARK: - Live updates

extension SettingsKitTests {
    /// A shown row that changes height on every update (a running job's live status) is drawn after
    /// the page's `updateProperties()` pass, never inside it: on iOS 27.3 a list that applied such a
    /// change inside the pass laid its visible cells out again and again until UIKit stopped the app.
    @Test("A shown row's live updates are drawn after the properties pass, resizing the row in place")
    func liveRowUpdatesApplyAfterThePropertiesPass() async throws {
        let page = LiveRowPage()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }

        func shownCell() -> UICollectionViewCell? {
            page.view.layoutIfNeeded()
            return page.indexPath(for: 1).flatMap { page.collectionView.cellForItem(at: $0) }
        }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { shownCell() != nil }, "the row never showed")
        let cell = try #require(shownCell())
        let short = cell.bounds.height

        for update in 1...20 {
            let lines = update.isMultiple(of: 2) ? 1 : 6
            page.lines = lines
            let drawn = await waitForMainActorCondition(timeout: .seconds(5)) {
                guard shownCell() === cell, page.drawnLines == lines else { return false }
                return lines == 1 ? abs(cell.bounds.height - short) < 0.5 : cell.bounds.height > short + 40
            }
            #expect(drawn, "update \(update): \(lines) lines drawn as \(page.drawnLines) in \(cell.bounds.height) pt, the cell replaced \(shownCell() !== cell)")
        }
        #expect(page.configuredInsidePass == 0, "\(page.configuredInsidePass) of \(page.configures) row configurations ran inside updateProperties")
    }
}

extension SettingsKitTests {
    /// A row draws from a store the page never names in `sections()`: the list still redraws it when
    /// the store changes, however many times the page applied its rows before.
    @Test("A row that reads a store is drawn again when the store changes, after many applies")
    func rowsFollowTheStoreTheyRead() async throws {
        let store = RowStore()
        let page = StoreRowPage(store: store)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }

        func shownText() -> String? {
            page.view.layoutIfNeeded()
            let cell = page.indexPath(for: 1).flatMap { page.collectionView.cellForItem(at: $0) as? UICollectionViewListCell }
            return (cell?.contentConfiguration as? UIListContentConfiguration)?.text
        }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { shownText() == "Status 0" }, "the row showed \(shownText() ?? "nothing")")
        // Passes for other reasons, as a live page has every 2 s.
        for _ in 0..<5 {
            page.setNeedsUpdateProperties()
            page.view.layoutIfNeeded()
        }
        for value in 1...3 {
            store.value = value
            let drawn = await waitForMainActorCondition(timeout: .seconds(5)) { shownText() == "Status \(value)" }
            #expect(drawn, "the row shows \(shownText() ?? "nothing") after the store changed to \(value)")
        }
    }
}

@Observable
@MainActor
private final class RowStore {
    var value = 0
}

/// One row that reads `store` only where the list configures it.
private final class StoreRowPage: ListScreenController<StoreRowPage.Section, Int> {
    enum Section: Hashable, Sendable { case only }

    private let store: RowStore

    init(store: RowStore) {
        self.store = store
        super.init(title: "Store", listIdentifier: "test.store.list")
    }

    override func sections() -> [ListSection<Section, Int>] { [ListSection(.only, items: [1])] }

    override func configure(_ cell: UICollectionViewListCell, item: Int) {
        var content = content(.plain)
        content.text = "Status \(store.value)"
        cell.contentConfiguration = content
    }
}

/// One row whose text is `lines` lines long, which records whether the list configured it inside
/// the page's `updateProperties()` pass.
private final class LiveRowPage: ListScreenController<LiveRowPage.Section, Int> {
    enum Section: Hashable, Sendable { case only }

    var lines = 1 { didSet { setNeedsUpdateProperties() } }
    private(set) var drawnLines = 0
    private(set) var configures = 0
    private(set) var configuredInsidePass = 0
    private var inPass = false

    init() {
        super.init(title: "Live", listIdentifier: "test.live.list")
    }

    override func sections() -> [ListSection<Section, Int>] { [ListSection(.only, items: [1])] }

    override func inputs(of item: Int) -> AnyHashable { AnyHashable(lines) }

    override func updateProperties() {
        inPass = true
        defer { inPass = false }
        super.updateProperties()
    }

    override func configure(_ cell: UICollectionViewListCell, item: Int) {
        configures += 1
        if inPass { configuredInsidePass += 1 }
        drawnLines = lines
        var content = content(.plain)
        content.text = (1...lines).map { "Running · \($0)% CPU · \($0 * 100) MB" }.joined(separator: "\n")
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
    }
}

// MARK: - Live text size

extension SettingsKitTests {
    @Test("Every kit row re-measures when the text size changes live, and none of its text is cut off")
    func kitRowsGrowWithTheTextSize() async throws {
        let page = KitRowsPage()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 3600)
        window.rootViewController = page
        window.makeKeyAndVisible()
        // The AX5 override must not outlive the test: a later test's page measures at it.
        defer {
            page.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            hideTestWindow(window)
            window.rootViewController = nil
        }
        page.traitOverrides.preferredContentSizeCategory = .large

        let rows = KitRowsPage.Row.allCases
        func heights() async -> [KitRowsPage.Row: CGFloat]? {
            for _ in 0..<150 {
                page.view.layoutIfNeeded()
                let cells = rows.compactMap { row in
                    page.indexPath(for: row).flatMap { page.collectionView.cellForItem(at: $0) }.map { (row, $0.bounds.height) }
                }
                if cells.count == rows.count { return Dictionary(uniqueKeysWithValues: cells) }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
        let before = try #require(await heights())
        // At the standard size the index row's value sits beside its title.
        let indexLines = try Self.indexRowLines(in: page)
        #expect(abs(indexLines.title.midY - indexLines.value.midY) < 1, "the value should share the title's line at .large")
        let menuBefore = try Self.menuRowLines(in: page)
        #expect(abs(menuBefore.title.midY - menuBefore.value.midY) < 1, "the choice should share the title's line at .large")
        // The Style row's control shares the title's line at the standard size.
        let segmentedBefore = try Self.segmentedRowFrames(in: page)
        #expect(abs(segmentedBefore.title.midY - segmentedBefore.control.midY) < 1, "the control should share the title's line at .large")
        // The preview line holds its text at the standard size.
        let lineBefore = try Self.workPreviewFrames(in: page)
        for text in lineBefore.texts {
            #expect(lineBefore.line.insetBy(dx: -0.5, dy: -0.5).contains(text), "work preview text sits outside its line at .large: \(text)")
        }

        page.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        var after = before
        for _ in 0..<150 {
            page.view.layoutIfNeeded()
            after = (await heights()) ?? before
            if rows.allSatisfy({ (after[$0] ?? 0) > (before[$0] ?? .greatestFiniteMagnitude) }) { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        for row in rows {
            #expect((after[row] ?? 0) > (before[row] ?? .greatestFiniteMagnitude), "\(row) did not grow: \(before[row] ?? 0) -> \(after[row] ?? 0)")
        }

        // At the largest size it sits under the title instead of squeezing it.
        let stacked = try Self.indexRowLines(in: page)
        #expect(stacked.value.minY >= stacked.title.maxY - 0.5, "the value should sit under the title at XXXL")
        // The menu row's choice sits under its title too, inside the row instead of past its edge.
        let menuStacked = try Self.menuRowLines(in: page)
        #expect(menuStacked.value.minY >= menuStacked.title.maxY - 0.5, "the choice should sit under the title at XXXL")
        #expect(menuStacked.value.maxX <= menuStacked.cellWidth + 0.5, "the choice runs off the row at XXXL")

        // The Style row's control sits under its title, inside the row.
        let segmentedStacked = try Self.segmentedRowFrames(in: page)
        #expect(segmentedStacked.control.minY >= segmentedStacked.title.maxY - 0.5, "the control should sit under the title at XXXL")
        #expect(segmentedStacked.control.maxX <= segmentedStacked.cellWidth + 0.5, "the control runs off the row at XXXL")
        #expect(segmentedStacked.control.maxY <= segmentedStacked.cellHeight + 0.5, "the control runs off the bottom of the row at XXXL")
        // The preview line grows around its text instead of letting it spill out.
        let lineStacked = try Self.workPreviewFrames(in: page)
        #expect(lineStacked.texts.count >= 2, "the line's text was not found")
        for text in lineStacked.texts {
            #expect(lineStacked.line.insetBy(dx: -0.5, dy: -0.5).contains(text), "work preview text spills out of its line at XXXL: \(text)")
        }
        #expect(lineStacked.line.maxY <= lineStacked.cellHeight + 0.5, "the line runs off the bottom of the row at XXXL")

        // Nothing the rows say is clipped or truncated at the larger size.
        page.view.layoutIfNeeded()
        for row in rows {
            var checked = 0
            guard let indexPath = page.indexPath(for: row), let cell = page.collectionView.cellForItem(at: indexPath) else {
                Issue.record("\(row) has no cell")
                continue
            }
            for label in Self.labels(in: cell) where !(label.text ?? "").isEmpty && !label.isHidden && label.bounds.width > 0 {
                checked += 1
                let needed = label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude))
                #expect(needed.height <= label.bounds.height + 1, "\(row): \"\(label.text ?? "")\" is clipped (\(needed.height) > \(label.bounds.height))")
                if label.numberOfLines == 1 {
                    #expect(label.intrinsicContentSize.width <= label.bounds.width + 1, "\(row): \"\(label.text ?? "")\" is truncated")
                }
            }
            // Every row has its text inspected: the index row has a title and a value.
            #expect(checked >= (row == .index || row == .slider || row == .entry || row == .work ? 2 : 1), "\(row): only \(checked) labels were checked")
        }
    }

    /// The index row's title and value label frames, in the cell's space.
    private static func indexRowLines(in page: ListScreenController<KitRowsPage.Section, KitRowsPage.Row>) throws -> (title: CGRect, value: CGRect) {
        page.view.layoutIfNeeded()
        let indexPath = try #require(page.indexPath(for: .index))
        let cell = try #require(page.collectionView.cellForItem(at: indexPath))
        let labels = Self.labels(in: cell)
        let title = try #require(labels.first { $0.text == "Terminal Colors" })
        let value = try #require(labels.first { $0.text == "Standard" })
        return (title.convert(title.bounds, to: cell), value.convert(value.bounds, to: cell))
    }

    /// The menu row's title and choice label frames in the cell's space, and the cell's width.
    private static func menuRowLines(in page: ListScreenController<KitRowsPage.Section, KitRowsPage.Row>) throws -> (title: CGRect, value: CGRect, cellWidth: CGFloat) {
        page.view.layoutIfNeeded()
        let indexPath = try #require(page.indexPath(for: .menu))
        let cell = try #require(page.collectionView.cellForItem(at: indexPath))
        let labels = Self.labels(in: cell)
        let title = try #require(labels.first { $0.text == "Voice Replies" })
        let value = try #require(labels.first { $0.text == "Agent decides" })
        return (title.convert(title.bounds, to: cell), value.convert(value.bounds, to: cell), cell.bounds.width)
    }

    /// The Style row's title and control frames in the cell's space, and the cell's size.
    private struct SegmentedRowFrames {
        let title: CGRect
        let control: CGRect
        let cellWidth: CGFloat
        let cellHeight: CGFloat
    }

    private static func segmentedRowFrames(in page: ListScreenController<KitRowsPage.Section, KitRowsPage.Row>) throws -> SegmentedRowFrames {
        page.view.layoutIfNeeded()
        let indexPath = try #require(page.indexPath(for: .segmented))
        let cell = try #require(page.collectionView.cellForItem(at: indexPath))
        let title = try #require(Self.labels(in: cell).first { $0.text == "Style" })
        let control = try #require(Self.views(of: UISegmentedControl.self, in: cell).first)
        return SegmentedRowFrames(
            title: title.convert(title.bounds, to: cell),
            control: control.convert(control.bounds, to: cell),
            cellWidth: cell.bounds.width,
            cellHeight: cell.bounds.height
        )
    }

    /// The preview work line's row frame and the frames of the text drawn in it, in the cell's space.
    private static func workPreviewFrames(in page: ListScreenController<KitRowsPage.Section, KitRowsPage.Row>) throws -> (line: CGRect, texts: [CGRect], cellHeight: CGFloat) {
        page.view.layoutIfNeeded()
        let indexPath = try #require(page.indexPath(for: .work))
        let cell = try #require(page.collectionView.cellForItem(at: indexPath))
        let line = try #require(Self.views(of: QuietWorkLineTimelineRowContentView.self, in: cell).first)
        let texts = Self.labels(in: cell)
            .filter { $0.text != "Preview" && !($0.text ?? $0.attributedText?.string ?? "").isEmpty && !$0.isHidden }
            .map { $0.convert($0.bounds, to: cell) }
        return (line.convert(line.bounds, to: cell), texts, cell.bounds.height)
    }

    private static func views<T: UIView>(of type: T.Type, in view: UIView) -> [T] {
        var found: [T] = []
        if let match = view as? T { found.append(match) }
        for subview in view.subviews { found += views(of: type, in: subview) }
        return found
    }

    private static func labels(in view: UIView) -> [UILabel] {
        var found: [UILabel] = []
        if let label = view as? UILabel { found.append(label) }
        for subview in view.subviews { found += labels(in: subview) }
        return found
    }

    /// Whether `view` draws `image` right now: a visible image view holding it.
    private static func draws(_ image: UIImage, in view: UIView) -> Bool {
        if let imageView = view as? UIImageView, !imageView.isHidden, imageView.image?.pngData() == image.pngData() {
            return true
        }
        return view.subviews.contains { draws(image, in: $0) }
    }
}

/// One of each kit row, with text long enough to wrap at the largest sizes.
private final class KitRowsPage: ListScreenController<KitRowsPage.Section, KitRowsPage.Row> {
    enum Section: Hashable, Sendable { case rows }
    enum Row: CaseIterable, Hashable, Sendable { case index, menu, menuLong, action, state, slider, entry, segmented, work, toggle, info }

    init() {
        super.init(title: "Kit", listIdentifier: "test.kit.list", scope: .device)
    }

    override func sections() -> [ListSection<Section, Row>] {
        [ListSection(.rows, items: Row.allCases)]
    }

    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Row> { cell, _, _ in
        cell.configure(title: "Terminal Colors", image: .symbol("paintpalette"), value: "Standard", identifier: "test.index") {}
    }

    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Row> { cell, _, _ in
        cell.configure(
            title: "Voice Replies",
            identifier: "test.menu",
            value: "Agent decides",
            menu: {
                [
                    SettingsMenuOption(title: "Agent decides", selected: true) {},
                    SettingsMenuOption(title: "Manual") {},
                ]
            }
        )
    }

    /// A long title with a short choice: the title wraps and the choice stays beside its last line or under it.
    private lazy var menuLongRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Row> { cell, _, _ in
        cell.configure(
            title: "Keep Awake After Activity",
            identifier: "test.menuLong",
            value: "2 minutes",
            menu: {
                [
                    SettingsMenuOption(title: "2 minutes", selected: true) {},
                    SettingsMenuOption(title: "5 minutes") {},
                ]
            }
        )
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Row> { cell, _, _ in
        cell.configure(title: "Remove Saved Sudo Password", systemImage: "trash", tint: .destructive, identifier: "test.action") {}
    }

    private lazy var stateRow = UICollectionView.CellRegistration<SettingsStateRowCell, Row> { cell, _, _ in
        cell.configure(.failure("Skills are unavailable. The selected server has no cached Skills catalog.", retry: {}))
    }

    private lazy var sliderRow = UICollectionView.CellRegistration<SettingsSliderRowCell, Row> { cell, _, _ in
        cell.configure(
            title: "Message Text Size and a longer name", valueText: "110%", spokenValue: "110 percent",
            value: 1.1, range: 0.8...1.5, step: 0.05, identifier: "test.slider"
        ) { _ in }
    }

    private lazy var entryRow = UICollectionView.CellRegistration<SettingsEntryRowCell, Row> { cell, _, _ in
        cell.configure(
            title: "Explain this part of the code in more detail",
            caption: "Explain how this works, with a longer line of text under it.",
            systemImage: "questionmark.bubble", identifier: "test.entry"
        ) {}
    }

    private lazy var segmentedRow = UICollectionView.CellRegistration<SettingsSegmentedRowCell, Row> { cell, _, _ in
        cell.configure(
            title: "Style",
            identifier: "test.segmented",
            options: [("Full", false), ("Chat", true)]
        ) { _ in }
    }

    /// The conversation work line: "Worked 9s · 2 steps".
    private lazy var workRow = UICollectionView.CellRegistration<SettingsWorkPreviewCell, Row> { cell, _, _ in
        cell.configureWorkLine(
            SettingsChatViewController.conversationSample,
            caption: "Preview",
            symbol: "bubble.left.and.text.bubble.right",
            labelColor: .secondaryLabel
        )
    }

    override func prepareRegistrations() {
        _ = (indexRow, menuRow, menuLongRow, actionRow, stateRow, sliderRow, entryRow, segmentedRow, workRow)
    }

    override func dequeue(_ item: Row, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .index: collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
        case .menu: collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .menuLong: collectionView.dequeueConfiguredReusableCell(using: menuLongRow, for: indexPath, item: item)
        case .action: collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .state: collectionView.dequeueConfiguredReusableCell(using: stateRow, for: indexPath, item: item)
        case .slider: collectionView.dequeueConfiguredReusableCell(using: sliderRow, for: indexPath, item: item)
        case .entry: collectionView.dequeueConfiguredReusableCell(using: entryRow, for: indexPath, item: item)
        case .segmented: collectionView.dequeueConfiguredReusableCell(using: segmentedRow, for: indexPath, item: item)
        case .work: collectionView.dequeueConfiguredReusableCell(using: workRow, for: indexPath, item: item)
        case .toggle, .info: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Row) {
        switch item {
        case .toggle:
            toggleRow(cell, title: "Close Brackets and Quotes", isOn: true) { _ in }
        default:
            var content = content(.info)
            content.text = "Local Cache"
            content.secondaryText = "Calculating a long local cache size"
            cell.contentConfiguration = content
        }
    }

}

// MARK: - Theme gallery

/// The theme gallery is a kit page: the kit owns the list and its theme, and the
/// page owns the layout of its card sections.
@Suite("Theme gallery")
@MainActor
struct ThemeGalleryTests {
    @Test("Choosing a card moves the check to it, and the gallery stays open as the app re-themes")
    func choosingACardKeepsTheGalleryOpen() async throws {
        let keys = [
            "\(AppIdentifiers.subsystem).theme.mode",
            ThemeID.storageKey,
            "\(AppIdentifiers.subsystem).theme.light.id",
            "\(AppIdentifiers.subsystem).theme.dark.id",
        ]
        let originalThemeID = ThemeRuntimeState.currentThemeID()
        let originals = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        defer {
            for key in keys {
                UserDefaults.standard.removeObject(forKey: key)
                if let value = originals[key], let value { UserDefaults.standard.set(value, forKey: key) }
            }
            ThemeRuntimeState.setThemeID(originalThemeID)
        }

        // A dark app, so choosing the light theme is a re-theme the gallery lives through.
        let store = ThemeStore(initialSystemColorScheme: .dark, systemColorSchemeProvider: { _ in .dark })
        store.manualThemeID = .dark
        let gallery = ThemeGalleryViewController(themeStore: store, slot: .manual)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1600)
        let stack = UINavigationController(rootViewController: gallery)
        window.rootViewController = stack
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        let dark = try await Self.card("settings.appearance.theme.dark", on: gallery)
        let light = try await Self.card("settings.appearance.theme.light", on: gallery)
        #expect(dark.accessibilityTraits.contains(.selected), "the chosen theme's card starts checked")
        #expect(!light.accessibilityTraits.contains(.selected))

        light.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            gallery.updateProperties()
            gallery.view.layoutIfNeeded()
            return ThemeRuntimeState.currentThemeID() == .light
                && Self.button("settings.appearance.theme.light", on: gallery)?.accessibilityTraits.contains(.selected) == true
        }, "choosing a card re-themes the app and moves the check to it")
        #expect(Self.button("settings.appearance.theme.dark", on: gallery)?.accessibilityTraits.contains(.selected) == false)

        // The gallery is still the screen in front, and the kit painted it for the new theme.
        #expect(stack.viewControllers == [gallery], "the gallery stays the stack's only screen")
        #expect(stack.presentedViewController == nil, "and nothing was presented over it")
        let list = try #require(Self.collectionView(in: gallery.view))
        #expect(
            list.backgroundColor == ThemeID.light.palette.ui.bg,
            "the kit repainted the list for the new theme"
        )
    }

    private static func card(_ identifier: String, on gallery: ThemeGalleryViewController) async throws -> UIButton {
        var found: UIButton?
        _ = await waitForMainActorCondition(timeout: .seconds(5)) {
            gallery.view.layoutIfNeeded()
            found = button(identifier, on: gallery)
            return found != nil
        }
        return try #require(found, "no card \(identifier)")
    }

    /// The card's one button, from the rows the list shows now.
    private static func button(_ identifier: String, on gallery: ThemeGalleryViewController) -> UIButton? {
        guard let list = collectionView(in: gallery.view) else { return nil }
        return list.visibleCells.lazy.compactMap { cell in
            buttons(in: cell).lazy.first { $0.accessibilityIdentifier == identifier }
        }.first
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for subview in view.subviews {
            if let found = collectionView(in: subview) { return found }
        }
        return nil
    }

    private static func buttons(in view: UIView) -> [UIButton] {
        var found = (view as? UIButton).map { [$0] } ?? []
        for subview in view.subviews { found += buttons(in: subview) }
        return found
    }
}
