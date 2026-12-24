import UIKit

/// What copy and server lists call the device the app runs on.
@MainActor
enum ThisDevice {
    /// This device's kind as system prompts name it: "iPad" or "iPhone".
    static var kind: String {
        isPad ? "iPad" : "iPhone"
    }

    /// The badge this device gets in server lists.
    static var badgeIcon: ServerBadgeIcon {
        isPad ? .ipad : .iphone
    }

    private static var isPad: Bool {
        UIDevice.current.model.localizedCaseInsensitiveContains("ipad")
    }
}
