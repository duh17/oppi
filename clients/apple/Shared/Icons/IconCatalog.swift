extension IconRole {
    /// The SF Symbol that draws the role, before `IconSet` lays the app's art over it. One exhaustive switch: a new
    /// role does not compile until it names one, and `IconRegistryTests` proves each exists on the test OS.
    var appleName: String {
        switch self {
        case .toolInteractive: "questionmark"
        case .toolAudio: "speaker.wave.2.fill"
        case .toolMedia: "photo"
        case .toolShell: "dollarsign"
        case .toolDiff: "arrow.left.arrow.right"
        case .toolWrite: "pencil"
        case .toolRead: "magnifyingglass"
        case .toolScript: "function"
        case .toolCalendar: "calendar"
        case .toolCalendarAdd: "calendar.badge.plus"

        case .statusRunning: "play.circle.fill"
        case .statusDone: "checkmark.circle.fill"
        case .statusSessionDone: "checkmark"
        case .statusFailed: "xmark.circle.fill"
        case .statusError: "exclamationmark.triangle.fill"
        case .statusWarning: "exclamationmark.triangle.fill"
        case .statusSkipped: "minus.circle.fill"
        case .statusQueued: "clock.fill"
        case .statusIdle: "circle.fill"
        case .statusStopped: "stop.fill"
        case .statusNeedsApproval: "hand.raised.fill"
        case .statusQuestion: "questionmark.bubble.fill"
        case .statusSignIn: "lock.fill"
        case .statusBlockedOnApproval: "hand.raised.circle.fill"
        case .statusBlockedOnQuestion: "questionmark.circle.fill"
        case .statusBlockedOnSignIn: "lock.circle.fill"
        case .statusConnected: "checkmark.circle.fill"
        case .statusConnecting: "ellipsis.circle.fill"
        case .statusRecovering: "arrow.triangle.2.circlepath.circle.fill"
        case .statusOffline: "wifi.slash"
        case .statusUnpaired: "key.slash"

        case .providerEndpoint: "externaldrive.connected.to.line.below"
        case .providerAdd: "plus.circle.fill"
        case .providerEdit: "slider.horizontal.3"
        case .providerSetKey: "key"
        case .providerRemoveKey: "key.slash"
        case .providerDelete: "trash"
        }
    }
}
