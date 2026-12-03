import Foundation

/// Spinner animation style for the working indicator.
enum SpinnerStyle: String, CaseIterable, Sendable {
    case working
    case searching
    case solving
    case brailleDots
    case gameOfLife
    /// The Pi mark from the top of a chat, its blocks pushed around by a dot
    /// in the model's color.
    case piPush

    var displayName: String {
        switch self {
        case .working: return "Orbiting"
        case .searching: return "Searching"
        case .solving: return "Solving"
        case .brailleDots: return "Pi"
        case .gameOfLife: return "GoL"
        case .piPush: return "Pushing"
        }
    }

    /// Current spinner style from the shared preference store.
    static var current: Self {
        AppPreferenceStore.Appearance.spinnerStyle
    }
}
