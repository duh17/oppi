import UIKit

private struct ExtensionSurfaceHeaderText {
    let title: String
    let subtitle: String?

    init(title rawTitle: String, statusText rawStatusText: String?) {
        let title = rawTitle.trimmedNonEmpty ?? "Extension"
        guard let statusText = rawStatusText.trimmedNonEmpty else {
            self.title = title
            self.subtitle = nil
            return
        }
        if statusText.hasExtensionSurfaceWordPrefix(title) {
            self.title = statusText
            self.subtitle = nil
        } else {
            self.title = title
            self.subtitle = statusText
        }
    }
}

/// One entry of an extension placement's strip: what its pill and its drawer draw
/// (`ExtensionSurfacePanelView`).
enum ExtensionSurfaceStripEntry: Equatable {
    case title(String)
    case status(id: String, key: String, text: String)
    case native(ExtensionNativeSurfaceState, statusText: String?)
    case widget(ExtensionWidgetState, statusText: String?, titleOverride: String?)
    case messageQueue(steeringCount: Int, followUpCount: Int, photoCount: Int, fileCount: Int, words: BusySendWords)
    /// A chat view, from the chat's index (`ChatViews`): the pill is its summary, the drawer its
    /// page. `opensInPane`: its tap opens the pane beside the chat instead of the drawer.
    case chatView(ChatViewPill, opensInPane: Bool)

    var id: String {
        switch self {
        case .title: "title"
        case .status(let id, _, _): "status:\(id)"
        case .native(let nativeSurface, _): "native:\(nativeSurface.key)"
        case .widget(let widget, _, _): "widget:\(widget.key)"
        case .messageQueue: "message-queue"
        case .chatView(let pill, _): "view:\(pill.id)"
        }
    }

    var title: String {
        switch self {
        case .title(let title):
            return title
        case .status(_, let key, _):
            return key
        case .native(let nativeSurface, _):
            let title = nativeSurface.surface.presentation.title?.trimmedNonEmpty
            return title ?? nativeSurface.key.trimmedNonEmpty ?? "Extension"
        case .widget(let widget, let statusText, let titleOverride):
            let rawTitle = titleOverride?.trimmedNonEmpty ?? widget.key.trimmedNonEmpty ?? "Extension widget"
            return ExtensionSurfaceHeaderText(title: rawTitle, statusText: statusText).title
        case .chatView(let pill, _):
            return pill.title.trimmedNonEmpty ?? "Extension"
        case .messageQueue:
            return "Message Queue"
        }
    }

    var subtitle: String? {
        switch self {
        case .title:
            return nil
        case .status(_, _, let text):
            return text.trimmedNonEmpty
        case .native(let nativeSurface, let statusText):
            return statusText?.trimmedNonEmpty
                ?? nativeSurface.surface.presentation.subtitle?.trimmedNonEmpty
                ?? Self.nativePreviewText(nativeSurface.surface)
        case .widget(let widget, let statusText, let titleOverride):
            let rawTitle = titleOverride?.trimmedNonEmpty ?? widget.key.trimmedNonEmpty ?? "Extension widget"
            let header = ExtensionSurfaceHeaderText(title: rawTitle, statusText: statusText)
            if let subtitle = header.subtitle {
                return subtitle
            }
            return widget.lines
                .map { ANSIParser.strip($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && $0 != header.title }
        case .chatView(let pill, _):
            return pill.detail(at: Date())
        case .messageQueue(let steeringCount, let followUpCount, _, _, let words):
            return MessageQueueAttachmentPresentation.countSubtitle(
                steeringCount: steeringCount,
                followUpCount: followUpCount,
                words: words
            )
        }
    }

    var mediaSubtitle: String? {
        guard case .messageQueue(_, _, let photoCount, let fileCount, _) = self else { return nil }
        return MessageQueueAttachmentPresentation.mediaHint(photoCount: photoCount, fileCount: fileCount)
    }

    var kindLabel: String {
        switch self {
        case .title: "title"
        case .status: "status"
        case .native: "surface"
        case .widget: "widget"
        case .messageQueue: "queue"
        case .chatView: "view"
        }
    }

    var identifierSuffix: String {
        switch self {
        case .title(let title): "title-\(title.extensionAccessibilityIdentifierComponent)"
        case .status(_, let key, _): "status-\(key.extensionAccessibilityIdentifierComponent)"
        case .native(let nativeSurface, _): nativeSurface.surface.id.extensionAccessibilityIdentifierComponent
        case .widget(let widget, _, _): widget.key.extensionAccessibilityIdentifierComponent
        case .messageQueue: "message-queue"
        case .chatView(let pill, _): "view-\(pill.id.extensionAccessibilityIdentifierComponent)"
        }
    }

    var tallies: [PluginScreenTally] {
        guard case .chatView(let pill, _) = self else { return [] }
        return pill.visibleTallies
    }

    /// Elapsed time and progress shown after `tallies` on a chat view pill.
    var talliesTrailingDetail: String? {
        guard case .chatView(let pill, _) = self else { return nil }
        return pill.trailingDetail(at: Date())
    }

    var stateTone: ExtensionSurfaceStripTone {
        switch self {
        case .native(let nativeSurface, _): Self.nativeTone(nativeSurface.surface)
        case .chatView(let pill, _): ExtensionSurfaceStripTone(viewTone: pill.status?.tone ?? pill.visibleTallies.first?.tone)
        case .widget, .status: .accent
        case .messageQueue(let steeringCount, let followUpCount, _, _, _):
            steeringCount + followUpCount > 0 ? .success : .neutral
        case .title: .neutral
        }
    }

    /// The pill's leading icon in place of its tone dot; a chat view's name without a drawing shows the chat's wrench.
    var leadingIcon: IconRef? {
        switch self {
        case .messageQueue: .role(.entityMessageQueue)
        case .chatView(let pill, _): pill.symbol?.trimmedNonEmpty.map(IconRef.symbol)
        default: nil
        }
    }

    /// The id a panel pane shows this entry by (`PaneRoute.panel`): a native widget or a chat view;
    /// nil for an entry a pane cannot show.
    var panelSurfaceId: String? {
        switch self {
        case .native(let nativeSurface, _): nativeSurface.surface.id
        case .chatView(let pill, _): pill.id
        case .title, .status, .widget, .messageQueue: nil
        }
    }

    /// A chat view that opens in a pane where the chat has one: its pill opens the pane, with no
    /// drawer.
    var opensPanel: Bool {
        switch self {
        case .chatView(_, let opensInPane): opensInPane
        default: false
        }
    }

    /// Native surfaces and terminal widgets open full screen on a double tap.
    var supportsFullScreen: Bool {
        switch self {
        case .native, .widget: true
        case .title, .status, .messageQueue, .chatView: false
        }
    }

    private static func nativePreviewText(_ surface: ExtensionUINativeSurface) -> String? {
        for block in surface.nativeDisplayBlocks {
            switch block {
            case .activityList(_, let rows):
                if let row = rows.first {
                    return row.subtitle?.trimmedNonEmpty ?? row.detail?.trimmedNonEmpty ?? row.title.trimmedNonEmpty
                }
            case .text(_, let spans):
                let text = spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            case .markdown(_, let markdown):
                if let text = markdown.trimmedNonEmpty { return text }
            case .progress(_, let label, let value, let indeterminate):
                if let label = label?.trimmedNonEmpty { return label }
                if indeterminate == true { return "In progress" }
                if let fraction = ExtensionNativeBlockPresentation.normalizedProgress(value) {
                    return "\(Int((fraction * 100).rounded()))%"
                }
            case .section(_, let title, let subtitle, _):
                if let subtitle = subtitle?.trimmedNonEmpty { return subtitle }
                if let title = title?.trimmedNonEmpty { return title }
            case .terminal(_, let lines, _):
                let text = lines.first?.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if let text, !text.isEmpty { return text }
            case .code(_, let language, _):
                return language?.trimmedNonEmpty ?? "Code"
            case .table(_, let columns, let rows, _):
                if let first = columns.first?.trimmedNonEmpty { return first }
                return rows.isEmpty ? "Table" : "\(rows.count) rows"
            case .chart(_, let kind, let title, let labels, _, _):
                return title?.trimmedNonEmpty ?? "\(kind) · \(labels.count)"
            case .divider, .spacer, .unsupported:
                continue
            }
        }
        return surface.fallbackDisplayLines.first?.trimmedNonEmpty
    }

    private static func nativeTone(_ surface: ExtensionUINativeSurface) -> ExtensionSurfaceStripTone {
        // Rows of lists at the top level and inside sections.
        func rows(_ blocks: [ExtensionUINativeBlock]) -> [ExtensionUIActivityRow] {
            blocks.flatMap { block -> [ExtensionUIActivityRow] in
                switch block {
                case .activityList(_, let rows): rows
                case .section(_, _, _, let children): rows(children.compactMap(\.nativeDisplayBlock))
                default: []
                }
            }
        }
        let rows = rows(surface.nativeDisplayBlocks)
        let tones = Set(rows.map { ExtensionNativeBlockPresentation.activityTone($0.state) })
        // The strip shows the most urgent row state; inactive and unknown rows leave it accent.
        let priority: [(ExtensionNativeBlockPresentation.ActivityTone, ExtensionSurfaceStripTone)] = [
            (.error, .danger), (.warning, .warning), (.running, .running), (.queued, .queued), (.success, .success),
        ]
        return priority.first { tones.contains($0.0) }?.1 ?? .accent
    }
}

enum ExtensionSurfaceStripTone {
    case neutral, accent, running, queued, success, warning, danger

    /// A view status's tone word (`secondary`, `accent`, `success`, `warning`, `danger`); none, or
    /// one this app does not know, is the accent every surface pill starts from.
    init(viewTone: String?) {
        self = switch viewTone {
        case "secondary": .neutral
        case "success": .success
        case "warning": .warning
        case "danger": .danger
        default: .accent
        }
    }

    func color(_ palette: ThemePalette) -> UIColor {
        switch self {
        case .neutral: palette.comment
        case .accent: palette.cyan
        case .running: palette.blue
        case .queued: palette.purple
        case .success: palette.green
        case .warning: palette.orange
        case .danger: palette.red
        }
    }
}
