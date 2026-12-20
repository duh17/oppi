import UIKit

struct ToolTimelineRowStatusAppearance {
    let icon: IconRole
    /// A running call's icon pulses.
    var motion: ChatIconMotion { icon == .statusRunning ? .pulse : .none }
    let statusColor: UIColor
    let borderBackgroundColor: UIColor
    let borderColor: CGColor

    static func make(isDone: Bool, isError: Bool, isInterrupted: Bool = false) -> Self {
        let palette = ThemeRuntimeState.currentPalette()
        if !isDone {
            return .init(
                icon: .statusRunning,
                statusColor: palette.ui.blue,
                borderBackgroundColor: palette.ui.toolPendingBg,
                borderColor: palette.ui.blue.withAlphaComponent(0.25).cgColor
            )
        }

        if isInterrupted {
            return .init(
                icon: .statusInterrupted,
                statusColor: palette.ui.orange,
                borderBackgroundColor: palette.ui.orange.withAlphaComponent(0.08),
                borderColor: palette.ui.orange.withAlphaComponent(0.25).cgColor
            )
        }

        if isError {
            return .init(
                icon: .statusFailed,
                statusColor: palette.ui.red,
                borderBackgroundColor: palette.ui.toolErrorBg,
                borderColor: palette.ui.red.withAlphaComponent(0.25).cgColor
            )
        }

        return .init(
            icon: .statusDone,
            statusColor: palette.ui.green,
            borderBackgroundColor: palette.ui.toolSuccessBg,
            borderColor: palette.ui.comment.withAlphaComponent(0.2).cgColor
        )
    }
}
