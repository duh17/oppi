import Foundation

/// Spinner animation style for the working indicator.
enum SpinnerStyle: String, CaseIterable, Sendable {
    case working
    case searching
    case solving
    case brailleDots
    case gameOfLife
    /// The sidebar's living π (`LivingPiMarkView`): two elves, in the
    /// model's color, moving the icon's blocks around. Its raw value is the
    /// earlier pushed Pi mark's, which it replaced, so that stored choice
    /// lands here.
    case livingPi = "piPush"

    var displayName: String {
        switch self {
        case .working: return "Orbiting"
        case .searching: return "Searching"
        case .solving: return "Solving"
        case .brailleDots: return "Pi"
        case .gameOfLife: return "GoL"
        case .livingPi: return "Elves"
        }
    }

    /// Current spinner style from the shared preference store.
    static var current: Self {
        AppPreferenceStore.Appearance.spinnerStyle
    }
}
