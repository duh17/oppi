import UIKit

/// The one icon resolver: a role or a symbol name → the role's SF Symbol → the set's art for that symbol, else the
/// symbol itself. Size, weight and text style stay with the caller's configuration.
enum Icons {
    static func image(_ role: IconRole, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage {
        // `IconRegistryTests` proves every role's symbol exists on the test OS.
        guard let image = image(symbolNamed: role.appleName, configuration) else {
            assertionFailure("Icon role \(role.rawValue) names no symbol: \(role.appleName)")
            return UIImage()
        }
        return image
    }

    static func image(_ icon: IconRef, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage? {
        switch icon {
        case .role(let role): image(role, configuration)
        case .symbol(let name): image(symbolNamed: name, configuration)
        }
    }

    /// The door for names from outside the app (the wire, plugins): nil for a name that is no symbol on this OS.
    static func image(symbolNamed name: String, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage? {
        switch symbol(named: name) {
        case .custom(let asset): UIImage(named: asset, in: nil, with: configuration)
        case .system(let name): UIImage(systemName: name, withConfiguration: configuration)
        }
    }

    /// The chat's resolver: the chat set's drawing for the role's symbol, else its wrench, so a chat never mixes
    /// hand-drawn and Apple art.
    static func chatImage(_ role: IconRole, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage {
        chatImage(symbolNamed: role.appleName, configuration)
    }

    static func chatImage(_ icon: IconRef, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage {
        switch icon {
        case .role(let role): chatImage(role, configuration)
        case .symbol(let name): chatImage(symbolNamed: name, configuration)
        }
    }

    /// A name from outside the app draws the wrench when the chat set has no drawing for it, SF Symbol or not.
    static func chatImage(symbolNamed name: String, _ configuration: UIImage.SymbolConfiguration? = nil) -> UIImage {
        let asset = IconSet.chat[name] ?? IconSet.chatFallback
        // `IconRegistryTests` proves every chat asset is a symbol image in the app.
        guard let image = UIImage(named: asset, in: nil, with: configuration) else {
            assertionFailure("Chat icon \(asset) is not in the asset catalog")
            return UIImage()
        }
        return image
    }

    /// The role's icon as a plain value, for a surface that takes a name or a SwiftUI image.
    static func symbol(_ role: IconRole) -> IconSymbol {
        symbol(named: role.appleName)
    }

    private static func symbol(named name: String) -> IconSymbol {
        IconSet.overrides[name].map(IconSymbol.custom) ?? .system(name)
    }
}

extension UIImage {
    /// The role's icon, as `UIColor.themeBlue` is the theme's blue.
    static func icon(_ role: IconRole, _ configuration: SymbolConfiguration? = nil) -> UIImage {
        Icons.image(role, configuration)
    }

    static func icon(_ icon: IconRef, _ configuration: SymbolConfiguration? = nil) -> UIImage? {
        Icons.image(icon, configuration)
    }

    /// The role's icon on a chat surface (`Icons.chatImage`).
    static func chatIcon(_ role: IconRole, _ configuration: SymbolConfiguration? = nil) -> UIImage {
        Icons.chatImage(role, configuration)
    }

    static func chatIcon(_ icon: IconRef, _ configuration: SymbolConfiguration? = nil) -> UIImage {
        Icons.chatImage(icon, configuration)
    }
}
