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
        if let asset = IconSet.overrides[name] {
            return UIImage(named: asset, in: nil, with: configuration)
        }
        return UIImage(systemName: name, withConfiguration: configuration)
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
}
