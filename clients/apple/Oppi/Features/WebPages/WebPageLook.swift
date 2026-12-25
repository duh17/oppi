import UIKit

// What the app says in a server's page's place, and the look it hands to it. Both sides of the messages
// `oppi.*`, which travel over the host bridge (`WebPageBridge`).

/// What a page tells of itself (`oppi.page`), whole at each change. Everything in it is the page's word:
/// cut to these bounds, shown as plain text, and good for nothing but the app's own title, menu and button.
struct WebPageSaid: Equatable {
    /// A command of the thing's. `id` is the page's own handle, handed back as it came.
    struct Command: Equatable {
        let id: String
        let title: String
        var symbol: String?
        /// Whether its mark is set; nil for one without.
        var isOn: Bool?
        var isDestructive = false
    }

    static let longestTitle = 200
    static let longestCommand = 80
    static let mostCommands = 60

    /// Empty: the one from before stays.
    let title: String
    /// The thing that shows; empty while there is none.
    let thing: String
    let menu: [Command]
    /// The words of its main button.
    let main: String?

    /// Nil for a message of another shape. A command that isn't one is left out alone, and so are fields a
    /// newer page may send.
    init?(_ fields: [String: Any]) {
        guard let title = fields["title"] as? String, let thing = fields["thing"] as? String, Self.isHandle(thing) || thing.isEmpty,
              let menu = fields["menu"] as? [Any] else { return nil }
        self.title = Self.words(title, most: Self.longestTitle)
        self.thing = thing
        var ids: Set<String> = []
        self.menu = menu.prefix(Self.mostCommands).compactMap { row in
            guard let row = row as? [String: Any], let id = row["id"] as? String, (1...256).contains(id.utf8.count),
                  !id.unicodeScalars.contains(where: Self.isHidden), let title = row["title"] as? String else { return nil }
            let words = Self.words(title, most: Self.longestCommand)
            guard !words.isEmpty, ids.insert(id).inserted else { return nil }
            return Command(
                id: id, title: words, symbol: (row["symbol"] as? String).flatMap { $0.utf8.count <= 64 ? $0 : nil },
                isOn: row["on"] as? Bool, isDestructive: row["destructive"] as? Bool == true
            )
        }
        let words = ((fields["main"] as? [String: Any])?["title"] as? String).map { Self.words($0, most: Self.longestCommand) }
        main = words?.isEmpty == false ? words : nil
    }

    private static func isHandle(_ id: String) -> Bool { id.wholeMatch(of: /[A-Za-z0-9_\-]{1,64}/) != nil }

    /// One line of at most `most` characters, without what no reader sees.
    private static func words(_ text: String, most: Int) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(most * 4) { kept.append(isHidden(scalar) ? " " : scalar) }
        return String(String(kept).trimmingCharacters(in: .whitespaces).prefix(most))
    }

    /// A control character, a line's end, or a mark that turns the direction of what follows.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }
}

/// The app's look as a page takes it (`oppi.dress`): values of a closed list, never style text.
@MainActor
struct WebPageDress: Equatable {
    let isDark: Bool
    /// `#rrggbbaa` by name.
    let colors: [String: String]
    let corner: Double
    /// The size of body text now, in points.
    let textSize: Double
    /// Whether only the pen draws; nil leaves it out.
    let pencilOnly: Bool?

    init(theme: ThemeID, traits: UITraitCollection, pencilOnly: Bool? = nil) {
        let palette = theme.palette
        let isDark = theme.preferredColorScheme != .light
        let style = SettingsStyle(palette: palette, isDark: isDark)
        let resolving = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        self.isDark = isDark
        self.pencilOnly = pencilOnly
        let ink = ComposerThemeColors(palette: palette)
        colors = [
            "background": style.page, "surface": style.card, "text": style.title, "secondaryText": style.value,
            "tint": style.accent, "onTint": AskStyle.onBlue(ink), "fill": palette.ui.bgHighlight, "separator": AskStyle.hairline(ink),
        ].mapValues { Self.hex($0.resolvedColor(with: resolving)) }
        corner = Double(AskStyle.corner)
        textSize = Double(min(40, max(10, UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize)))
    }

    var message: [String: Any] {
        var values: [String: Any] = colors
        values["scheme"] = isDark ? "dark" : "light"
        values["corner"] = corner
        values["textSize"] = textSize
        values["pencilOnly"] = pencilOnly
        return ["kind": "oppi.dress", "version": 1, "values": values]
    }

    static func hex(_ color: UIColor) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return "#" + [red, green, blue, alpha].map { String(format: "%02x", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
    }
}
