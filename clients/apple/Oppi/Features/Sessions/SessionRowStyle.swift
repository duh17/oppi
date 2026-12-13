import UIKit

/// The rows' colors, status tints, and provider marks for one theme, resolved
/// once per theme and shared by every row.
@MainActor
final class SessionRowStyle {
    let themeID: ThemeID
    let colors: ComposerThemeColors
    private let theme: AppTheme
    private var tints: [SessionStatusKind: UIColor] = [:]

    private static var current: SessionRowStyle?

    /// The shared style for `themeID`.
    static func `for`(_ themeID: ThemeID) -> SessionRowStyle {
        if let current, current.themeID == themeID { return current }
        let style = SessionRowStyle(themeID: themeID)
        current = style
        return style
    }

    private init(themeID: ThemeID) {
        self.themeID = themeID
        colors = ComposerThemeColors(palette: themeID.palette)
        theme = themeID.appTheme
    }

    func tint(_ status: SessionStatusKind) -> UIColor {
        if let tint = tints[status] { return tint }
        let tint = status.tint(theme)
        tints[status] = tint
        return tint
    }
}

/// Glyphs and attributed text for session rows, their Thread strip, and the
/// workspace sidebar.
@MainActor
enum SessionRowText {
    /// Rows configure while the list scrolls, so tinted glyphs are built once
    /// per text size and reused.
    private static var glyphs: [String: NSAttributedString] = [:]
    private static var glyphsCategory: UIContentSizeCategory?

    /// A glyph at the text style's size and weight, in `color`, on the text's line.
    static func symbol(
        _ name: String,
        style: UIFont.TextStyle,
        weight: UIFont.Weight,
        scale: UIImage.SymbolScale = .default,
        color: UIColor
    ) -> NSAttributedString {
        let category = UIApplication.shared.preferredContentSizeCategory
        if category != glyphsCategory {
            glyphsCategory = category
            glyphs.removeAll()
        }
        let key = "\(name)|\(style.rawValue)|\(weight.rawValue)|\(scale.rawValue)|\(color)"
        if let cached = glyphs[key] { return cached }
        let font = UIFont.scaled(style, weight)
        guard let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(font: font, scale: scale))?
            .withTintColor(color, renderingMode: .alwaysOriginal) else { return NSAttributedString() }
        let glyph = NSMutableAttributedString(attachment: NSTextAttachment(image: image))
        // The glyph's line takes the text style's height, not the label's default font.
        glyph.addAttribute(.font, value: font, range: NSRange(location: 0, length: glyph.length))
        glyphs[key] = glyph
        return glyph
    }

    /// A blank `width` points wide; kerning after an attachment does not move the next character.
    /// `font` keeps the line at the text's height.
    static func gap(_ width: CGFloat, font: UIFont) -> NSAttributedString {
        let spacer = NSTextAttachment()
        spacer.bounds = CGRect(x: 0, y: 0, width: width, height: 0)
        let gap = NSMutableAttributedString(attachment: spacer)
        gap.addAttribute(.font, value: font, range: NSRange(location: 0, length: gap.length))
        return gap
    }

    /// A glyph, `spacing` points, then text, on one baseline.
    static func symbolAndText(
        _ symbolName: String,
        _ text: String,
        style: UIFont.TextStyle,
        textStyle: UIFont.TextStyle? = nil,
        symbolWeight: UIFont.Weight,
        textWeight: UIFont.Weight,
        symbolScale: UIImage.SymbolScale = .default,
        monospacedDigits: Bool = false,
        spacing: CGFloat = 3,
        color: UIColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(
            attributedString: symbol(symbolName, style: style, weight: symbolWeight, scale: symbolScale, color: color)
        )
        result.append(gap(spacing, font: .scaled(style, symbolWeight)))
        result.append(NSAttributedString(string: text, attributes: [
            .font: UIFont.scaled(textStyle ?? style, textWeight, monospacedDigits: monospacedDigits),
            .foregroundColor: color,
        ]))
        return result
    }

    /// `lock.fill` while locked, `lock.open.fill` while unlocked for now.
    /// `key` is the id of what the badge belongs to (session, workspace, server): the same
    /// badge repeats in every row, so its identifier ends in that key.
    static func setLockBadge(_ state: ScopedLockState, on label: UILabel, color: UIColor, key: String) {
        switch state {
        case .none:
            label.setHiddenIfChanged(true)
            label.accessibilityIdentifier = nil
        case .locked, .unlocked:
            label.setHiddenIfChanged(false)
            let locked = state == .locked
            label.attributedText = symbol(locked ? "lock.fill" : "lock.open.fill", style: .caption2, weight: .semibold, color: color)
            label.accessibilityLabel = locked ? "Locked" : "Unlocked"
            label.accessibilityIdentifier = "lockBadge.\(locked ? "locked" : "unlocked").\(key)"
        }
    }

    /// A search snippet with its matched runs bold in the theme's yellow.
    static func snippet(_ snippet: AttributedString, color: UIColor, highlight: UIColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let regular = UIFont.scaled(.caption1)
        let bold = UIFont.scaled(.caption1, .bold)
        for run in snippet.runs {
            let matched = run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            result.append(NSAttributedString(string: String(snippet[run.range].characters), attributes: [
                .font: matched ? bold : regular,
                .foregroundColor: matched ? highlight : color,
            ]))
        }
        return result
    }
}
