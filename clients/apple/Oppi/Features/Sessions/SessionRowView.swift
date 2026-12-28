import UIKit

/// The session row's identity column: the session's icon beside its title and
/// details, on the circle an Agent's own page shows its icon in. The size is the
/// person's choice (Settings › Session Rows › Icon Size, which also sizes the
/// Agents list's icons), and the column and
/// the text's start follow it, so a thread's strip and child rows line up on the
/// same text block at any size.
struct SessionRowIdentity: Equatable {
    let size: SessionIconSize
    /// The share of the size's circle a row draws: a compact row's is `compactScale`.
    var scale: CGFloat = 1

    /// The gap between the column and the text.
    static var spacing: CGFloat { 8 }
    /// The column's slack around the circle, per side.
    private static var slack: CGFloat { 2 }
    /// A compact row's circle, as a share of the size Settings holds.
    static var compactScale: CGFloat { 0.6 }

    /// The size Settings holds now.
    static var current: Self { Self(size: AppPreferenceStore.Appearance.sessionIconSize) }

    /// The circle's side.
    var side: CGFloat {
        let full: CGFloat = switch size {
        case .small: 32
        case .medium: 44
        case .large: 56
        }
        return (full * scale).rounded()
    }

    /// This identity drawn at `scale` of its size.
    func scaled(_ scale: CGFloat) -> Self {
        var scaled = self
        scaled.scale = scale
        return scaled
    }

    /// The column holding the circle, and where the text starts past it.
    var columnWidth: CGFloat { side + Self.slack * 2 }
    var textInset: CGFloat { columnWidth + Self.spacing }

    /// Where a thread's row at `depth` starts, for this identity's size. A
    /// first-level child starts one title column in, its icon where the root's
    /// title starts. A compact row (depth 2, listed in a lead's card at any
    /// depth below it) centers its smaller circle on its lead's icon, where the
    /// lead's tree guide drops.
    func indent(forDepth depth: Int) -> CGFloat {
        guard depth >= 2 else { return CGFloat(depth) * textInset }
        let compact = scaled(Self.compactScale)
        return textInset + ((columnWidth - compact.columnWidth) / 2).rounded()
    }
}

// MARK: - Session Row

/// Unified session row used in every session list and the Session Rows preview.
///
/// Three-line layout (`Layout.full`):
/// ```
/// ◉ Title                                      [time]
/// model summary [compactions] [worktree] question prompt
/// ▬ 25% · $27.45 · [doc] 4  [status pill]
/// ```
///
/// A pinned session's row in a list's Pinned section is one line
/// (`Layout.pinned`), so pins stay a short list of quick jumps:
/// ```
/// ◉ Title [lock]                                  Status
/// ```
/// The status sits where the time would, with the blocked badge before its
/// word. Nothing in it moves: no time ticks and the icon plays no burst.
///
/// A list row is one accessibility element whose label joins the visible
/// facts (`combinesAccessibility`); the preview keeps each fact its own
/// element so its checks can find them.
final class SessionRowView: UIView {
    /// How much the row shows: every detail, one line for a pinned session, or
    /// the two short lines of a compact row.
    enum Layout: Equatable, Sendable {
        case full
        case pinned
        /// A thread's child listed under a lead's card: a smaller circle
        /// (`SessionRowIdentity.compactScale`), the name on its own line, then its
        /// model and the one detail Settings › Session Rows › Row Detail picks, the
        /// session that started it when that is not the lead, the status, and the time.
        case compact
    }

    struct Content: Equatable {
        let presentation: SessionRowPresentation
        var lockBadge: ScopedLockState = .none
        /// A locked session shows its name only: no status, time, tallies, question
        /// text, search snippet, model, cost, context, or file counts.
        var hidesDetails = false
        /// Marks a durable-engine session (`Session.showsDurableMark(serverOffersClassic:)`).
        var isDurable = false
        /// The session has the app's live Live Voice call.
        var callBadge: SessionRowCallBadge?
        /// The row says the marks of a server with places (`ServerConnection.hasPlaces`), and nothing at rest.
        var hasPlaces = false
        /// The icon of the session's project, in place of the folder beside its name.
        var projectIcon: IconChoice?
        /// What a compact row shows beside its model and status; other layouts ignore it.
        var compactDetail = AppPreferenceStore.Appearance.sessionRowDetailDefault
        /// Whether the row tracks unseen done or error outcomes: it draws the attention dot and icon burst
        /// for them, and resolves the outcome as Done or Error. A row listed inside an expanded thread
        /// (depth >= 1) does not: it reads Done or Error whether seen or not and hides the dot; a blocked row
        /// keeps its dot everywhere.
        var showsUnseenOutcome = true
        /// Non-zero tallies from `inLists` chat views, shown on the metrics line.
        var tallies: [PluginScreenTally] = []

        /// The status word and state this row shows. A row inside an expanded thread ignores this device's
        /// seen state, so its finished outcome reads Done or Error as its status word and its card's fold
        /// counts it.
        var statusKind: SessionStatusKind {
            SessionStatusKind.resolve(
                session: presentation.session,
                pendingAskCount: presentation.pendingAskCount,
                seenAt: showsUnseenOutcome ? presentation.seenAt : nil
            )
        }

        /// Whether the row draws its attention dot and plays the icon burst: a blocked row always does, an
        /// unseen done or error outcome only where the row tracks it (`showsUnseenOutcome`).
        var showsAttention: Bool {
            guard !hidesDetails else { return false }
            let status = statusKind
            return status.isBlocked || (showsUnseenOutcome && status.needsAttention)
        }
    }

    /// Accessibility activation of a list row: the same open as a tap on the cell.
    var onActivate: (() -> Void)?
    /// Where the title and details start, past the identity icon, and how far in
    /// that is: a thread's child rows take their indent from it.
    var textLeadingAnchor: NSLayoutXAxisAnchor { column.leadingAnchor }
    /// The circle's center, where a thread's tree guide runs through a row.
    var iconCenterXAnchor: NSLayoutXAxisAnchor { iconContainer.centerXAnchor }
    var iconCenterYAnchor: NSLayoutYAxisAnchor { iconContainer.centerYAnchor }
    var iconBottomAnchor: NSLayoutYAxisAnchor { iconContainer.bottomAnchor }
    var textInset: CGFloat { identity.textInset }
    /// Where the row's text ends: the time in the title row, the status under the details.
    var textTrailingAnchor: NSLayoutXAxisAnchor { column.trailingAnchor }

    private let combinesAccessibility: Bool
    private let layout: Layout
    private var content: Content?
    private var display = SessionRowDisplay.standard
    private var style = SessionRowStyle.for(ThemeRuntimeState.currentThemeID())
    /// The icon size this row draws now, and the constraints the next one moves.
    private var identity = SessionRowIdentity.current
    private var identityObserver: NSObjectProtocol?

    private let iconContainer = UIView()
    private var icon = SessionGridBadgeView(iconSize: SessionRowIdentity.current.side, shape: .circle)
    private var iconColumnWidth: NSLayoutConstraint?
    private var iconColumnHeight: NSLayoutConstraint?
    private var iconWidth: NSLayoutConstraint?
    private var iconHeight: NSLayoutConstraint?
    private let attentionDot = UIView()
    private let column = UIStackView()

    private let titleRow = UIStackView()
    private let titleLabel = UILabel()
    private let lockLabel = UILabel()
    private let durableLabel = UILabel()
    private let callLabel = UILabel()
    private let timeLabel = UILabel()
    private let snippetLabel = UILabel()

    /// Context over metrics and status. The order is fixed.
    private let firstRow = UIStackView()
    private let secondRow = UIStackView()
    private let firstSpacer = SessionRowSpacer()
    private let secondSpacer = SessionRowSpacer()

    private let contextCluster = UIStackView()
    private let workspaceLabel = SessionRowWorkspaceView()
    private let modelStack = UIStackView()
    private let providerIcon = UIImageView()
    private let modelLabel = UILabel()
    private let compactionLabel = UILabel()
    private let worktreeIcon = UIImageView()
    private let attentionLabel = UILabel()
    private let mirrorIndicator = TerminalMirrorIndicatorUIView()

    private let metricsCluster = UIStackView()
    /// A compact row's model and one detail (`SessionRowDetail`), at the start of its second line.
    private let compactDetail = UIStackView()
    private let gauge = SessionContextGaugeView()
    private let incognitoBadge = InsetLabel(insets: UIEdgeInsets(top: 1, left: 6, bottom: 1, right: 6), capsule: true)
    private let costLabel = UILabel()
    private let filesLabel = UILabel()
    private let talliesLabel = UILabel()

    private let statusCluster = UIStackView()
    private let blockedBadge = UIImageView()
    private let statusLabel = UILabel()

    private var topPadding: NSLayoutConstraint?
    private var bottomPadding: NSLayoutConstraint?
    private var trailingPadding: NSLayoutConstraint?
    private var iconTop: NSLayoutConstraint?
    /// The session whose attention this row's icon has already played for, so
    /// a reload of the same attention does not play it again. Nil while the
    /// row shows no attention, which arms the next burst.
    private var announcedAttention: String?
    private var lastApplied: (display: SessionRowDisplay, themeID: ThemeID, iconAssetCache: IconAssetCache?)?
    private var clock: Timer?

    init(combinesAccessibility: Bool, layout: Layout = .full) {
        self.combinesAccessibility = combinesAccessibility
        self.layout = layout
        super.init(frame: .zero)
        isAccessibilityElement = combinesAccessibility
        buildHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let identityObserver {
            NotificationCenter.default.removeObserver(identityObserver)
        }
    }

    // MARK: Apply

    func apply(_ content: Content, display: SessionRowDisplay, themeID: ThemeID, iconAssetCache: IconAssetCache?) {
        style = SessionRowStyle.for(themeID)
        self.content = content
        self.display = display
        // A reused row takes the size Settings holds now, not the one it was built with.
        applyIdentity(currentIdentity)
        let presentation = content.presentation
        let session = presentation.session
        let status = content.statusKind
        let colors = style.colors

        icon.configure(
            sessionId: session.id,
            agentId: session.launch?.agentId,
            agentIcon: session.launch?.agentIcon,
            iconAssetCache: iconAssetCache
        )
        let showsAttention = content.showsAttention
        if layout != .pinned {
            announceAttention(needsAttention: showsAttention, sessionId: session.id)
        }
        attentionDot.isHidden = !showsAttention
        attentionDot.backgroundColor = style.tint(status)

        lastApplied = (display, themeID, iconAssetCache)
        column.spacing = layout == .compact ? 2 : 3
        topPadding?.constant = 2
        bottomPadding?.constant = 2
        trailingPadding?.constant = -Self.trailingInset
        // The icon sits 1 pt below the text's top.
        iconTop?.constant = 3

        titleLabel.text = session.displayTitle
        titleLabel.textColor = colors.fg
        SessionRowText.setLockBadge(content.lockBadge, on: lockLabel, color: colors.comment, key: session.id)
        durableLabel.setHiddenIfChanged(!content.isDurable)
        durableLabel.attributedText = SessionRowText.symbol(.symbol("infinity"), style: .caption2, weight: .semibold, color: colors.comment)
        durableLabel.accessibilityIdentifier = "session.durableMarker.\(session.id)"
        applyCallBadge(content.callBadge, sessionId: session.id)
        if layout == .pinned {
            // One line: the status where the time would be, and nothing that ticks.
            applyStatus(status)
            setNeedsLayout()
            return
        }
        timeLabel.setHiddenIfChanged(!showsTime)
        timeLabel.textColor = colors.comment
        updateTime()

        if layout == .compact {
            applyCompact(presentation, status: status, detail: content.hidesDetails ? nil : content.compactDetail)
        } else if content.hidesDetails {
            applyLocked(status: status, isIncognito: session.ephemeral == true, sessionId: session.id)
        } else {
            applyDetails(presentation, status: status, tallies: content.tallies)
        }
        // Settle the arrangement before the cell measures it: a locked row hides
        // the first detail line, and that answer must not carry over from the
        // previous content.
        _ = arrangeDetailRows()
        setNeedsLayout()
        if window != nil { startClock() }
    }

    /// Draws the circle, its column, and the text past it at `next`. A row on
    /// screen takes the new size in place, so the list under Settings redraws as
    /// the person chooses instead of waiting for a reload; the collection
    /// re-measures the cell because its constraints changed
    /// (`selfSizingInvalidation`), so the row is only as tall as the size needs.
    func applyIdentity(_ next: SessionRowIdentity) {
        guard next != identity else { return }
        identity = next
        icon.setIconSize(next.side)
        iconColumnWidth?.constant = next.columnWidth
        iconColumnHeight?.constant = next.columnWidth
        iconWidth?.constant = next.side
        iconHeight?.constant = next.side
        setNeedsLayout()
    }

    /// Whether the row shows its time: as Details › Time says, except on a compact row whose Row Detail is
    /// Time, the one detail that row shows.
    private var showsTime: Bool {
        guard content?.hidesDetails != true else { return false }
        return display.showsTime || (layout == .compact && content?.compactDetail == .time)
    }

    /// The size this row draws at now: Settings' size, at the compact share on a compact row.
    private var currentIdentity: SessionRowIdentity {
        layout == .compact ? SessionRowIdentity.current.scaled(SessionRowIdentity.compactScale) : .current
    }

    /// A compact row's second line: its model, then `detail` (none on a locked row), then the status and
    /// the time. Time as the detail moves the time into that line instead of showing it twice.
    private func applyCompact(_ presentation: SessionRowPresentation, status: SessionStatusKind, detail: SessionRowDetail?) {
        let session = presentation.session
        let colors = style.colors
        let timeLeads = detail == .time
        if timeLeads, timeLabel.superview !== compactDetail {
            compactDetail.addArrangedSubview(timeLabel)
        } else if !timeLeads, timeLabel.superview !== secondRow {
            secondRow.addArrangedSubview(timeLabel)
        }

        let percent = detail == .context ? SessionContextUsage.fraction(of: session) : nil
        gauge.setHiddenIfChanged(percent == nil)
        if let percent { gauge.apply(percent: percent, colors: colors) }
        applyCost(detail == .cost ? session.cost : 0)
        applyModel(content?.hidesDetails == true ? nil : presentation.visibleModelSummaries.first)
        let workspace = detail == .workspace ? presentation.workspaceContext ?? session.workspaceName : nil
        workspaceLabel.setHiddenIfChanged(workspace?.isEmpty != false)
        if let workspace, !workspace.isEmpty { applyWorkspace(workspace) }
        applyFiles(detail == .files ? (session.changeStats?.filesChanged ?? 0) : 0, session: session)
        applyStatus(status)
    }

    private func applyWorkspace(_ name: String) {
        workspaceLabel.apply(
            name, isProject: content?.hasPlaces == true, icon: content?.projectIcon, assets: lastApplied?.iconAssetCache,
            color: style.colors.fgDim
        )
    }

    private func applyLocked(status: SessionStatusKind, isIncognito: Bool, sessionId: String) {
        snippetLabel.setHiddenIfChanged(true)
        contextCluster.setHiddenIfChanged(true)
        mirrorIndicator.setHiddenIfChanged(true)
        gauge.setHiddenIfChanged(true)
        costLabel.setHiddenIfChanged(true)
        filesLabel.setHiddenIfChanged(true)
        incognitoBadge.setHiddenIfChanged(!isIncognito)
        applyIncognito()
        applyTallies([], sessionId: sessionId)
        metricsCluster.setHiddenIfChanged(metricsCluster.arrangedSubviews.allSatisfy(\.isHidden))
        applyStatus(status)
    }

    private func applyDetails(_ presentation: SessionRowPresentation, status: SessionStatusKind, tallies: [PluginScreenTally]) {
        let session = presentation.session
        let colors = style.colors

        // The line under the title: a search match, else why a session stopped on an error.
        if let snippet = presentation.searchSnippet {
            snippetLabel.setHiddenIfChanged(false)
            snippetLabel.attributedText = SessionRowText.snippet(snippet, color: colors.fgDim, highlight: colors.yellow)
            snippetLabel.accessibilityIdentifier = nil
        } else if let reason = session.stoppedErrorReason {
            snippetLabel.setHiddenIfChanged(false)
            snippetLabel.attributedText = NSAttributedString(string: reason, attributes: [
                .font: UIFont.scaled(.caption1),
                .foregroundColor: colors.fgDim,
            ])
            snippetLabel.accessibilityIdentifier = "session.errorReason.\(session.id)"
        } else {
            snippetLabel.setHiddenIfChanged(true)
        }

        // Context: workspace, model, compactions, worktree, the ask prompt.
        if let workspace = presentation.workspaceContext, !workspace.isEmpty {
            workspaceLabel.setHiddenIfChanged(false)
            applyWorkspace(workspace)
        } else {
            workspaceLabel.setHiddenIfChanged(true)
        }

        applyModel(display.showsModel ? presentation.visibleModelSummaries.first : nil)

        let compactions = display.showsCompactions ? (session.changeStats?.compactionCount ?? 0) : 0
        compactionLabel.setHiddenIfChanged(compactions == 0)
        if compactions > 0 {
            compactionLabel.attributedText = SessionRowText.symbolAndText(
                .symbol("arrow.triangle.2.circlepath"), "\(compactions)", style: .caption2, symbolWeight: .semibold,
                textWeight: .regular, monospacedDigits: true, color: colors.comment
            )
            compactionLabel.accessibilityLabel = SessionRowMetricsFormatting.compactionAccessibilityLabel(compactions)
        }

        let worktree = SessionWorktreeIndicatorPresentation(session: session)
        worktreeIcon.setHiddenIfChanged(worktree == nil)
        if let worktree {
            worktreeIcon.image = WorktreeGlyph.image(textStyle: .caption2)
            worktreeIcon.tintColor = colors.purple
            worktreeIcon.accessibilityLabel = worktree.accessibilityLabel
            worktreeIcon.accessibilityValue = worktree.worktreeId
        }

        if let attention = presentation.attentionText, !attention.isEmpty {
            attentionLabel.setHiddenIfChanged(false)
            attentionLabel.text = attention
            attentionLabel.textColor = colors.fgDim
            attentionLabel.accessibilityIdentifier = "session.attentionPreview.\(session.id)"
        } else {
            attentionLabel.setHiddenIfChanged(true)
        }
        contextCluster.setHiddenIfChanged(contextCluster.arrangedSubviews.allSatisfy(\.isHidden))

        let mirror = TerminalMirrorIndicatorPresentation(session: session)
        mirrorIndicator.setHiddenIfChanged(mirror == nil)
        if let mirror { mirrorIndicator.apply(mirror) }

        // Metrics: context usage, Incognito, cost, files touched.
        let percent = display.showsContextUsage ? SessionContextUsage.fraction(of: session) : nil
        gauge.setHiddenIfChanged(percent == nil)
        if let percent { gauge.apply(percent: percent, colors: colors) }

        incognitoBadge.setHiddenIfChanged(session.ephemeral != true)
        applyIncognito()

        applyCost(display.showsCost ? session.cost : 0)
        applyFiles(display.showsFilesTouched ? (session.changeStats?.filesChanged ?? 0) : 0, session: session)
        applyTallies(tallies, sessionId: session.id)
        metricsCluster.setHiddenIfChanged(metricsCluster.arrangedSubviews.allSatisfy(\.isHidden))

        applyStatus(status)
    }

    /// Non-zero tallies from `inLists` chat views on the metrics line; zero values are omitted.
    private func applyTallies(_ tallies: [PluginScreenTally], sessionId: String) {
        let visible = tallies.filter { $0.value > 0 }
        guard !visible.isEmpty, let palette = lastApplied?.themeID.palette,
              let text = PluginScreenStyle.talliesText(visible, font: UIFont.scaled(.caption1, .medium), palette: palette) else {
            talliesLabel.setHiddenIfChanged(true)
            talliesLabel.attributedText = nil
            talliesLabel.accessibilityLabel = nil
            talliesLabel.accessibilityIdentifier = nil
            metricsCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
            return
        }
        talliesLabel.setHiddenIfChanged(false)
        talliesLabel.attributedText = text
        talliesLabel.accessibilityLabel = visible.map { "\($0.value) \($0.title)" }.joined(separator: ", ")
        talliesLabel.accessibilityIdentifier = "session.tallies.\(sessionId)"
        metricsCluster.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    }

    /// The model's provider mark and name; nil hides them.
    private func applyModel(_ model: SessionModelSummary?) {
        modelStack.setHiddenIfChanged(model == nil)
        guard let model else { return }
        providerIcon.setHiddenIfChanged(model.provider.isEmpty)
        if !model.provider.isEmpty {
            providerIcon.image = model.providerName.map { EntityIcon.image(.modelNamed(model.rawModel, $0), size: 11) }
                ?? EntityIcon.image(.model(model.rawModel), size: 11)
            providerIcon.accessibilityLabel = providerLogoAssetName(modelMakerProviderKey(model.rawModel) ?? model.provider) == nil
                ? providerMonogram(model.provider, name: model.providerName)
                : nil
        }
        modelLabel.text = model.label
        modelLabel.textColor = style.colors.fgDim
    }

    /// The cost; unknown or zero is absent, never "$0.00".
    private func applyCost(_ cost: Double) {
        costLabel.setHiddenIfChanged(cost <= 0)
        guard cost > 0 else { return }
        costLabel.text = SessionFormatting.costString(cost)
        costLabel.textColor = style.colors.fgDim
    }

    /// The files the session touched; none hides the count.
    private func applyFiles(_ files: Int, session: Session) {
        filesLabel.setHiddenIfChanged(files == 0)
        guard files > 0 else { return }
        filesLabel.attributedText = SessionRowText.symbolAndText(
            .symbol("doc"), "\(files)", style: .caption2, textStyle: .caption1, symbolWeight: .semibold,
            textWeight: .regular, monospacedDigits: true, color: Self.changeColor(files, colors: style.colors)
        )
        // A main-checkout session shares its checkout: its count is the
        // tool calls' record, so it says so.
        let worktreeId = session.worktreeId ?? ""
        filesLabel.accessibilityLabel = SessionRowMetricsFormatting.filesTouchedAccessibilityLabel(
            files,
            approximate: worktreeId.isEmpty || worktreeId == WorkspaceWorktree.mainId
        )
    }

    private func applyStatus(_ status: SessionStatusKind) {
        guard content?.hidesDetails != true else {
            blockedBadge.setHiddenIfChanged(true)
            statusLabel.text = nil
            return
        }
        let tint = style.tint(status)
        blockedBadge.setHiddenIfChanged(!status.isBlocked)
        if status.isBlocked {
            blockedBadge.image = .icon(status.badgeIcon, UIImage.SymbolConfiguration(font: .scaled(.caption1, .regular)))
            blockedBadge.tintColor = tint
            blockedBadge.accessibilityIdentifier = content.map { "session.attentionBadge.\($0.presentation.session.id)" }
        }
        statusLabel.text = status.word(hasPlaces: content?.hasPlaces == true)
        statusLabel.font = UIFont.scaled(.caption1, status.needsAttention ? .semibold : .medium)
        statusLabel.textColor = tint
    }

    /// A phone in the call green while the session is on the app's call; a crossed-out mic
    /// while that call is muted, so muted reads by shape as well as color.
    private func applyCallBadge(_ badge: SessionRowCallBadge?, sessionId: String) {
        callLabel.setHiddenIfChanged(badge == nil)
        guard let badge else {
            callLabel.accessibilityIdentifier = nil
            return
        }
        let (symbol, color): (String, UIColor) = switch badge {
        case .live: ("phone.fill", .systemGreen)
        case .muted: ("mic.slash.fill", .systemOrange)
        }
        callLabel.attributedText = SessionRowText.symbol(.symbol(symbol), style: .caption2, weight: .semibold, color: color)
        callLabel.accessibilityLabel = badge.accessibilityLabel
        callLabel.accessibilityIdentifier = "session.callBadge.\(sessionId)"
    }

    /// "Incognito" with its eye glyph on a purple capsule.
    private func applyIncognito() {
        guard !incognitoBadge.isHidden else { return }
        let purple = style.colors.purple
        incognitoBadge.attributedText = SessionRowText.symbolAndText(
            .symbol("eye.slash.fill"), "Incognito", style: .caption2, symbolWeight: .medium, textWeight: .medium,
            spacing: 4, color: purple
        )
        incognitoBadge.backgroundColor = purple.withAlphaComponent(0.14)
        incognitoBadge.accessibilityLabel = "Incognito session"
    }

    private static func changeColor(_ filesChanged: Int, colors: ComposerThemeColors) -> UIColor {
        if filesChanged >= 25 { return colors.red }
        if filesChanged >= 10 { return colors.orange }
        return colors.green
    }

    // MARK: Detail rows

    /// Context on the first line, metrics and status on the second. Called before
    /// the cell is measured and again while it lays out; returns whether the
    /// arrangement changed, and with it the row's height.
    @discardableResult
    private func arrangeDetailRows() -> Bool {
        // A pinned row is one line: its status sits in the title row.
        guard layout == .full else { return false }
        let first: [UIView] = [contextCluster, firstSpacer, mirrorIndicator]
        let second: [UIView] = [metricsCluster, secondSpacer, statusCluster]
        let talliesOwnLine = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        var movedTallies = false
        if talliesOwnLine {
            if talliesLabel.superview !== column {
                metricsCluster.removeArrangedSubview(talliesLabel)
                talliesLabel.removeFromSuperview()
                column.addArrangedSubview(talliesLabel)
                movedTallies = true
            }
            talliesLabel.numberOfLines = 0
            talliesLabel.lineBreakMode = .byWordWrapping
        } else {
            if talliesLabel.superview !== metricsCluster {
                column.removeArrangedSubview(talliesLabel)
                talliesLabel.removeFromSuperview()
                metricsCluster.addArrangedSubview(talliesLabel)
                movedTallies = true
            }
            talliesLabel.numberOfLines = 1
            talliesLabel.lineBreakMode = .byTruncatingTail
        }
        metricsCluster.setHiddenIfChanged(metricsCluster.arrangedSubviews.allSatisfy(\.isHidden))
        let firstHidden = content?.hidesDetails == true
            || !first.contains { $0 !== firstSpacer && !$0.isHidden }
        // A session at rest on a server with places has no status word, and may have no numbers.
        let secondHidden = metricsCluster.isHidden && blockedBadge.isHidden && statusLabel.text?.isEmpty != false
        let rearranged = movedTallies || firstRow.arrangedSubviews != first || firstRow.isHidden != firstHidden || secondRow.isHidden != secondHidden
        if firstRow.arrangedSubviews != first {
            for view in firstRow.arrangedSubviews + secondRow.arrangedSubviews { view.removeFromSuperview() }
            first.forEach(firstRow.addArrangedSubview)
            second.forEach(secondRow.addArrangedSubview)
        }
        // Arranged subviews flip through `setHiddenIfChanged`: rows configure
        // inside the list's animated updates, and a repeated animated hide
        // leaves a stack view collapsing the subview after it is shown again.
        // That drew both detail lines squeezed under the title, in a cell
        // measured for the title alone.
        firstRow.setHiddenIfChanged(firstHidden)
        secondRow.setHiddenIfChanged(secondHidden)
        return rearranged
    }

    override func layoutSubviews() {
        let rearranged = arrangeDetailRows()
        super.layoutSubviews()
        // The details changed line, so the height the list measured for this
        // cell is stale. The list resizes a cell whose constraints change
        // (`selfSizingInvalidation`); the row must say so here, because the new
        // arrangement is made during layout, after the measure pass.
        if rearranged { invalidateIntrinsicContentSize() }
    }

    // MARK: Time

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // A pinned row has no time and plays no burst.
        guard layout != .pinned else { return }
        if window == nil {
            clock?.invalidate()
            clock = nil
            // The row's next appearance plays the burst for what it shows then.
            announcedAttention = nil
        } else {
            updateTime()
            startClock()
            if let content {
                announceAttention(
                    needsAttention: content.showsAttention,
                    sessionId: content.presentation.session.id
                )
            }
        }
    }

    /// The icon plays one short burst for each attention the row shows: when the
    /// session starts needing the person, and when the row is displayed already
    /// needing them. A reload of the same attention, and every other pass over
    /// the row, leaves the icon still.
    private func announceAttention(needsAttention: Bool, sessionId: String) {
        guard needsAttention else {
            guard announcedAttention != nil else { return }
            announcedAttention = nil
            icon.stopBurst()
            return
        }
        guard window != nil, announcedAttention != sessionId else { return }
        announcedAttention = sessionId
        icon.playBurst()
    }

    /// Running turns tick every second; finished ones every minute.
    private func startClock() {
        let interval: TimeInterval? = showsTime && content != nil
            ? (currentTurnStartedAt == nil ? 60 : 1)
            : nil
        // A reconfigure with the same cadence keeps the running clock.
        if let clock, clock.isValid, clock.timeInterval == interval { return }
        clock?.invalidate()
        clock = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTime() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private var currentTurnStartedAt: Date? {
        guard let session = content?.presentation.session else { return nil }
        switch session.status {
        case .starting, .busy, .stopping: return session.currentTurnStartedAt
        case .ready, .stopped, .error, .unknown: return nil
        }
    }

    private func updateTime() {
        guard let session = content?.presentation.session else { return }
        let now = Date()
        let font: UIFont
        let text: String
        if let started = currentTurnStartedAt {
            font = UIFont.scaled(.caption1, monospacedDigits: true)
            text = SessionFormatting.durationString(since: started, now: now)
        } else {
            font = UIFont.scaled(.caption1)
            text = (session.lastAgentReplyAt ?? session.lastActivity).relativeString(relativeTo: now)
        }
        // Skip sets that change nothing.
        if timeLabel.font != font { timeLabel.font = font }
        if timeLabel.text != text { timeLabel.text = text }
    }

    // MARK: Accessibility

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    /// The facts a list row shows, in reading order.
    private var facts: [UIView] {
        [
            icon, titleLabel, lockLabel, durableLabel, callLabel, timeLabel, snippetLabel,
            workspaceLabel, providerIcon, modelLabel, compactionLabel, worktreeIcon, attentionLabel, mirrorIndicator,
            gauge.valueLabel, incognitoBadge, costLabel, filesLabel, talliesLabel, statusLabel,
        ].filter(\.isShownForAutomation)
    }

    /// UI tests also see each visible fact, as they saw the SwiftUI row's
    /// texts; VoiceOver reads the one combined element.
    override var automationElements: [Any]? {
        get { combinesAccessibility ? facts : super.automationElements }
        set { super.automationElements = newValue }
    }

    /// The visible facts joined, as SwiftUI's combined row spoke them. A
    /// provider without a logo speaks its monogram.
    override var accessibilityLabel: String? {
        get {
            guard combinesAccessibility else { return super.accessibilityLabel }
            return facts.compactMap(\.accessibilityLabel).filter { !$0.isEmpty }.joined(separator: ", ")
        }
        set { super.accessibilityLabel = newValue }
    }

    // MARK: Hierarchy

    private static var trailingInset: CGFloat { 4 }
    private static var detailSpacing: CGFloat { 6 }

    /// The row's two columns: its text starts past the identity column and ends
    /// `trailingTextInset` before its trailing edge. A thread's strip, its stopped
    /// fold, and its child rows line up on these, so a thread draws as one block.
    static var trailingTextInset: CGFloat { trailingInset }

    private func buildHierarchy() {
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        attentionDot.translatesAutoresizingMaskIntoConstraints = false
        attentionDot.layer.cornerRadius = 4.5
        attentionDot.isAccessibilityElement = false
        iconContainer.addSubview(icon)
        iconContainer.addSubview(attentionDot)
        addSubview(iconContainer)

        titleLabel.font = UIFont.scaled(layout == .compact ? .subheadline : .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        for label in [lockLabel, durableLabel, callLabel] {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        durableLabel.accessibilityLabel = "Durable session"
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        let titleSpacer = SessionRowSpacer(minWidth: 4)
        titleRow.axis = .horizontal
        titleRow.alignment = layout == .full ? .firstBaseline : .center
        titleRow.spacing = 8
        callLabel.isHidden = true
        // A pinned row's status sits where the time would; a compact row's name has its line to itself.
        let titleTrailing: [UIView] = switch layout {
        case .full: [timeLabel]
        case .pinned: [statusCluster]
        case .compact: []
        }
        ([titleLabel, lockLabel, durableLabel, callLabel, titleSpacer] + titleTrailing).forEach(titleRow.addArrangedSubview)

        snippetLabel.numberOfLines = 2
        snippetLabel.adjustsFontForContentSizeCategory = true

        // Context cluster.
        providerIcon.contentMode = .scaleAspectFit
        providerIcon.translatesAutoresizingMaskIntoConstraints = false
        modelLabel.font = UIFont.scaled(.caption2)
        modelLabel.adjustsFontForContentSizeCategory = true
        modelLabel.lineBreakMode = .byTruncatingMiddle
        // A compact row keeps its two short lines: the model gives way before its detail, status, and time.
        if layout == .compact {
            modelLabel.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
            modelStack.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        } else {
            modelLabel.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
        }
        modelStack.axis = .horizontal
        modelStack.alignment = .center
        modelStack.spacing = 4
        modelStack.addArrangedSubview(providerIcon)
        modelStack.addArrangedSubview(modelLabel)
        compactionLabel.isAccessibilityElement = true
        compactionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        worktreeIcon.contentMode = .center
        worktreeIcon.isAccessibilityElement = true
        worktreeIcon.translatesAutoresizingMaskIntoConstraints = false
        attentionLabel.font = UIFont.scaled(.caption2)
        attentionLabel.adjustsFontForContentSizeCategory = true
        attentionLabel.lineBreakMode = .byTruncatingMiddle
        attentionLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        contextCluster.axis = .horizontal
        contextCluster.alignment = .center
        contextCluster.spacing = Self.detailSpacing
        if layout != .compact {
            [workspaceLabel, modelStack, compactionLabel, worktreeIcon, attentionLabel]
                .forEach(contextCluster.addArrangedSubview)
        }

        // Metrics cluster: caption, dimmed, one line.
        costLabel.font = UIFont.scaled(.caption1, monospacedDigits: true)
        costLabel.adjustsFontForContentSizeCategory = true
        filesLabel.isAccessibilityElement = true
        talliesLabel.font = UIFont.scaled(.caption1, .medium)
        talliesLabel.adjustsFontForContentSizeCategory = true
        talliesLabel.lineBreakMode = .byTruncatingTail
        talliesLabel.isAccessibilityElement = true
        talliesLabel.isHidden = true
        talliesLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metricsCluster.axis = .horizontal
        metricsCluster.alignment = .center
        metricsCluster.spacing = Self.detailSpacing
        if layout != .compact {
            [gauge, incognitoBadge, costLabel, filesLabel, talliesLabel].forEach(metricsCluster.addArrangedSubview)
        }

        // Status cluster: a blocked session's badge, then the status word ("Working" in blue while it works).
        blockedBadge.isAccessibilityElement = false
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textAlignment = .natural
        statusCluster.axis = .horizontal
        statusCluster.alignment = .center
        statusCluster.spacing = Self.detailSpacing
        statusCluster.addArrangedSubview(blockedBadge)
        statusCluster.addArrangedSubview(statusLabel)

        for view in [contextCluster, metricsCluster, statusCluster, mirrorIndicator] as [UIView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
        }
        metricsCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        for row in [firstRow, secondRow, compactDetail] {
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = Self.detailSpacing
        }
        // A compact row's second line: the model and the one detail it shows (a long model truncates first),
        // then the status and the time, which always fit.
        if layout == .compact {
            [gauge, costLabel, filesLabel, modelStack, workspaceLabel].forEach(compactDetail.addArrangedSubview)
            compactDetail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            [compactDetail, secondSpacer, statusCluster, timeLabel].forEach(secondRow.addArrangedSubview)
        }

        column.axis = .vertical
        column.alignment = .fill
        column.translatesAutoresizingMaskIntoConstraints = false
        let lines: [UIView] = switch layout {
        case .full: [titleRow, snippetLabel, firstRow, secondRow]
        case .pinned: [titleRow]
        case .compact: [titleRow, secondRow]
        }
        lines.forEach(column.addArrangedSubview)
        addSubview(column)

        // The full row hangs its lines from the top beside the icon; a pinned
        // row's line and a compact row's two center on it, and the row is as
        // tall as the taller.
        let vertical: [NSLayoutConstraint]
        if layout == .full {
            let top = column.topAnchor.constraint(equalTo: topAnchor, constant: 2)
            let bottom = bottomAnchor.constraint(equalTo: column.bottomAnchor, constant: 2)
            let iconTop = iconContainer.topAnchor.constraint(equalTo: topAnchor, constant: 3)
            topPadding = top
            bottomPadding = bottom
            self.iconTop = iconTop
            vertical = [iconTop, bottomAnchor.constraint(greaterThanOrEqualTo: iconContainer.bottomAnchor), top, bottom]
        } else {
            let hug = heightAnchor.constraint(equalToConstant: 0)
            hug.priority = .defaultLow
            vertical = [
                hug,
                iconContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
                column.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconContainer.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                bottomAnchor.constraint(greaterThanOrEqualTo: iconContainer.bottomAnchor),
                column.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                bottomAnchor.constraint(greaterThanOrEqualTo: column.bottomAnchor),
            ]
        }
        // The circle's column and the text past it: `applyIdentity` moves these
        // when the person changes the size while this row is on screen.
        let trailing = column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingInset)
        trailingPadding = trailing
        let columnWidth = iconContainer.widthAnchor.constraint(equalToConstant: identity.columnWidth)
        let columnHeight = iconContainer.heightAnchor.constraint(equalToConstant: identity.columnWidth)
        let side = icon.widthAnchor.constraint(equalToConstant: identity.side)
        let height = icon.heightAnchor.constraint(equalToConstant: identity.side)
        iconColumnWidth = columnWidth
        iconColumnHeight = columnHeight
        iconWidth = side
        iconHeight = height
        NSLayoutConstraint.activate(vertical + [
            iconContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            columnWidth,
            columnHeight,
            side,
            height,
            icon.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            attentionDot.widthAnchor.constraint(equalToConstant: 9),
            attentionDot.heightAnchor.constraint(equalToConstant: 9),
            attentionDot.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 3),
            attentionDot.topAnchor.constraint(equalTo: iconContainer.topAnchor, constant: -3),
            column.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: SessionRowIdentity.spacing),
            trailing,
            providerIcon.widthAnchor.constraint(equalToConstant: 11),
            providerIcon.heightAnchor.constraint(equalToConstant: 11),
            worktreeIcon.widthAnchor.constraint(equalToConstant: 16),
            worktreeIcon.heightAnchor.constraint(equalToConstant: 16),
        ])
        arrangeDetailRows()
        // Settings › Session Rows › Icon Size: every row on screen, here and in
        // the Agents list, follows the size where it is, and the list re-measures
        // the cell for the height it needs.
        identityObserver = NotificationCenter.default.addObserver(
            forName: AppPreferenceStore.Appearance.sessionIconSizeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyIdentity(self.currentIdentity)
            }
        }
        // Glyphs and spacing are drawn at the text size they were applied with.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (row: Self, _) in
            guard let content = row.content, let applied = row.lastApplied else { return }
            row.apply(content, display: applied.display, themeID: applied.themeID, iconAssetCache: applied.iconAssetCache)
        }
    }
}

// MARK: - Pieces

/// The folder glyph and the workspace name, spoken as "Workspace <name>", or "Project <name>".
/// UI tests also see the name on its own, as they saw the SwiftUI row's text.
final class SessionRowWorkspaceView: UIStackView {
    private let glyph = UIImageView()
    private let nameLabel = UILabel()
    /// The folder's width while a chosen icon stands in for it, so names start at one edge.
    private lazy var glyphWidth = glyph.widthAnchor.constraint(equalToConstant: 0)
    private var picture: (icon: IconChoice, assets: IconAssetCache?)?
    private var iconLoadObserver: NSObjectProtocol?

    init() {
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 3
        isAccessibilityElement = true
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Under `glyphWidth`, which draws a wider symbol smaller.
        glyph.setContentCompressionResistancePriority(.required - 1, for: .horizontal)
        glyph.setContentHuggingPriority(.required - 1, for: .horizontal)
        addArrangedSubview(glyph)
        addArrangedSubview(nameLabel)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not supported") }

    isolated deinit {
        if let iconLoadObserver { NotificationCenter.default.removeObserver(iconLoadObserver) }
    }

    func apply(_ workspace: String, isProject: Bool, icon: IconChoice?, assets: IconAssetCache?, color: UIColor) {
        glyph.image = UIImage.scaledSymbol("folder", style: .caption2, weight: .semibold)
        glyph.tintColor = color
        glyphWidth.isActive = false
        picture = nil
        if let icon {
            glyphWidth.constant = glyph.intrinsicContentSize.width
            glyphWidth.isActive = true
            glyph.contentMode = .scaleAspectFit
            show(icon, assets: assets)
            if icon.assetId != nil { picture = (icon, assets) }
        }
        observePictures()
        nameLabel.text = workspace
        nameLabel.font = UIFont.scaled(.caption2, .medium)
        nameLabel.textColor = color
        accessibilityLabel = isProject ? "Project \(workspace)" : "Workspace \(workspace)"
    }

    private func show(_ icon: IconChoice, assets: IconAssetCache?) {
        let image = ServerPlaceRows.image(icon, symbol: nil, assets: assets, style: .caption2)
        glyph.image = image.isSymbolImage
            ? image.applyingSymbolConfiguration(UIImage.SymbolConfiguration(font: .scaled(.caption2, .semibold))) : image
    }

    /// A picture can arrive after its row is drawn.
    private func observePictures() {
        guard picture != nil, iconLoadObserver == nil else { return }
        iconLoadObserver = NotificationCenter.default.addObserver(
            forName: .oppiEntityIconDidLoad, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let picture = self.picture else { return }
                self.show(picture.icon, assets: picture.assets)
            }
        }
    }

    override var automationElements: [Any]? {
        get { [nameLabel] }
        set { super.automationElements = newValue }
    }
}

extension UIView {
    /// On screen: in the window with no hidden ancestor. A reused or removed
    /// cell keeps its labels, and UI tests must not find them.
    var isShownForAutomation: Bool {
        guard window != nil else { return false }
        var current: UIView? = self
        while let view = current {
            if view.isHidden || view.alpha == 0 { return false }
            current = view.superview
        }
        return true
    }
}

/// A flexible gap in a row with a minimum width, like SwiftUI's `Spacer(minLength:)`.
final class SessionRowSpacer: UIView {
    static var minWidth: CGFloat { 8 }

    init(minWidth: CGFloat = SessionRowSpacer.minWidth) {
        super.init(frame: .zero)
        isAccessibilityElement = false
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
        // No height of its own, so it never sets a row's height.
        heightAnchor.constraint(equalToConstant: 0).isActive = true
        setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// How full a session's context window is, as a share from 0 to 1.
enum SessionContextUsage {
    /// Nil when the session reports no context use or its window is unknown.
    static func fraction(of session: Session) -> Double? {
        guard let used = session.contextTokens,
              let window = session.contextWindow ?? inferContextWindow(from: session.model ?? ""),
              window > 0 else { return nil }
        return min(max(Double(used) / Double(window), 0), 1)
    }

}

/// Compact context usage indicator: a 24 × 4 capsule track and the percentage.
final class SessionContextGaugeView: UIStackView {
    private let track = UIView()
    private let fill = UIView()
    private let fillWidth: NSLayoutConstraint
    let valueLabel = UILabel()

    init() {
        fillWidth = fill.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 4
        track.translatesAutoresizingMaskIntoConstraints = false
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.layer.cornerRadius = 2
        fill.layer.cornerRadius = 2
        track.addSubview(fill)
        NSLayoutConstraint.activate([
            track.widthAnchor.constraint(equalToConstant: 24),
            track.heightAnchor.constraint(equalToConstant: 4),
            fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.topAnchor.constraint(equalTo: track.topAnchor),
            fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            fillWidth,
        ])
        valueLabel.font = UIFont.scaled(.caption1, monospacedDigits: true)
        valueLabel.adjustsFontForContentSizeCategory = true
        addArrangedSubview(track)
        addArrangedSubview(valueLabel)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not supported") }

    func apply(percent: Double, colors: ComposerThemeColors) {
        let clamped = min(max(percent, 0), 1)
        track.backgroundColor = colors.bgHighlight
        fill.backgroundColor = clamped > 0.9 ? colors.red : clamped > 0.7 ? colors.orange : colors.green
        fillWidth.constant = 24 * clamped
        valueLabel.text = "\(Int((clamped * 100).rounded()))%"
        valueLabel.textColor = colors.comment
    }
}
