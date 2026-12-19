import UIKit

/// Session-status palette for iOS session rows, pills, and thread graphs:
/// working = blue, blocked (every kind) = orange, error and done = red and
/// green while unseen, idle = neutral grey, stopped = tertiary grey.
extension SessionStatusKind {
    func tint(_ theme: AppTheme) -> UIColor {
        switch self {
        case .working: theme.accent.blue
        case .needsApproval, .question, .signIn: theme.accent.orange
        case .error: theme.accent.red
        case .done: theme.accent.green
        case .idle: theme.text.secondary
        case .stopped: theme.text.tertiary
        }
    }

    /// Row badge icon for a blocked session; other statuses show none.
    var badgeIcon: IconRole {
        switch self {
        case .needsApproval: .statusBlockedOnApproval
        case .signIn: .statusBlockedOnSignIn
        case .question, .working, .error, .done, .idle, .stopped: .statusBlockedOnQuestion
        }
    }

    /// Toolbar and terminal glyph. No border: the bar already contains it.
    /// Session rows keep `badgeIcon`. A working program draws the working
    /// mark (`WorkingMarkView`), the same symbol named here for the Large
    /// Content Viewer.
    var terminalIcon: IconRole {
        switch self {
        case .working: .statusRunning
        case .needsApproval: .statusNeedsApproval
        case .question: .statusQuestion
        case .signIn: .statusSignIn
        case .error: .statusError
        case .done: .statusSessionDone
        case .idle: .statusIdle
        case .stopped: .statusStopped
        }
    }
}
