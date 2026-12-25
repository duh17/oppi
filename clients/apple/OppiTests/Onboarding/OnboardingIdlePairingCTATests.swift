import Testing
import UIKit
@testable import Oppi

/// The first screen's choices, tapped on the real screen in a window.
@MainActor
@Suite("Onboarding idle pairing CTAs", .serialized, .timeLimit(.minutes(1)))
struct OnboardingIdlePairingCTATests {
    // MARK: Every way is reachable

    /// Each way to connect: the row to open first (nil for a way on the screen
    /// itself), its button, the screen it opens, and a field that screen starts with.
    private struct Way {
        let row: String?
        let button: String
        let opens: UIViewController.Type
        var field: String?
    }

    @Test("with a camera, scanning, set-up and manual entry are each at most one tap away", arguments: [OnboardingMode.initial, .addServer])
    func everyWayWithACamera(mode: OnboardingMode) async throws {
        try await expect([
            Way(row: nil, button: "onboarding.scanRoamCode", opens: QRScannerViewController.self),
            Way(row: "onboarding.oppiServer", button: "onboarding.tailscale", opens: TailnetSettingsViewController.self),
            Way(row: "onboarding.oppiServer", button: "onboarding.scanQR", opens: QRScannerViewController.self),
            Way(row: "onboarding.moreWays", button: "onboarding.manual", opens: ManualEntryViewController.self),
        ], mode: mode, canScan: true)
    }

    @Test("without a camera the first row enters the code by hand, and nothing offers scanning", arguments: [OnboardingMode.initial, .addServer])
    func everyWayWithoutACamera(mode: OnboardingMode) async throws {
        try await expect([
            Way(row: nil, button: "onboarding.enterRoamLink", opens: ManualEntryViewController.self, field: "onboarding.manual.link"),
            Way(row: "onboarding.oppiServer", button: "onboarding.tailscale", opens: TailnetSettingsViewController.self),
            Way(row: "onboarding.moreWays", button: "onboarding.manual", opens: ManualEntryViewController.self, field: "onboarding.manual.code"),
        ], mode: mode, canScan: false)

        let shown = try show(mode: mode, canScan: false)
        defer { hideTestWindow(shown.window) }
        #expect(find("onboarding.scanRoamCode", in: shown.screen.view) == nil)
        #expect(find("onboarding.scanQR", in: shown.screen.view) == nil)
    }

    @Test("the server guide opens with the Oppi server row, and one row is open at a time")
    func rowsOpenOneAtATime() throws {
        let shown = try show(mode: .initial, canScan: true)
        defer { hideTestWindow(shown.window) }
        let view = try #require(shown.screen.view)
        #expect(!isShown("onboarding.setupHelp", in: view))
        #expect(!isShown("onboarding.manual", in: view))

        try tap("onboarding.oppiServer", in: view)
        #expect(isShown("onboarding.setupHelp", in: view))
        #expect(isShown("onboarding.prerequisite", in: view))

        try tap("onboarding.moreWays", in: view)
        #expect(isShown("onboarding.manual", in: view))
        #expect(!isShown("onboarding.setupHelp", in: view))

        try tap("onboarding.moreWays", in: view)
        #expect(!isShown("onboarding.manual", in: view))
    }

    @Test("first run goes on without a computer; Add Server offers Cancel instead")
    func withoutAComputer() throws {
        let first = try show(mode: .initial, canScan: true)
        defer { hideTestWindow(first.window) }
        let state = first.root.navigation.app
        let chosenBefore = state.localModeChosen
        defer {
            state.localModeChosen = chosenBefore
            AppPreferences.LocalMode.setChosen(chosenBefore)
        }
        try tap("onboarding.moreWays", in: first.screen.view)
        try tap("onboarding.local", in: first.screen.view)
        #expect(state.localModeChosen)

        let add = try show(mode: .addServer, canScan: true)
        defer { hideTestWindow(add.window) }
        try tap("onboarding.moreWays", in: add.screen.view)
        #expect(find("onboarding.local", in: add.screen.view) == nil)
        #expect(isShown("onboarding.cancel", in: add.screen.view))
    }

    // MARK: The sentence for Pi Roam

    @Test("Copy puts exactly the sentence on the pasteboard and says so")
    func copiesTheSentence() throws {
        let shown = try show(mode: .initial, canScan: true)
        defer { hideTestWindow(shown.window) }
        UIPasteboard.general.string = ""

        let copy = try tap("onboarding.roam.copy", in: shown.screen.view)
        #expect(UIPasteboard.general.string == "Install the plugin npm:oppi-roam and set up Oppi on my phone.")
        try #require(views(in: shown.screen.view).first { $0 is OnboardingRoamCard }).updatePropertiesIfNeeded()
        #expect(copy.configuration?.title == "Copied")
    }

    @Test("on a small iPhone the plugin's name stays on one line, and VoiceOver gets the plain sentence")
    func keepsThePluginNameTogether() throws {
        let shown = try show(mode: .initial, canScan: false, size: CGSize(width: 375, height: 667))
        defer { hideTestWindow(shown.window) }
        let sentence = try #require(find("onboarding.roam.sentence", in: shown.screen.view) as? UILabel)
        #expect(sentence.accessibilityLabel == OnboardingRoamCard.sentence)

        let shownLines = try lines(of: sentence).map { $0.replacingOccurrences(of: "\u{2060}", with: "") }
        #expect(shownLines.joined() == OnboardingRoamCard.sentence)
        #expect(shownLines.contains { $0.contains("npm:oppi-roam") }, "\(shownLines)")
    }

    // MARK: Contrast

    /// Built-in themes, and themes a server brings, which keep their colors as written.
    private static let themes: [(name: String, colors: ComposerThemeColors)] = {
        func imported(bg: Int, card: Int, fg: Int, comment: Int, blue: Int, green: Int) -> ComposerThemeColors {
            var colors = ComposerThemeColors(palette: ThemeID.light.palette)
            colors.bg = color(bg)
            colors.bgHighlight = color(card)
            colors.fg = color(fg)
            colors.comment = color(comment)
            colors.blue = color(blue)
            colors.green = color(green)
            return colors
        }
        func color(_ hex: Int) -> UIColor {
            UIColor(
                red: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
        return ThemeID.builtins.map { ($0.rawValue, ComposerThemeColors(palette: $0.palette)) } + [
            ("accents too weak on both", imported(bg: 0xFFFFFF, card: 0xEEEEEE, fg: 0x222222, comment: 0xAAAAAA, blue: 0x7AA2F7, green: 0x8FBE78)),
            ("accents that read on the background only", imported(bg: 0xFAF4ED, card: 0xDFDAD9, fg: 0x575279, comment: 0x605A6D, blue: 0x286983, green: 0x3F7463)),
        ]
    }()

    @Test("the sentence, the line under it, Copy and Share read at 4.5:1 in every theme")
    func roamCardContrast() throws {
        let window = makeSceneWindow()
        window.isHidden = false
        defer { hideTestWindow(window) }
        for (name, colors) in Self.themes {
            let card = OnboardingRoamCard()
            window.addSubview(card)
            card.apply(colors: colors)
            card.updatePropertiesIfNeeded()
            let fill = try #require(card.backgroundColor)
            for identifier in ["onboarding.roam.sentence", "onboarding.roam.next"] {
                let label = try #require(find(identifier, in: card) as? UILabel)
                let ratio = wcagContrast(label.textColor, fill)
                #expect(ratio + 1e-6 >= 4.5, "\(name) \(identifier) \(ratio)")
            }
            for identifier in ["onboarding.roam.copy", "onboarding.roam.share"] {
                let configuration = try #require((find(identifier, in: card) as? UIButton)?.configuration)
                let ratio = wcagContrast(
                    try #require(configuration.baseForegroundColor),
                    try #require(configuration.background.backgroundColor)
                )
                #expect(ratio + 1e-6 >= 4.5, "\(name) \(identifier) \(ratio)")
            }
        }
    }

    // MARK: Large text

    /// 375 points is the smallest iPhone; 320 is that one with Display Zoom,
    /// where the longest words are wider than the screen leaves them.
    @Test(
        "at the largest text on a small iPhone every row wraps whole, between words, and can be scrolled to",
        arguments: ["onboarding.oppiServer", "onboarding.moreWays"], [CGSize(width: 375, height: 667), CGSize(width: 320, height: 568)]
    )
    func largestTextOnASmallPhone(row: String, size: CGSize) throws {
        let shown = try show(
            mode: .initial,
            canScan: true,
            size: size,
            textSize: .accessibilityExtraExtraExtraLarge
        )
        defer { hideTestWindow(shown.window) }
        let view = try #require(shown.screen.view)
        try tap(row, in: view)
        shown.window.layoutIfNeeded()

        let scroll = try #require(view.subviews.compactMap { $0 as? UIScrollView }.first)
        #expect(scroll.contentSize.width <= scroll.bounds.width)
        let content = CGRect(origin: .zero, size: scroll.contentSize)
        let controls = views(in: view).filter { ($0 is UILabel || $0 is UIButton) && $0.accessibilityIdentifier != nil && isVisible($0) }
        #expect(controls.count >= 8)
        for control in controls {
            let name = control.accessibilityIdentifier ?? ""
            let text = try #require((control as? UIButton)?.titleLabel ?? control as? UILabel)
            // A point of width for the label's rounding.
            let needed = text.sizeThatFits(CGSize(width: text.bounds.width + 1, height: .greatestFiniteMagnitude))
            #expect(text.bounds.height >= needed.height - 1, "\(name) is cut")
            #expect(content.contains(control.convert(control.bounds, to: scroll)), "\(name) is out of reach")
            guard size.width >= 375 else { continue }
            let shownLines = try lines(of: text)
            // A line ends at a space or after a hyphen, else inside a word.
            let broken = shownLines.dropLast().filter { $0.last.map { !$0.isWhitespace && $0 != "-" } == true }
            #expect(broken.isEmpty, "\(name) breaks inside a word: \(shownLines)")
        }
        // Too wide for the line: the plugin's name may break at its hyphen, which a joiner forbids.
        let sentence = try #require(find("onboarding.roam.sentence", in: view) as? UILabel)
        #expect(sentence.text == OnboardingRoamCard.sentence)
        let title = try #require((find(row, in: view) as? UIButton)?.titleLabel?.font)
        #expect(title.pointSize > 40, "the buttons are not at the largest text")
    }

    /// The label's text, line by line as it wraps at the label's width.
    private func lines(of label: UILabel) throws -> [String] {
        let storage = NSTextStorage(attributedString: try #require(label.attributedText))
        // A label's own truncation would put it all on one line here.
        storage.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: storage.length))
        let layout = NSLayoutManager()
        // A point of width for the label's rounding.
        let container = NSTextContainer(size: CGSize(width: label.bounds.width + 1, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var lines: [String] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            lines.append((storage.string as NSString).substring(with: range))
        }
        return lines
    }

    // MARK: Fixtures

    private struct Shown {
        let screen: OnboardingViewController
        let root: AppRootEnvironment
        let window: UIWindow
    }

    private func show(
        mode: OnboardingMode,
        canScan: Bool,
        size: CGSize = CGSize(width: 390, height: 844),
        textSize: UIContentSizeCategory = .large
    ) throws -> Shown {
        let root = makeTestAppRoot()
        let screen = OnboardingViewController(root: root, mode: mode, canScan: canScan)
        let window = makeSceneWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.preferredContentSizeCategory = textSize
        window.rootViewController = screen
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        screen.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        return Shown(screen: screen, root: root, window: window)
    }

    private func expect(_ ways: [Way], mode: OnboardingMode, canScan: Bool) async throws {
        for way in ways {
            let shown = try show(mode: mode, canScan: canScan)
            defer { hideTestWindow(shown.window) }
            if let row = way.row { try tap(row, in: shown.screen.view) }
            try tap(way.button, in: shown.screen.view)
            #expect(
                await waitForMainActorCondition(timeout: .seconds(5)) {
                    let sheet = shown.screen.presentedViewController as? UINavigationController
                    return sheet?.viewControllers.first.map { type(of: $0) == way.opens } == true
                },
                "\(way.button) did not open \(way.opens)"
            )
            if let field = way.field {
                #expect(
                    await waitForMainActorCondition(timeout: .seconds(5)) {
                        shown.screen.presentedViewController?.viewIfLoaded.map { isShown(field, in: $0) } == true
                    },
                    "\(way.button) did not start with \(field)"
                )
            }
            shown.screen.dismiss(animated: false)
        }
    }

    /// Taps a button the person can see.
    @discardableResult
    private func tap(_ identifier: String, in view: UIView) throws -> UIButton {
        let button = try #require(find(identifier, in: view) as? UIButton, "no button \(identifier)")
        try #require(isVisible(button), "\(identifier) is hidden")
        button.sendActions(for: .primaryActionTriggered)
        return button
    }

    private func isShown(_ identifier: String, in view: UIView) -> Bool {
        find(identifier, in: view).map(isVisible) == true
    }

    private func isVisible(_ view: UIView) -> Bool {
        sequence(first: view, next: \.superview).allSatisfy { !$0.isHidden }
    }

    private func find(_ identifier: String, in view: UIView) -> UIView? {
        views(in: view).first { $0.accessibilityIdentifier == identifier }
    }

    private func views(in view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(views)
    }
}
