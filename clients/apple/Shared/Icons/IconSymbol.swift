/// A resolved icon as a plain value: Apple's SF Symbol, or the set's own symbol asset. For the surfaces that take a
/// name or a SwiftUI `Image` rather than a `UIImage` (Live Activity, controls, TipKit); `Icons.symbol(_:)` makes one.
enum IconSymbol: Hashable, Sendable {
    case system(String)
    case custom(String)
}
