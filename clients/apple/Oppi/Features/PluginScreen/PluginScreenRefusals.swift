import UIKit

/// The answers a server refused after their page was left, or that never went out, told wherever the person is in
/// a window. All of them stand in one alert until it is dismissed: a second never takes the first one's place.
@MainActor
final class PluginScreenRefusals {
    struct Refusal {
        /// The button's title.
        let answer: String
        /// What it answered.
        let headline: String?
        let reason: String
        /// The lock of the chat it is about, looked at for as long as it is told.
        let lock: ScopedLockTarget?
        let locks: ScopedLockService

        @MainActor var isLocked: Bool { lock.map(locks.isLocked) == true }
    }

    private static let byWindow = NSMapTable<UIWindow, PluginScreenRefusals>.weakToStrongObjects()
    /// Told, and not yet dismissed.
    private var refusals: [Refusal] = []

    /// Tells `refusal` in `window`, or in the app's own one in use should that be gone, over whatever is open there.
    static func tell(_ refusal: Refusal, in window: UIWindow?) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = contentWindow(of: [window].compactMap(\.self) + windows), var top = window.rootViewController else { return }
        let told = byWindow.object(forKey: window) ?? PluginScreenRefusals()
        byWindow.setObject(told, forKey: window)
        told.refusals.append(refusal)
        while let next = top.presentedViewController, !(next is UIAlertController), !next.isBeingDismissed { top = next }
        told.show(over: top)
    }

    /// The alert follows the locks for as long as it stands.
    private func show(over screen: UIViewController) {
        let (title, message) = withObservationTracking { Self.words(refusals) } onChange: { [weak self, weak screen] in
            Task { @MainActor in
                guard let self, let screen, !self.refusals.isEmpty else { return }
                self.show(over: screen)
            }
        }
        screen.errorAlerts.show(title: title, message: message) { [weak self] in self?.refusals = [] }
    }

    /// The first of `windows` that shows the app's content: the App Lock cover lies over it at a level of its own, and has
    /// the keys while it does.
    static func contentWindow(of windows: [UIWindow]) -> UIWindow? {
        windows.first { !$0.isHidden && $0.windowLevel == .normal }
    }

    /// The alert's title and message. Of a chat that is locked now it says only that there is something.
    static func words(_ refusals: [Refusal]) -> (title: String, message: String) {
        let locked = String(localized: "Your answer wasn\u{2019}t taken")
        let unlock = String(localized: "Unlock the chat to see it")
        if refusals.count == 1, let refusal = refusals.first {
            return refusal.isLocked ? (locked, unlock) : (
                String(localized: "“\(refusal.answer)” Wasn\u{2019}t Taken"),
                [refusal.headline, refusal.reason].compactMap(\.self).joined(separator: "\n\n")
            )
        }
        let each = refusals.map { refusal in
            refusal.isLocked
                ? "\(locked). \(unlock)."
                : [refusal.headline, "“\(refusal.answer)”: \(refusal.reason)"].compactMap(\.self).joined(separator: "\n")
        }
        return (String(localized: "\(refusals.count) Answers Weren\u{2019}t Taken"), each.joined(separator: "\n\n"))
    }
}
