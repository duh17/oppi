import UIKit

/// The installed app icon from the bundle, or nil when it has none: the
/// onboarding hero and the App Lock cover show it. The sidebar draws its own
/// living π (`LivingPiMarkView`) and labels it with `displayName`.
enum InstalledAppIcon {
    /// The name the Home Screen shows under the icon, for the icon's
    /// accessibility label, so renaming the bundle renames the label.
    static let displayName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName")
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName")) as? String ?? ""

    @MainActor static let image: UIImage? = {
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = primary?["CFBundleIconFiles"] as? [String]
        let names = (files ?? []).reversed() + [primary?["CFBundleIconName"] as? String, "AppIcon"].compactMap { $0 }
        return names.lazy.compactMap { UIImage(named: $0) }.first
    }()
}
