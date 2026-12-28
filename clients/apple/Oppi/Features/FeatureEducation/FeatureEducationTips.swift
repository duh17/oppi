import Foundation
import TipKit

/// Contextual tips for app behaviors that are easy to miss, and the one file
/// that knows TipKit.
///
/// Keep each tip tied to one immediate action. Call the matching `mark...` method
/// when the user completes the action so TipKit stops showing that lesson.
///
/// A tip's copy is SwiftUI `Text` and an SF Symbol `Image`, so TipKit stays in
/// this file: every other file names a `FeatureEducationTipDescriptor` and asks
/// `FeatureEducationTipPresenter` whether that tip shows and when it ends.
enum FeatureEducationTips {
    private static let testingArgument = "--show-feature-tips-for-testing"
    private static let resetArgument = "--reset-feature-tips"

    static func configure() {
        do {
            if ProcessInfo.processInfo.arguments.contains(resetArgument) {
                try Tips.resetDatastore()
                FeatureEducationTipPresentationStore.standard.reset()
            }

            try Tips.configure([
                .displayFrequency(.immediate),
            ])

#if DEBUG
            if ProcessInfo.processInfo.arguments.contains(testingArgument) {
                Tips.showTipsForTesting(Self.p0TipTypes)
            }
#endif
        } catch {
            #if DEBUG
            print("TipKit configure failed: \(error)")
            #endif
        }
    }

    static let openToolDetails = FeatureEducationTipDescriptor(
        id: "open-tool-details",
        title: "Open tool details",
        message: "Tap a tool row to inspect command, output, diff, or file content.",
        icon: .educationToolDetails
    )

    static let toolOutputShortcuts = FeatureEducationTipDescriptor(
        id: "tool-output-shortcuts",
        title: "Use output shortcuts",
        message: "Double-tap or pinch expanded output. Touch and hold for copy actions.",
        icon: .educationOutputShortcuts
    )

    static let answerPrompt = FeatureEducationTipDescriptor(
        id: "answer-prompt",
        title: "Answer prompts here",
        message: "Pick an option or type a response without returning to your computer.",
        icon: .educationAnswerPrompt
    )

    static let busySendMode = FeatureEducationTipDescriptor(
        id: "busy-send-mode",
        title: "Choose how to send",
        message: "Use Steer for this turn. Use Follow-up for the next instruction.",
        icon: .educationSendMode
    )

    /// The busy-mode tip in the words of the chat's server; the same tip, shown once.
    static func busySendMode(_ words: BusySendWords) -> FeatureEducationTipDescriptor {
        guard words == .queue else { return busySendMode }
        return FeatureEducationTipDescriptor(
            id: busySendMode.id,
            title: busySendMode.title,
            message: "Use Steer for this turn. Use Queue for the next instruction.",
            icon: busySendMode.icon
        )
    }

    static let reviewCommentSelection = FeatureEducationTipDescriptor(
        id: "review-selection",
        title: "Comment from code",
        message: "Select text, then tap Comment to add it to your next message.",
        icon: .educationCommentSelection
    )

    /// The chat's default bar shows only the context ring; this points at the
    /// menu that holds the rest. It names Files, which every chat with a workspace
    /// offers, and Git, offered in a Git workspace; Terminal is left out because it
    /// needs a folder a shell can start in. It calls the button by its three dots and
    /// never ends a line on an ellipsis.
    static let topBarMoreTools = FeatureEducationTipDescriptor(
        id: "chat-top-bar-more",
        title: "Chat tools are in the menu",
        message: "Files, Changes, and more are in the \u{2022}\u{2022}\u{2022} menu. Pin them to the top bar in Settings \u{2192} Chat \u{2192} Top Bar.",
        icon: .educationMoreTools
    )

    /// Tailors the top-bar menu tip to the tools this server actually offers in the `•••` menu.
    /// Returns `nil` when the server offers no extra tools (only `Edit` is in the menu).
    static func topBarMoreToolsDescriptor(
        offersFiles: Bool,
        offersGit: Bool,
        offersOutline: Bool,
        offersTerminal: Bool,
        behindAdd: Bool = false
    ) -> FeatureEducationTipDescriptor? {
        let menu = topBarMenuDescriptor(
            offersFiles: offersFiles, offersGit: offersGit, offersOutline: offersOutline, offersTerminal: offersTerminal
        )
        guard behindAdd, let menu else { return menu }
        return FeatureEducationTipDescriptor(
            id: menu.id, title: "Chat tools are behind +",
            message: menu.message.replacingOccurrences(of: "in the \u{2022}\u{2022}\u{2022} menu", with: "behind +"), icon: .actionAdd
        )
    }

    private static func topBarMenuDescriptor(
        offersFiles: Bool,
        offersGit: Bool,
        offersOutline: Bool,
        offersTerminal: Bool
    ) -> FeatureEducationTipDescriptor? {
        if offersFiles, offersGit { return topBarMoreTools }
        let message: String
        if offersFiles {
            message = (offersOutline || offersTerminal)
                ? "Files and more are in the \u{2022}\u{2022}\u{2022} menu. Pin them to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
                : "Files is in the \u{2022}\u{2022}\u{2022} menu. Pin it to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
        } else if offersGit {
            message = (offersOutline || offersTerminal)
                ? "Changes and more are in the \u{2022}\u{2022}\u{2022} menu. Pin them to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
                : "Changes is in the \u{2022}\u{2022}\u{2022} menu. Pin it to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
        } else if offersOutline, offersTerminal {
            message = "Outline and Terminal are in the \u{2022}\u{2022}\u{2022} menu. Pin them to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
        } else if offersOutline {
            message = "Outline is in the \u{2022}\u{2022}\u{2022} menu. Pin it to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
        } else if offersTerminal {
            message = "Terminal is in the \u{2022}\u{2022}\u{2022} menu. Pin it to the top bar in Settings \u{2192} Chat \u{2192} Top Bar."
        } else {
            return nil
        }
        return FeatureEducationTipDescriptor(
            id: topBarMoreTools.id,
            title: topBarMoreTools.title,
            message: message,
            icon: topBarMoreTools.icon
        )
    }

#if DEBUG
    static let p0TipTypes: [any Tip.Type] = [
        OpenToolDetailsTip.self,
        ToolOutputShortcutsTip.self,
        AnswerPromptTip.self,
        BusySendModeTip.self,
        ReviewCommentSelectionTip.self,
        TopBarMoreToolsTip.self,
    ]
#endif

    @MainActor
    static func markToolDetailsOpened() {
        invalidate(openToolDetails, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: openToolDetails.id)
    }

    @MainActor
    static func markToolOutputShortcutUsed() {
        invalidate(toolOutputShortcuts, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: toolOutputShortcuts.id)
    }

    @MainActor
    static func markPromptAnswered() {
        invalidate(answerPrompt, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: answerPrompt.id)
    }

    @MainActor
    static func markBusySendModeUsed() {
        invalidate(busySendMode, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: busySendMode.id)
    }

    /// The top bar's menu opened, or its Edit, which customizes the bar: the
    /// person found the tools.
    @MainActor
    static func markTopBarMoreToolsFound() {
        invalidate(topBarMoreTools, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: topBarMoreTools.id)
    }

    @MainActor
    static func markReviewCommentCreated() {
        invalidate(reviewCommentSelection, reason: .actionPerformed)
        FeatureEducationTipPresentationCoordinator.shared.markCompleted(tipID: reviewCommentSelection.id)
    }

    /// Ends a tip: TipKit stops offering it, and the banner drawn for its
    /// descriptor comes down.
    @MainActor
    static func invalidate(_ descriptor: FeatureEducationTipDescriptor, reason: FeatureEducationTipInvalidation) {
        tip(for: descriptor)?.invalidate(reason)
    }

    /// The tip a descriptor names. Each tip has its own type because TipKit
    /// tracks one by that type's identity, so a descriptor with no type of its
    /// own has no tip and shows nothing.
    fileprivate static func tip(for descriptor: FeatureEducationTipDescriptor) -> FeatureEducationTipHandle? {
        if descriptor == openToolDetails { return FeatureEducationTipHandle(OpenToolDetailsTip()) }
        if descriptor == toolOutputShortcuts { return FeatureEducationTipHandle(ToolOutputShortcutsTip()) }
        if descriptor == answerPrompt { return FeatureEducationTipHandle(AnswerPromptTip()) }
        if descriptor.id == busySendMode.id { return FeatureEducationTipHandle(BusySendModeTip()) }
        if descriptor == reviewCommentSelection { return FeatureEducationTipHandle(ReviewCommentSelectionTip()) }
        if descriptor.id == topBarMoreTools.id { return FeatureEducationTipHandle(TopBarMoreToolsTip()) }
        return nil
    }

    struct OpenToolDetailsTip: Tip {
        var title: Text { Text(FeatureEducationTips.openToolDetails.title) }
        var message: Text? { Text(FeatureEducationTips.openToolDetails.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.openToolDetails.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }

    struct ToolOutputShortcutsTip: Tip {
        var title: Text { Text(FeatureEducationTips.toolOutputShortcuts.title) }
        var message: Text? { Text(FeatureEducationTips.toolOutputShortcuts.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.toolOutputShortcuts.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }

    struct AnswerPromptTip: Tip {
        var title: Text { Text(FeatureEducationTips.answerPrompt.title) }
        var message: Text? { Text(FeatureEducationTips.answerPrompt.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.answerPrompt.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }

    struct BusySendModeTip: Tip {
        var title: Text { Text(FeatureEducationTips.busySendMode.title) }
        var message: Text? { Text(FeatureEducationTips.busySendMode.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.busySendMode.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }

    struct TopBarMoreToolsTip: Tip {
        var title: Text { Text(FeatureEducationTips.topBarMoreTools.title) }
        var message: Text? { Text(FeatureEducationTips.topBarMoreTools.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.topBarMoreTools.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }

    struct ReviewCommentSelectionTip: Tip {
        var title: Text { Text(FeatureEducationTips.reviewCommentSelection.title) }
        var message: Text? { Text(FeatureEducationTips.reviewCommentSelection.message) }
        var image: Image? { Icons.symbol(FeatureEducationTips.reviewCommentSelection.icon).image }
        var options: [any TipOption] { MaxDisplayCount(1) }
    }
}

/// The two ways a tip ends, so no caller names TipKit's `Tips.InvalidationReason`.
enum FeatureEducationTipInvalidation {
    /// The person closed the banner.
    case closed
    /// The person did the thing the tip teaches.
    case actionPerformed
}

/// One tip's TipKit surface, as closures: `Tip` has associated types, so an
/// erased tip cannot be called, and no `Tip` leaves this file.
private struct FeatureEducationTipHandle {
    let shouldDisplay: () -> Bool
    let displayUpdates: () -> AsyncStream<Bool>
    let invalidate: (FeatureEducationTipInvalidation) -> Void

    init<TipType: Tip>(_ tip: TipType) {
        shouldDisplay = { tip.shouldDisplay }
        displayUpdates = {
            AsyncStream { continuation in
                let observation = Task {
                    for await display in tip.shouldDisplayUpdates {
                        continuation.yield(display)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in observation.cancel() }
            }
        }
        invalidate = { reason in
            switch reason {
            case .closed: tip.invalidate(reason: .tipClosed)
            case .actionPerformed: tip.invalidate(reason: .actionPerformed)
            }
        }
    }
}

/// The tip definitions above, in descriptor terms: the only way another file
/// asks about a tip.
///
/// The app uses `live`. A test passes its own presenter so its claims do not
/// read TipKit's shared datastore.
@MainActor
struct FeatureEducationTipPresenter {
    static let live = Self(
        shouldDisplay: { FeatureEducationTips.tip(for: $0)?.shouldDisplay() ?? false },
        displayUpdates: {
            FeatureEducationTips.tip(for: $0)?.displayUpdates() ?? AsyncStream<Bool> { $0.finish() }
        },
        invalidate: { descriptor, reason in
            FeatureEducationTips.tip(for: descriptor)?.invalidate(reason)
        }
    )

    private let isEligible: (FeatureEducationTipDescriptor) -> Bool
    private let eligibilityUpdates: (FeatureEducationTipDescriptor) -> AsyncStream<Bool>
    private let endTip: (FeatureEducationTipDescriptor, FeatureEducationTipInvalidation) -> Void

    init(
        shouldDisplay: @escaping (FeatureEducationTipDescriptor) -> Bool,
        displayUpdates: @escaping (FeatureEducationTipDescriptor) -> AsyncStream<Bool>,
        invalidate: @escaping (FeatureEducationTipDescriptor, FeatureEducationTipInvalidation) -> Void
    ) {
        isEligible = shouldDisplay
        eligibilityUpdates = displayUpdates
        endTip = invalidate
    }

    func shouldDisplay(_ descriptor: FeatureEducationTipDescriptor) -> Bool {
        isEligible(descriptor)
    }

    /// Eligibility as it changes; the stream ends when its observer is cancelled.
    func displayUpdates(for descriptor: FeatureEducationTipDescriptor) -> AsyncStream<Bool> {
        eligibilityUpdates(descriptor)
    }

    func invalidate(_ descriptor: FeatureEducationTipDescriptor, reason: FeatureEducationTipInvalidation) {
        endTip(descriptor, reason)
    }
}
