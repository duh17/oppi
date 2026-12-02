import GhosttyVt
import UIKit

/// Comments on terminal output: a selection in the grid stages a review comment
/// (`ReviewCommentStore`, through `ChatReviewCommentsController`), and the bar
/// sends what is staged to the program in front as one Markdown block
/// (`ReviewCommentsMarkdown`).
///
/// One stash per terminal screen (`SSHTerminalIdentity`): a host's own
/// terminal, a folder terminal, or a Rex session, never a pane, so a comment on
/// one pane can go to the agent in another.
enum SSHTerminalCommentScope {
    /// The stash's key under `ReviewCommentLocalScope.terminal`. A screen with no
    /// saved host (a preview) is named by its label; nil when it has neither.
    static func key(profileID: UUID?, folder: String?, rexSession: String?, hostLabel: String) -> String? {
        if let profileID {
            if let rexSession { return "\(profileID.uuidString).rex.\(rexSession)" }
            if let folder { return "\(profileID.uuidString).folder.\(folder)" }
            return profileID.uuidString
        }
        let label = hostLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        return rexSession.map { "\(label).rex.\($0)" } ?? "\(label)"
    }

    /// Where a comment's text came from, as the stash and the sent block name it:
    /// `<host> · <pane title or program>`, or the host alone when the terminal
    /// shows neither.
    static func label(host: String, paneTitle: String, program: String?) -> String {
        let title = paneTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = title.isEmpty ? program?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : title
        return place.isEmpty ? host : "\(host) \u{00B7} \(place)"
    }
}

/// Where the grid's Comment goes: the screen's router (its stash, quick
/// comments, and dictation) and the place a comment names (`SSHTerminalCommentScope.label`).
struct SSHTerminalCommentTarget {
    let router: ReviewCommentSelectionRouter
    /// Runs as a comment bubble opens, before it can start dictation: the
    /// screen claims the shared voice manager then, not when a menu is built.
    let willOpen: () -> Void
    let source: ReviewCommentSourceContext
}

/// What the bar's comment Send does with the staged comments now. A coding agent
/// in front (OSC 7501, `SSHTerminalAgentDetection.agentApp`) that is at rest or
/// working, and that asked for bracketed paste, takes them as a message: the
/// block is pasted and Return pressed. Anything else gets them as a paste
/// through the paste confirmation, and Return is never pressed: a shell or an
/// editor; an agent blocked on a question, where Return would pick its
/// highlighted answer; an agent in error; and a program without bracketed
/// paste, where every pasted line would submit.
enum SSHTerminalCommentDelivery: Equatable {
    case send
    case paste

    init(root: SSHTerminalProgramStatusStore.Record?, app: String, bracketedPaste: Bool) {
        guard bracketedPaste, let root, SSHTerminalAgentDetection.agentApp(root: root, app: app) != nil else {
            self = .paste
            return
        }
        switch root.state {
        case GHOSTTY_PROGRAM_STATUS_STATE_IDLE, GHOSTTY_PROGRAM_STATUS_STATE_DONE, GHOSTTY_PROGRAM_STATUS_STATE_WORKING:
            self = .send
        default:
            self = .paste
        }
    }

    var title: String {
        switch self {
        case .send: String(localized: "Send")
        case .paste: String(localized: "Paste")
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .send: String(localized: "Send Comments")
        case .paste: String(localized: "Paste Comments")
        }
    }

    var symbol: String {
        switch self {
        case .send: ComposerPrimaryActionLook.sendSymbol
        case .paste: "doc.on.clipboard"
        }
    }

    /// The agent's message: `block` pasted (bracketed when the program asked for
    /// it), then Return, outside the one-shot modifier latch. Throws before
    /// anything is sent when the terminal is not connected or the paste is too large.
    @MainActor
    static func submit(_ block: String, on channel: SSHTerminalChannel) throws {
        try channel.paste(block, confirmed: true)
        channel.keys(SSHTerminalBarAction.enter.strokes)
    }

    /// Why nothing was sent, for the alert that says the comments stayed staged.
    static func failureMessage(_ error: any Error) -> String {
        let reason = switch error as? SSHTerminalError {
        case .disconnected: String(localized: "The terminal is not connected.")
        case .pasteTooLarge: String(localized: "The comments are longer than one paste can be (64 KiB). Remove some to send.")
        default: error.localizedDescription
        }
        return reason + " " + String(localized: "Your comments stay staged.")
    }
}

/// The bar's staged-comment control while the terminal's stash holds comments:
/// the chat's comment pill (its filled bubble and the count), which opens the
/// stash sheet, then the accent Send or Paste (`SSHTerminalCommentDelivery`).
/// Both sit in the bar itself, never in the … menu. Each bar surface owns one
/// (`SSHTerminalBarButtons.comments`); the screen decides what they do.
@MainActor
final class SSHTerminalCommentsControl {
    /// The two buttons take this many 44 pt bar items between them.
    static let itemSpan = 3
    static let stashWidth: CGFloat = 52
    static let sendWidth = CGFloat(itemSpan) * SSHTerminalGlassPill.itemWidth - stashWidth

    var openStash: () -> Void = {}
    var send: () -> Void = {}

    let stash = UIButton(type: .custom)
    let sendButton = UIButton(type: .custom)

    /// The buttons in bar order.
    var views: [UIView] { [stash, sendButton] }

    init() {
        stash.accessibilityIdentifier = "sshTerminal.comments"
        stash.accessibilityLabel = FullScreenReviewCommentStashControl.accessibilityLabel
        stash.accessibilityHint = String(localized: "Shows the staged comments")
        sendButton.accessibilityIdentifier = "sshTerminal.comments.send"
        for (button, width) in [(stash, Self.stashWidth), (sendButton, Self.sendWidth)] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.showsLargeContentViewer = true
            button.scalesLargeContentImage = true
            button.isHidden = true
            // Below required: a hidden item in a bar's stack collapses to zero.
            let fixedWidth = button.widthAnchor.constraint(equalToConstant: width)
            fixedWidth.priority = .required - 1
            NSLayoutConstraint.activate([fixedWidth, button.heightAnchor.constraint(equalToConstant: SSHTerminalGlassPill.height)])
        }
        stash.addAction(UIAction { [weak self] _ in self?.openStash() }, for: .touchUpInside)
        sendButton.addAction(UIAction { [weak self] _ in self?.send() }, for: .touchUpInside)
    }

    func apply(count: Int, delivery: SSHTerminalCommentDelivery, palette: ThemePalette, tint: UIColor) {
        let digits = count > 99 ? "99+" : "\(count)"
        var stashConfig = UIButton.Configuration.plain()
        // The chat pill's cyan bubble; the count takes the bar's tint.
        stashConfig.image = UIImage(
            systemName: FullScreenReviewCommentStashControl.systemImage,
            withConfiguration: SSHTerminalPillButton.symbolConfiguration
        )?.withTintColor(palette.ui.cyan, renderingMode: .alwaysOriginal)
        stashConfig.imagePadding = 4
        stashConfig.contentInsets = .zero
        var countText = AttributedString(digits)
        countText.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        countText.foregroundColor = tint
        stashConfig.attributedTitle = countText
        stash.configuration = stashConfig
        stash.accessibilityValue = FullScreenReviewCommentStashControl.accessibilityValue(for: count)
        stash.largeContentTitle = ReviewCommentStripChrome.pillCountText(count: count)
        stash.largeContentImage = stashConfig.image

        let colors = ComposerThemeColors(palette: palette)
        let look = ComposerPrimaryActionLook.send(busy: false, colors: colors)
        var sendConfig = UIButton.Configuration.filled()
        sendConfig.cornerStyle = .capsule
        sendConfig.baseBackgroundColor = look.fill
        sendConfig.baseForegroundColor = look.foreground
        sendConfig.image = UIImage(systemName: delivery.symbol)
        sendConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        sendConfig.imagePadding = 4
        sendConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        var sendText = AttributedString(delivery.title)
        sendText.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        sendConfig.attributedTitle = sendText
        // The capsule a little inside the pill's 36 pt, as Send and Stop keys draw theirs.
        sendConfig.background.backgroundInsets = NSDirectionalEdgeInsets(top: 3, leading: 2, bottom: 3, trailing: 4)
        sendButton.configuration = sendConfig
        sendButton.accessibilityLabel = delivery.accessibilityLabel
        sendButton.largeContentTitle = delivery.accessibilityLabel
        sendButton.largeContentImage = sendConfig.image
    }
}
