import UIKit

extension UIWindow {
    /// The system's bar at the side, as on the iPhone Duo (`SystemVerticalBar`). No public trait sets it.
    func standBarAtTheSide(_ stands: Bool = true) {
        guard let overrides = perform(NSSelectorFromString("traitOverrides"))?.takeUnretainedValue() else { return }
        let selector = NSSelectorFromString("setNSIntegerValue:forTrait:")
        typealias Set = @convention(c) (AnyObject, Selector, Int, AnyClass) -> Void
        let set = unsafeBitCast(overrides.method(for: selector), to: Set.self)
        for name in ["_UITraitSystemVerticalBarAllowed", "_UITraitSystemVerticalBarHorizontalEdge"] {
            guard let trait = NSClassFromString(name) else { continue }
            set(overrides, selector, stands ? 1 : 0, trait)
        }
        layoutIfNeeded()
    }
}
