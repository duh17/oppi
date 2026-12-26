import UIKit

/// How one outcome looks: its colour token, its glyph, and whether its row is tinted.
/// Every state has its own glyph shape as well as a word, so meaning never rests on
/// colour (HIG Color).
@MainActor
struct ScheduleCalendarOutcomeStyle {
    let color: UIColor
    /// nil draws the working mark (running, starting).
    let symbol: String?
    /// Loud for attention: failed, needs you, and running rows are filled with their colour.
    let fillsRow: Bool

    init(_ outcome: ScheduleCalendarOutcome, palette: ThemePalette) {
        switch outcome {
        case .upcoming:
            self.init(color: palette.ui.comment, symbol: "circle.dashed", fillsRow: false)
        case .starting:
            self.init(color: palette.ui.blue, symbol: nil, fillsRow: false)
        case .running:
            self.init(color: palette.ui.blue, symbol: nil, fillsRow: true)
        case .didNotStart, .failed:
            self.init(color: palette.ui.red, symbol: "exclamationmark.triangle.fill", fillsRow: true)
        case .needsYou:
            self.init(color: palette.ui.orange, symbol: "questionmark.bubble.fill", fillsRow: true)
        case .done, .sent:
            self.init(color: palette.ui.green, symbol: "checkmark.circle.fill", fillsRow: false)
        case .skipped, .other:
            self.init(color: palette.ui.comment, symbol: "minus.circle", fillsRow: false)
        }
    }

    private init(color: UIColor, symbol: String?, fillsRow: Bool) {
        self.color = color
        self.symbol = symbol
        self.fillsRow = fillsRow
    }

    /// The outcome's colour over the page: 12 % on a light page, 18 % on a dark one; the
    /// text on it stays `fg`.
    static func fill(_ color: UIColor, palette: ThemePalette) -> UIColor {
        color.withAlphaComponent(isDark(palette) ? 0.18 : 0.12)
    }

    static func isDark(_ palette: ThemePalette) -> Bool {
        var white: CGFloat = 0
        palette.ui.bg.getWhite(&white, alpha: nil)
        return white < 0.5
    }
}

/// Who runs a schedule, as its rows name it: the saved Agent it launches, else its workspace.
/// The calendar's rows and the list's share it, so both say the same.
struct ScheduleRowBadge: Hashable {
    let name: String
    let icon: IconEntity
    let isAgent: Bool
    /// Its server calls workspaces projects.
    var isProject = false

    /// "oppi workspace", "Orchard project", "Night crew Agent".
    var spoken: String {
        if isAgent { return String(localized: "\(name) Agent") }
        return isProject ? String(localized: "\(name) project") : String(localized: "\(name) workspace")
    }

    @MainActor
    func iconView(frameSize: CGFloat, assetCache: IconAssetCache?) -> IconChoiceUIView {
        let view = IconChoiceUIView(frameSize: frameSize)
        view.apply(.entity(icon), assetCache: assetCache)
        return view
    }
}

/// The badges a screen can name: its connection's workspaces and the saved Agents it knows.
@MainActor
struct ScheduleRowBadges {
    private let workspaces: [String: ScheduleRowBadge]
    private let agents: [String: ScheduleRowBadge]

    init(connection: ServerConnection? = nil, agents: [AgentDefinitionSummary] = []) {
        workspaces = Dictionary((connection?.workspaceStore.workspaces ?? []).map {
            ($0.id, ScheduleRowBadge(name: $0.name, icon: ProjectIcons.entity(of: $0, on: connection), isAgent: false, isProject: connection?.hasPlaces == true))
        }, uniquingKeysWith: { first, _ in first })
        self.agents = Dictionary(agents.map {
            ($0.id, ScheduleRowBadge(name: $0.name, icon: .agent($0.icon), isAgent: true))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The Agent when the schedule launches one this screen knows, else the workspace.
    func badge(workspaceId: String, agentId: String?) -> ScheduleRowBadge? {
        agentId.flatMap { agents[$0] } ?? workspaces[workspaceId]
    }
}

/// What a row draws besides its item: the context only the screen knows.
@MainActor
struct ScheduleCalendarRowContext {
    let palette: ThemePalette
    let now: Date
    let calendar: Calendar
    let badge: ScheduleRowBadge?
    let assetCache: IconAssetCache?
    /// Accessibility text sizes stack the row.
    let isAccessibilitySize: Bool
    /// The first row at this time shows it; the rows after it at the same minute leave it out.
    let showsTime: Bool
    /// The next occurrence's countdown is bold.
    let isNext: Bool
    /// Regular width names the badge in a row's chip; compact width shows only its icon.
    let isWide: Bool
    /// Its put-away session is being brought back: a spinner ends the row.
    var isOpening = false
}

/// Builders for the Day agenda's rows. Each builds the row's whole content; the cell
/// redraws only when the row's inputs change.
@MainActor
enum ScheduleCalendarRowViews {
    // MARK: - Entry

    static func entry(_ item: ScheduleCalendarAgenda.Item, context: ScheduleCalendarRowContext) -> UIView {
        if context.isAccessibilitySize { return stackedEntry(item, context: context) }
        if item.outcome.isClean { return quietEntry(item, context: context) }
        let palette = context.palette
        let style = ScheduleCalendarOutcomeStyle(item.outcome, palette: palette)

        let title = ControlRowViews.label(item.name, style: .body, weight: .semibold, color: palette.ui.fg, lines: 1)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var firstLine: [UIView] = [title, ControlRowViews.spacer()]
        if let trailing = trailing(item, context: context) { firstLine.append(trailing) }

        let status = statusLine(item, context: context)
        status.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        var secondLine: [UIView] = [status, ControlRowViews.spacer()]
        if let chip = chip(
            badge: context.badge, model: item.model, palette: palette, assetCache: context.assetCache,
            includesName: context.isWide, includesModel: true
        ) {
            secondLine.append(chip)
        }

        // One order for every row: the title, what the run says, then its status.
        var lines: [UIView] = [ControlRowViews.stack(firstLine, axis: .horizontal, spacing: 8, alignment: .firstBaseline)]
        if let said = said(item, context: context) { lines.append(said) }
        lines.append(ControlRowViews.stack(secondLine, axis: .horizontal, spacing: 8, alignment: .center))
        return timed(ControlRowViews.stack(lines, spacing: 4), item: item, style: style, context: context)
    }

    /// What the run says, directly under its title: what a needs-you run asks, or why a
    /// failed one failed or a skipped one was skipped. One line; VoiceOver reads all of it.
    private static func said(_ item: ScheduleCalendarAgenda.Item, context: ScheduleCalendarRowContext) -> UILabel? {
        guard let text = item.outcome.isNeedsYou ? item.sessionMessage : failureReason(item) else { return nil }
        return secondaryLine(text, context: context)
    }

    /// Why a run failed (its session's error, else its own), never started, or was skipped.
    static func failureReason(_ item: ScheduleCalendarAgenda.Item) -> String? {
        switch item.outcome {
        case .failed: item.sessionMessage ?? SchedulePresentation.runErrorSummary(item.runError)
        case .didNotStart, .skipped: SchedulePresentation.runErrorSummary(item.runError)
        default: nil
        }
    }

    /// One secondary line, truncated; two at accessibility sizes, where words are fewer.
    private static func secondaryLine(_ text: String, context: ScheduleCalendarRowContext) -> UILabel {
        let label = ControlRowViews.label(
            text, style: .subheadline, color: context.palette.ui.fgDim, lines: context.isAccessibilitySize ? 2 : 1
        )
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// "Loud for attention, quiet for done": a settled clean run is one line.
    private static func quietEntry(_ item: ScheduleCalendarAgenda.Item, context: ScheduleCalendarRowContext) -> UIView {
        let palette = context.palette
        let style = ScheduleCalendarOutcomeStyle(item.outcome, palette: palette)
        var line: [UIView] = []
        if let badge = context.badge {
            line.append(badge.iconView(frameSize: 20, assetCache: context.assetCache))
        }
        let title = ControlRowViews.label(item.name, style: .body, color: palette.ui.fgDim, lines: 1)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        line += [title, ControlRowViews.spacer()]
        if let duration = item.duration(now: context.now) {
            line.append(hugging(ControlRowViews.label(
                ScheduleCalendarText.duration(duration), style: .subheadline, color: palette.ui.comment, lines: 1
            )))
        }
        if let cost = item.cost {
            line.append(hugging(ControlRowViews.label(
                SessionFormatting.costString(cost), style: .subheadline, color: palette.ui.comment, lines: 1
            )))
        }
        line.append(glyph(style, palette: palette, textStyle: .body))
        let row = ControlRowViews.stack(line, axis: .horizontal, spacing: 8, alignment: .center)
        return timed(row, item: item, style: style, context: context)
    }

    /// Accessibility sizes: time, title (wrapping), status and cost, then the chip.
    private static func stackedEntry(_ item: ScheduleCalendarAgenda.Item, context: ScheduleCalendarRowContext) -> UIView {
        let palette = context.palette
        let style = ScheduleCalendarOutcomeStyle(item.outcome, palette: palette)
        let time = ControlRowViews.label(
            item.at.formatted(date: .omitted, time: .shortened), style: .subheadline, weight: .medium,
            color: palette.ui.fgDim
        )
        let title = ControlRowViews.label(item.name, style: .body, weight: .semibold, color: palette.ui.fg)
        var lines: [UIView] = [time, title]
        if let said = said(item, context: context) { lines.append(said) }
        lines.append(statusLine(item, context: context, wraps: true))
        if let trailing = trailing(item, context: context) {
            lines.append(ControlRowViews.stack([trailing, ControlRowViews.spacer()], axis: .horizontal, spacing: 0, alignment: .center))
        }
        // The model leaves the chip at these sizes; the row still says it.
        if let chip = chip(
            badge: context.badge, model: item.model, palette: palette, assetCache: context.assetCache,
            includesName: true, includesModel: false
        ) {
            lines.append(ControlRowViews.stack([chip, ControlRowViews.spacer()], axis: .horizontal, spacing: 0, alignment: .center))
        }
        let body = ending(ControlRowViews.stack(lines, spacing: 6), context: context)
        let rail = Self.rail(style, upcoming: item.outcome == .upcoming)
        return ControlRowViews.stack([rail, body], axis: .horizontal, spacing: 12, alignment: .fill)
    }

    /// The time column, the outcome rail, then the row's body.
    private static func timed(
        _ body: UIView,
        item: ScheduleCalendarAgenda.Item,
        style: ScheduleCalendarOutcomeStyle,
        context: ScheduleCalendarRowContext
    ) -> UIView {
        ControlRowViews.stack([
            timeColumn(item.at, context: context),
            rail(style, upcoming: item.outcome == .upcoming),
            ending(body, context: context),
        ], axis: .horizontal, spacing: 10, alignment: .fill)
    }

    /// The row's body, with a spinner after it while its session is on its way.
    private static func ending(_ body: UIView, context: ScheduleCalendarRowContext) -> UIView {
        guard context.isOpening else { return body }
        return ControlRowViews.stack([body, openingSpinner(context.palette)], axis: .horizontal, spacing: 8, alignment: .center)
    }

    /// A put-away session on its way back, on a run's row here and on the schedule's page.
    static func openingSpinner(_ palette: ThemePalette) -> UIView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = palette.ui.comment
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        spinner.setContentCompressionResistancePriority(.required, for: .horizontal)
        spinner.startAnimating()
        return spinner
    }

    static func timeColumn(_ date: Date, context: ScheduleCalendarRowContext) -> UIView {
        let palette = context.palette
        let parts = ScheduleCalendarText.timeParts(date, calendar: context.calendar)
        let time = ControlRowViews.label(parts.time, style: .subheadline, weight: .medium, color: palette.ui.fg, lines: 1)
        time.textAlignment = .right
        // `fgDim`, not `comment`: at caption size the fainter token washes out on a tinted row.
        let period = ControlRowViews.label(parts.period, style: .caption2, color: palette.ui.fgDim, lines: 1)
        period.textAlignment = .right
        // The row stretches the column to its height; the filler takes the slack, so the
        // time and its period stay together at the top of a tall row.
        let filler = UIView()
        filler.setContentHuggingPriority(.fittingSizeLevel, for: .vertical)
        filler.setContentCompressionResistancePriority(.fittingSizeLevel, for: .vertical)
        for label in [time, period] { label.setContentHuggingPriority(.required, for: .vertical) }
        let column = ControlRowViews.stack([time, period, filler], spacing: 0, alignment: .trailing)
        time.alpha = context.showsTime ? 1 : 0
        period.alpha = context.showsTime ? 1 : 0
        column.widthAnchor.constraint(equalToConstant: timeColumnWidth).isActive = true
        return column
    }

    static var timeColumnWidth: CGFloat {
        ("12:00" as NSString).size(withAttributes: [.font: UIFont.scaled(.subheadline, .medium)]).width.rounded(.up) + 2
    }

    // MARK: - Subagents

    /// The strip under a run that launched subagents, built from the session list's thread strip
    /// parts: a dot per active subagent (working, needs you, error), "26 subagents · $37.57", the
    /// Agents (🛠×12 🌙×10 🔎×4), and a chevron. It starts under the run's rail, past the time
    /// column and the rail. The dots get their own line, with the Agents, only while one is active.
    static func subagents(
        _ subagents: ScheduleCalendarAgenda.Subagents,
        summary: SessionThreadStripSummary,
        style: SessionRowStyle,
        context: ScheduleCalendarRowContext
    ) -> UIView {
        let colors = style.colors
        let strip = UIView()
        strip.backgroundColor = colors.bgHighlight.withAlphaComponent(0.45)
        strip.layer.cornerRadius = 8
        strip.layer.cornerCurve = .continuous
        strip.isUserInteractionEnabled = false

        let statusRow = SessionThreadStatusRow()
        let footer = SessionThreadCountsLine()
        statusRow.dots.apply(summary.dots, hiddenCount: summary.hiddenDotCount, style: style)
        statusRow.agents.apply(
            SessionThreadAgentGroup.groups(subagents.sessions), maxGroups: 3, colors: colors,
            iconAssetCache: context.assetCache
        )
        if !summary.isActive {
            statusRow.isHidden = true
            footer.insertArrangedSubview(statusRow.agents, at: footer.arrangedSubviews.count - 1)
        }
        footer.summary.setCounts(subagentCount(subagents.sessions.count), note: nil)
        footer.summary.textColor = colors.comment
        let cost = subagents.cost
        footer.cost.text = cost > 0 ? SessionFormatting.costString(cost) : nil
        footer.cost.isHidden = cost <= 0
        footer.cost.textColor = colors.comment
        footer.chevron.tintColor = colors.comment
        // Tighter than the session list's strip, which spans the whole row: this one starts
        // under the rail and still keeps three Agents on a phone.
        footer.spacing = 5

        let lines = ControlRowViews.stack([statusRow, footer], spacing: 4)
        lines.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(lines)
        NSLayoutConstraint.activate([
            lines.topAnchor.constraint(equalTo: strip.topAnchor, constant: 5),
            lines.bottomAnchor.constraint(equalTo: strip.bottomAnchor, constant: -5),
            lines.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 6),
            lines.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -6),
            statusRow.widthAnchor.constraint(equalTo: lines.widthAnchor),
            footer.widthAnchor.constraint(equalTo: lines.widthAnchor),
        ])

        // Under the run's rail, so the strip hangs off the run and a phone's row keeps room for
        // three Agents. At accessibility sizes the row has no time column.
        let indent = UIView()
        indent.widthAnchor.constraint(
            equalToConstant: context.isAccessibilitySize ? 0 : timeColumnWidth + 10
        ).isActive = true
        return ControlRowViews.stack([indent, strip], axis: .horizontal, spacing: 0, alignment: .fill)
    }

    /// "26 subagents".
    static func subagentCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 subagent") : String(localized: "\(count) subagents")
    }

    /// The 4 pt outcome rail: solid for a run, dashed for an occurrence still to come.
    static func rail(_ style: ScheduleCalendarOutcomeStyle, upcoming: Bool) -> UIView {
        let rail = OutcomeRailView(color: style.color, dashed: upcoming)
        rail.widthAnchor.constraint(equalToConstant: 4).isActive = true
        return rail
    }

    /// Duration, a running time, a countdown, or Answer.
    private static func trailing(_ item: ScheduleCalendarAgenda.Item, context: ScheduleCalendarRowContext) -> UIView? {
        let palette = context.palette
        switch item.outcome {
        case .upcoming:
            let label = ControlRowViews.label(
                ScheduleCalendarText.countdown(to: item.at, now: context.now, calendar: context.calendar),
                style: .subheadline, weight: context.isNext ? .bold : .regular, color: palette.ui.blue, lines: 1
            )
            return hugging(label)
        case .needsYou:
            let answer = InsetLabel(insets: UIEdgeInsets(top: 3, left: 12, bottom: 3, right: 12), capsule: true)
            answer.text = String(localized: "Answer")
            answer.font = UIFont.scaled(.subheadline, .semibold)
            answer.textColor = palette.ui.bg
            answer.backgroundColor = palette.ui.orange
            return answer
        case .running, .starting:
            guard let duration = item.duration(now: context.now) else { return nil }
            return hugging(ControlRowViews.label(
                ScheduleCalendarText.duration(duration), style: .subheadline, weight: .semibold,
                color: palette.ui.blue, lines: 1
            ))
        case .failed, .done, .sent:
            guard let duration = item.duration(now: context.now) else { return nil }
            return hugging(ControlRowViews.label(
                ScheduleCalendarText.duration(duration), style: .subheadline, color: palette.ui.comment, lines: 1
            ))
        case .didNotStart, .skipped, .other:
            return nil
        }
    }

    /// Glyph and word, then cost ("Running · $4.88 so far"); an upcoming occurrence says
    /// what kind of run it is.
    private static func statusLine(
        _ item: ScheduleCalendarAgenda.Item,
        context: ScheduleCalendarRowContext,
        wraps: Bool = false
    ) -> UIView {
        let palette = context.palette
        let style = ScheduleCalendarOutcomeStyle(item.outcome, palette: palette)
        let text = NSMutableAttributedString()
        func append(_ string: String, color: UIColor, weight: UIFont.Weight = .regular) {
            text.append(NSAttributedString(string: string, attributes: [
                .font: UIFont.scaled(.subheadline, weight), .foregroundColor: color,
            ]))
        }
        if item.outcome == .upcoming {
            append(upcomingDescription(item), color: palette.ui.comment)
        } else {
            append(item.outcome.label, color: style.color, weight: .semibold)
            if let cost = item.cost {
                append(" · \(SessionFormatting.costString(cost))", color: palette.ui.comment)
                if item.outcome.isActive { append(String(localized: " so far"), color: palette.ui.comment) }
            }
        }
        let label = UILabel()
        label.attributedText = text
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = wraps ? 0 : 1
        label.lineBreakMode = .byTruncatingTail
        guard item.outcome != .upcoming else { return label }
        let lead = glyph(style, palette: palette, textStyle: .subheadline)
        return ControlRowViews.stack([lead, label], axis: .horizontal, spacing: 4, alignment: .center)
    }

    static func upcomingDescription(_ item: ScheduleCalendarAgenda.Item) -> String {
        let cadence = item.trigger.scheduleScreenDays()
        return item.sendsIntoExistingSession
            ? String(localized: "\(cadence) · into an existing session")
            : cadence
    }

    /// One capsule: the Agent's or workspace's icon and (when `includesName`) name, then the
    /// model. The name truncates before the model. VoiceOver says both either way. The
    /// calendar's rows and the list's draw it alike.
    static func chip(
        badge: ScheduleRowBadge?,
        model: String?,
        palette: ThemePalette,
        assetCache: IconAssetCache?,
        includesName: Bool,
        includesModel: Bool
    ) -> UIView? {
        var parts: [UIView] = []
        if let badge {
            parts.append(badge.iconView(frameSize: 15, assetCache: assetCache))
            if includesName {
                let name = ControlRowViews.label(badge.name, style: .caption1, color: palette.ui.fgDim, lines: 1)
                name.lineBreakMode = .byTruncatingTail
                name.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
                parts.append(name)
            }
        }
        if includesModel, let model {
            if !parts.isEmpty {
                parts.append(hugging(ControlRowViews.label("·", style: .caption1, color: palette.ui.comment, lines: 1)))
            }
            let side = UIFont.scaled(.caption1).pointSize
            let mark = UIImageView(image: EntityIcon.image(.model(model), size: side))
            mark.contentMode = .scaleAspectFit
            mark.widthAnchor.constraint(equalToConstant: side).isActive = true
            mark.heightAnchor.constraint(equalToConstant: side).isActive = true
            parts += [mark, hugging(ControlRowViews.label(modelName(model), style: .caption1, color: palette.ui.fgDim, lines: 1))]
        }
        guard !parts.isEmpty else { return nil }
        let content = ControlRowViews.stack(parts, axis: .horizontal, spacing: 3, alignment: .center)
        let capsule = UIView()
        capsule.backgroundColor = palette.ui.fg.withAlphaComponent(0.07)
        capsule.layer.cornerRadius = 8
        capsule.layer.cornerCurve = .continuous
        content.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 7),
            content.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -7),
            content.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 3),
            content.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -3),
        ])
        capsule.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return capsule
    }

    // MARK: - Cluster, band, now, summary

    /// "3 runs done 🫏📓📓 · $2.54 ⌄" with the runs' names under it.
    static func cluster(
        _ cluster: ScheduleCalendarAgenda.Cluster,
        badges: [ScheduleRowBadge],
        context: ScheduleCalendarRowContext
    ) -> UIView {
        let palette = context.palette
        let outcome: ScheduleCalendarOutcome = cluster.isUpcoming ? .upcoming : .done
        let style = ScheduleCalendarOutcomeStyle(outcome, palette: palette)
        let count = cluster.items.count
        let title = ControlRowViews.label(
            cluster.isUpcoming ? String(localized: "\(count) runs") : String(localized: "\(count) runs done"),
            style: .body, weight: .semibold, color: palette.ui.fg, lines: context.isAccessibilitySize ? 0 : 1
        )
        var head: [UIView] = [glyph(style, palette: palette, textStyle: .body), title]
        if !context.isAccessibilitySize {
            for badge in badges.prefix(4) {
                head.append(badge.iconView(frameSize: 18, assetCache: context.assetCache))
            }
        }
        head.append(ControlRowViews.spacer())
        if !cluster.isUpcoming, let cost = cluster.totalCost {
            head.append(hugging(ControlRowViews.label(
                SessionFormatting.costString(cost), style: .subheadline, color: palette.ui.fgDim, lines: 1
            )))
        }
        let chevron = UIImageView(image: UIImage.scaledSymbol(
            cluster.isExpanded ? "chevron.up" : "chevron.down", style: .footnote, weight: .semibold
        ))
        chevron.tintColor = palette.ui.fgDim
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        head.append(chevron)
        let names = ControlRowViews.label(
            cluster.items.map(\.name).formatted(.list(type: .and, width: .narrow)),
            style: .subheadline, color: palette.ui.fgDim, lines: context.isAccessibilitySize ? 0 : 1
        )
        let body = ControlRowViews.stack([
            ControlRowViews.stack(head, axis: .horizontal, spacing: 6, alignment: .center),
            names,
        ], spacing: 2)
        guard !context.isAccessibilitySize, let first = cluster.items.first else { return body }
        return ControlRowViews.stack([
            timeColumn(first.at, context: context),
            rail(style, upcoming: cluster.isUpcoming),
            body,
        ], axis: .horizontal, spacing: 10, alignment: .fill)
    }

    /// "☾ OVERNIGHT · 12 – 6 AM".
    static func bandHeader(context: ScheduleCalendarRowContext, range: String) -> UIView {
        let palette = context.palette
        let moon = UIImageView(image: UIImage.scaledSymbol("moon.fill", style: .footnote, weight: .semibold))
        moon.tintColor = palette.ui.fgDim
        moon.setContentHuggingPriority(.required, for: .horizontal)
        let title = UILabel()
        title.attributedText = NSAttributedString(string: String(localized: "OVERNIGHT"), attributes: [
            .kern: 0.8, .font: UIFont.scaled(.footnote, .semibold), .foregroundColor: palette.ui.fgDim,
        ])
        title.adjustsFontForContentSizeCategory = true
        let hours = ControlRowViews.label(range, style: .footnote, color: palette.ui.fgDim, lines: 1)
        hours.setContentHuggingPriority(.required, for: .horizontal)
        return ControlRowViews.stack([moon, title, ControlRowViews.spacer(), hours], axis: .horizontal, spacing: 6, alignment: .center)
    }

    /// The blue now line with its time pill.
    static func nowLine(_ now: Date, calendar: Calendar, palette: ThemePalette) -> UIView {
        let pill = InsetLabel(insets: UIEdgeInsets(top: 2, left: 7, bottom: 2, right: 7), capsule: true)
        pill.text = ScheduleCalendarText.timeParts(now, calendar: calendar).time
        pill.font = UIFont.scaled(.caption1, .bold, monospacedDigits: true)
        pill.textColor = palette.ui.onBlue
        pill.backgroundColor = palette.ui.blue
        let line = UIView()
        line.backgroundColor = palette.ui.blue
        line.heightAnchor.constraint(equalToConstant: 2).isActive = true
        let row = ControlRowViews.stack([pill, line], axis: .horizontal, spacing: 0, alignment: .center)
        row.isAccessibilityElement = false
        row.accessibilityElementsHidden = true
        return row
    }

    /// "Today ✓5 ▶1 ⚠1 ?1 … $10.84 so far"; at accessibility sizes the counts say their words
    /// and wrap. A day with nothing run yet says "3 upcoming" and no cost, and one whose costs
    /// the server doesn't know says none either.
    static func summary(
        _ summary: ScheduleCalendarAgenda.Summary,
        dayTitle: String,
        isToday: Bool,
        context: ScheduleCalendarRowContext
    ) -> UIView {
        let palette = context.palette
        let words = context.isAccessibilitySize
        let text = NSMutableAttributedString()
        let font = UIFont.scaled(.subheadline)
        func attachment(_ icon: IconRef, _ color: UIColor) {
            guard let image = UIImage.icon(icon, UIImage.SymbolConfiguration(font: font))?
                .withTintColor(color, renderingMode: .alwaysOriginal) else { return }
            text.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
        }
        func count(_ value: Int, _ icon: IconRef, _ color: UIColor, _ word: String, spelled: Bool = false) {
            guard value > 0 else { return }
            if text.length > 0 { text.append(NSAttributedString(string: words ? "   " : " ", attributes: [.font: font])) }
            attachment(icon, color)
            // No-break spaces keep a glyph, its number, and its word on one line.
            let group = words || spelled
                ? "\u{00A0}\(value)\u{00A0}\(word.replacingOccurrences(of: " ", with: "\u{00A0}"))"
                : "\u{00A0}\(value)"
            text.append(NSAttributedString(string: group, attributes: [.font: font, .foregroundColor: palette.ui.fg]))
        }
        if !words {
            text.append(NSAttributedString(string: dayTitle, attributes: [.font: UIFont.scaled(.subheadline, .bold), .foregroundColor: palette.ui.fg]))
            text.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        count(summary.done, .role(.statusDone), palette.ui.green, String(localized: "done"))
        count(summary.running, .role(.statusRunning), palette.ui.blue, String(localized: "running"))
        count(summary.failed, .role(.statusError), palette.ui.red, String(localized: "failed"))
        count(summary.needsYou, .symbol("questionmark.bubble.fill"), palette.ui.orange, String(localized: "needs you"))
        if !summary.hasRuns {
            count(summary.upcoming, .symbol("circle.dashed"), palette.ui.comment, String(localized: "upcoming"), spelled: true)
        }

        let label = UILabel()
        label.attributedText = text
        label.adjustsFontForContentSizeCategory = true
        // One line beside the cost; at accessibility sizes the groups wrap whole.
        label.numberOfLines = words ? 0 : 1
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        guard summary.hasRuns, let total = summary.cost else { return label }
        let costText = NSMutableAttributedString(
            string: SessionFormatting.costString(total),
            attributes: [.font: UIFont.scaled(.subheadline, .bold), .foregroundColor: palette.ui.fg]
        )
        if isToday {
            costText.append(NSAttributedString(string: String(localized: " so far"), attributes: [.font: font, .foregroundColor: palette.ui.fgDim]))
        }
        let cost = UILabel()
        cost.attributedText = costText
        cost.adjustsFontForContentSizeCategory = true
        cost.numberOfLines = 0
        cost.setContentHuggingPriority(.required, for: .horizontal)
        cost.setContentCompressionResistancePriority(.required, for: .horizontal)
        if words {
            return ControlRowViews.stack([label, cost], spacing: 4)
        }
        return ControlRowViews.stack([label, ControlRowViews.spacer(), cost], axis: .horizontal, spacing: 8, alignment: .center)
    }

    // MARK: - Pieces

    static func glyph(_ style: ScheduleCalendarOutcomeStyle, palette: ThemePalette, textStyle: UIFont.TextStyle) -> UIView {
        guard let symbol = style.symbol else { return workingMark(palette) }
        let view = UIImageView(image: UIImage.scaledSymbol(symbol, style: textStyle))
        view.tintColor = style.color
        view.contentMode = .center
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
    }

    /// The app's static working icon.
    static func workingMark(_ palette: ThemePalette) -> UIView {
        let mark = WorkingMarkView(textStyle: .subheadline)
        mark.apply(palette: palette)
        return mark
    }

    /// A context-menu preview: one column of lines sized to fit its menu on an iPad mini,
    /// shared by the run and calendar-event previews.
    static func previewController(
        lines: [UIView],
        spacing: CGFloat,
        palette: ThemePalette,
        width: CGFloat
    ) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = palette.ui.bgDark
        let stack = ControlRowViews.stack(lines, spacing: spacing)
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor, constant: -14),
        ])
        // Narrow enough to sit beside its menu on an iPad mini: a wider preview is shrunk
        // to fit, height with it, and a line is squeezed out.
        let width = min(width - 32, 340)
        let height = controller.view.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        controller.preferredContentSize = CGSize(width: width, height: height)
        return controller
    }

    /// A chip's short model name: the family when the rest is a version ("Opus" for
    /// `claude-opus-5-5`), otherwise the shortened id ("gpt-5-mini").
    static func modelName(_ model: String) -> String {
        let short = displayModelName(model)
        let parts = short.split(separator: "-")
        guard let family = parts.first, parts.count > 1,
              family.allSatisfy(\.isLetter),
              parts.dropFirst().allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return short }
        return family.prefix(1).uppercased() + family.dropFirst()
    }

    private static func hugging(_ view: UIView) -> UIView {
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
    }
}

/// A 4 pt rounded rail, dashed for an occurrence still to come.
private final class OutcomeRailView: UIView {
    private let color: UIColor
    private let dashed: Bool
    private let dashLayer = CAShapeLayer()

    init(color: UIColor, dashed: Bool) {
        self.color = color
        self.dashed = dashed
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        if dashed {
            dashLayer.strokeColor = color.cgColor
            dashLayer.lineWidth = 1.5
            dashLayer.lineDashPattern = [3, 3]
            dashLayer.fillColor = nil
            layer.addSublayer(dashLayer)
        } else {
            backgroundColor = color
            layer.cornerRadius = 2
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard dashed else { return }
        let path = UIBezierPath()
        path.move(to: CGPoint(x: bounds.midX, y: 2))
        path.addLine(to: CGPoint(x: bounds.midX, y: bounds.maxY - 2))
        dashLayer.frame = bounds
        dashLayer.path = path.cgPath
    }
}
