import UIKit

extension ToolTimelineRowContentView {
    @objc func handleOutputDoubleTap() {
        performOutputActivation()
    }

    @objc func handleExpandedDoubleTap() {
        performExpandedActivation()
    }

    func performOutputActivation() {
        performOutputFullScreenOrCopy(feedbackView: bashToolRowView.outputContainer)
    }

    func performExpandedActivation() {
        performOutputFullScreenOrCopy(feedbackView: expandedContainer)
    }

    private func performOutputFullScreenOrCopy(feedbackView: UIView) {
        // The row's note says the whole output is loading; the reader opens once it lands.
        guard !awaitsCompleteOutput else { return }
        if canActivateExpandedContent {
            AppHaptics.toolbarExpansion()
            activateExpandedContent()
            FeatureEducationTips.markToolOutputShortcutUsed()
            dismissFeatureEducationTipForAction()
            return
        }

        copyResolvedOutput(feedbackView: feedbackView)
    }
}
