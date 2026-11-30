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
    case messageQueue(steeringCount: Int, followUpCount: Int, photoCount: Int, fileCount: Int)
    /// A composable (v2) surface: the pill is its header, the drawer its cards.
    case composable(ExtensionComposableSurfaceState)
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
        case .composable(let entry): "composable:\(entry.surface.id)"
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
        case .composable(let entry):
            let header = entry.surface.header.title.trimmedNonEmpty
            return header ?? entry.surface.title.trimmedNonEmpty ?? "Extension"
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
        case .composable(let entry):
            // A failure speaks in the pill: the card that failed supplies the words, so the strip
            // carries the reason without promoting extension output into the timeline.
            if let failure = Self.composableFailureText(entry.surface) { return failure }
            return entry.surface.header.subtitle.trimmedNonEmpty
        case .chatView(let pill, _):
            return pill.detail(at: Date())
        case .messageQueue(let steeringCount, let followUpCount, _, _):
            return MessageQueueAttachmentPresentation.countSubtitle(
                steeringCount: steeringCount,
                followUpCount: followUpCount
            )
        }
    }

    static func composableFailureText(_ surface: ExtensionUISurface) -> String? {
        for section in surface.sections {
            guard let base = section.base, base.state.kind == "failure" else { continue }
            return base.state.message.trimmedNonEmpty
                ?? base.state.title.trimmedNonEmpty
                ?? base.header.title.trimmedNonEmpty
        }
        return nil
    }

    var mediaSubtitle: String? {
        guard case .messageQueue(_, _, let photoCount, let fileCount) = self else { return nil }
        return MessageQueueAttachmentPresentation.mediaHint(photoCount: photoCount, fileCount: fileCount)
    }

    var kindLabel: String {
        switch self {
        case .title: "title"
        case .status: "status"
        case .native: "surface"
        case .widget: "widget"
        case .messageQueue: "queue"
        case .composable: "surface"
        case .chatView: "view"
        }
    }

    /// The strip draws the surface's own pill line instead of the title and subtitle.
    var hasComposedPill: Bool {
        guard case .composable(let composable) = self else { return false }
        return composable.surface.pill != nil && Self.composableFailureText(composable.surface) == nil
    }

    var identifierSuffix: String {
        switch self {
        case .title(let title): "title-\(title.extensionAccessibilityIdentifierComponent)"
        case .status(_, let key, _): "status-\(key.extensionAccessibilityIdentifierComponent)"
        case .native(let nativeSurface, _): nativeSurface.surface.id.extensionAccessibilityIdentifierComponent
        case .widget(let widget, _, _): widget.key.extensionAccessibilityIdentifierComponent
        case .messageQueue: "message-queue"
        case .composable(let entry):
            "surface-\(ExtensionSurfaceIdentity.key(entry.surface.id))"
        case .chatView(let pill, _): "view-\(pill.id.extensionAccessibilityIdentifierComponent)"
        }
    }

    var stateTone: ExtensionSurfaceStripTone {
        switch self {
        case .native(let nativeSurface, _): Self.nativeTone(nativeSurface.surface)
        case .composable(let entry): Self.composableTone(entry.surface)
        case .chatView(let pill, _): ExtensionSurfaceStripTone(viewTone: pill.status?.tone)
        case .widget, .status: .accent
        case .messageQueue(let steeringCount, let followUpCount, _, _):
            steeringCount + followUpCount > 0 ? .success : .neutral
        case .title: .neutral
        }
    }

    var leadingSystemImage: String? {
        switch self {
        case .messageQueue: "text.append"
        case .chatView(let pill, _): pill.symbol.flatMap { UIImage(systemName: $0) == nil ? nil : $0 }
        default: nil
        }
    }

    /// The surface id a panel pane shows this entry by (`PaneRoute.panel`): a native or
    /// composable surface; nil for an entry that is not a surface.
    var panelSurfaceId: String? {
        switch self {
        case .native(let nativeSurface, _): nativeSurface.surface.id
        case .composable(let entry): entry.surface.id
        case .chatView(let pill, _): pill.id
        case .title, .status, .widget, .messageQueue: nil
        }
    }

    /// The surface's pill opens its pane, with no drawer (`placement.kind: "panel"`), as does a
    /// chat view that opens in a pane where the chat has one.
    var opensPanel: Bool {
        switch self {
        case .composable(let entry): entry.surface.placement.opensPanel
        case .chatView(_, let opensInPane): opensInPane
        default: false
        }
    }

    /// Native surfaces and terminal widgets open full screen on a double tap. A composable
    /// drawer holds controls, so it offers a button once its body outgrows the cap instead.
    var supportsFullScreen: Bool {
        switch self {
        case .native, .widget: true
        case .title, .status, .messageQueue, .composable, .chatView: false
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

    /// A failure is the danger tone whatever the cards declared; otherwise the first card's tone
    /// carries the surface's urgency.
    private static func composableTone(_ surface: ExtensionUISurface) -> ExtensionSurfaceStripTone {
        if composableFailureText(surface) != nil { return .danger }
        for section in surface.sections {
            guard let base = section.base else { continue }
            switch ExtensionSurfaceTone(raw: base.tone) {
            case .danger: return .danger
            case .warning: return .warning
            case .success: return .success
            case .accent: return .accent
            case .neutral: continue
            }
        }
        return .accent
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
