import UIKit
import Testing
@testable import Oppi

@Suite("QuietWorkLineRowContent")
@MainActor
struct QuietWorkLineRowContentTests {
    private let timestamp = Date(timeIntervalSince1970: 0)

    /// A settled pill keeps the time it started (`liveStartedAt`) and the time it
    /// stopped (`intervalEndedAt`); one with no start has no time.
    private func makeWorkLine(
        buckets: [QuietWorkBucket],
        isExpanded: Bool = false,
        isLive: Bool = false,
        startedAt: Date? = nil,
        intervalEndedAt: Date? = nil
    ) -> QuietTimelineWorkLine {
        QuietTimelineWorkLine(
            id: "quiet-work-line:test",
            turnID: "test",
            sourceItemIDs: ["test"],
            buckets: buckets,
            isExpanded: isExpanded,
            isLive: isLive,
            liveStartedAt: isLive ? timestamp : startedAt,
            intervalEndedAt: intervalEndedAt
        )
    }

    @Test func accessibilityLabelIsTheConversationSummary() {
        let workLine = makeWorkLine(
            buckets: [
                .init(kind: .read, count: 4),
                .init(kind: .tooling, count: 7),
            ],
            startedAt: timestamp,
            intervalEndedAt: Date(timeIntervalSince1970: 9)
        )

        #expect(
            QuietWorkLineTimelineRowContentView.accessibilitySummary(for: workLine, now: timestamp)
                == "Worked 9s \u{00B7} 11 steps"
        )
    }

    @Test func pillSaysWorkedWithItsTimeAndSteps() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(
                    buckets: [.init(kind: .tooling, count: 1)],
                    startedAt: timestamp,
                    intervalEndedAt: Date(timeIntervalSince1970: 12)
                )
            )
        )
        let summary = try #require(summaryLabel(in: view))
        #expect(summary.text == "Worked")
        #expect(try #require(durationLabel(in: view)).text == "12s \u{00B7} 1 step")
        #expect(try #require(durationLabel(in: view)).isHidden == false)
        #expect(try #require(accessibilityButton(in: view)).accessibilityLabel == "Worked 12s \u{00B7} 1 step")
    }

    /// VoiceOver reads the pill once: its control is the row's only element, and
    /// the words drawn inside it are not elements of their own beside it.
    @Test func pillIsOneAccessibilityElement() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(buckets: [.init(kind: .tooling, count: 1)], startedAt: timestamp, intervalEndedAt: Date(timeIntervalSince1970: 5))
            )
        )
        let elements = accessibilityElements(in: view)
        #expect(elements.count == 1)
        #expect(elements.first?.accessibilityLabel == "Worked 5s \u{00B7} 1 step")
    }

    /// The line is text on the background at the row's own edge, level with the
    /// replies: nothing behind it fills or outlines a capsule. A press dims it,
    /// since there is no fill to darken, and letting go restores it.
    @Test func lineIsTextAtTheRowEdgeAndDimsWhilePressed() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(buckets: [.init(kind: .tooling, count: 1)])
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        view.layoutIfNeeded()
        let line = try #require(foldLineView(in: view))
        for drawn in [view, line, line.stack] + line.subviews {
            #expect((drawn.backgroundColor?.cgColor.alpha ?? 0) == 0)
            #expect(drawn.layer.borderWidth == 0)
        }
        let summary = try #require(summaryLabel(in: view))
        let summaryFrame = summary.convert(summary.bounds, to: view)
        #expect(line.frame.minX == 0)
        #expect(summaryFrame.minX < 30, "the text starts right after the glyph: \(summaryFrame)")

        let button = try #require(accessibilityButton(in: view))
        button.isHighlighted = true
        #expect(line.stack.alpha < 1)
        button.isHighlighted = false
        #expect(line.stack.alpha == 1)
    }

    /// The Worked fold row shares `ChatFoldLineView` with report-back/card fold rows:
    /// its leading terminal mark uses `ChatFoldLine.markConfiguration(for:)` and sits
    /// centred on the text at the exact same vertical centre as a card fold row.
    @Test func markAlignsWithTextAndMatchesCardFoldLine() throws {
        let workView = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(
                    buckets: [.init(kind: .tooling, count: 1)],
                    startedAt: timestamp,
                    intervalEndedAt: Date(timeIntervalSince1970: 4)
                )
            )
        )
        let cardView = QuietCardTimelineRowContentView(
            configuration: QuietCardTimelineRowConfiguration(
                itemID: "report-1",
                title: "oppi-lead-2026-12-10",
                status: "Subagent pill bug: no regression",
                accent: nil,
                onOpen: {}
            )
        )
        workView.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        cardView.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        workView.layoutIfNeeded()
        cardView.layoutIfNeeded()

        let workFold = try #require(foldLineView(in: workView))
        let cardFold = try #require(firstFoldLineView(in: cardView))

        #expect(workFold.markView.preferredSymbolConfiguration == ChatFoldLine.markConfiguration(for: workFold.titleLabel.font))
        #expect(workFold.markView.preferredSymbolConfiguration == cardFold.markView.preferredSymbolConfiguration)

        let workMark = workFold.markView.convert(workFold.markView.bounds, to: workView)
        let workTitle = workFold.titleLabel.convert(workFold.titleLabel.bounds, to: workView)
        let workChevron = workFold.chevronView.convert(workFold.chevronView.bounds, to: workView)
        let cardMark = cardFold.markView.convert(cardFold.markView.bounds, to: cardView)
        let cardTitle = cardFold.titleLabel.convert(cardFold.titleLabel.bounds, to: cardView)

        #expect(abs(workMark.midY - workTitle.midY) < 0.5, "work mark \(workMark) off title \(workTitle)")
        #expect(abs(workMark.midY - workChevron.midY) < 0.5, "work mark \(workMark) off chevron \(workChevron)")
        #expect(abs(workMark.midY - cardMark.midY) < 0.5, "work mark \(workMark) off card mark \(cardMark)")
        #expect(abs(workTitle.midY - cardTitle.midY) < 0.5, "work title \(workTitle) off card title \(cardTitle)")
        #expect(abs(workMark.minX - cardMark.minX) < 0.5, "work mark \(workMark) off card mark minX \(cardMark)")
    }

    @Test func themeChangeRecolorsAnUnchangedPill() throws {
        let originalThemeID = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalThemeID) }
        let configuration = QuietWorkLineTimelineRowConfiguration(
            workLine: makeWorkLine(
                buckets: [.init(kind: .read, count: 1)],
                startedAt: timestamp,
                intervalEndedAt: Date(timeIntervalSince1970: 4)
            )
        )

        ThemeRuntimeState.setThemeID(.dark)
        let view = QuietWorkLineTimelineRowContentView(configuration: configuration)
        let label = try #require(summaryLabel(in: view))
        let darkForeground = label.textColor

        ThemeRuntimeState.setThemeID(.light)
        view.configuration = configuration
        let lightForeground = label.textColor

        #expect(color(darkForeground, approximatelyEquals: ThemePalettes.dark.fgDim))
        #expect(color(lightForeground, approximatelyEquals: ThemePalettes.light.fgDim))
    }

    @Test func livePillTintsItsTextWithTheAccent() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(buckets: [.init(kind: .terminal, count: 1)], isLive: true)
            )
        )
        let label = try #require(summaryLabel(in: view))
        #expect(label.text == "Working")
        #expect(color(label.textColor, approximatelyEquals: ThemeRuntimeState.currentPalette().ui.blue))
        #expect(try #require(accessibilityButton(in: view)).accessibilityValue == "Working, Collapsed")
    }

    /// Stacked, a line with no detail ends under its summary, with no gap for the hidden label.
    @Test func stackedChipWithoutDetailEndsUnderItsSummary() async throws {
        // Nothing to say after the verb: no start time, so no time and no steps.
        let workLine = makeWorkLine(buckets: [])
        #expect(workLine.durationString(now: Date()) == nil)
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(workLine: workLine)
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        let host = UIViewController()
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.view.topAnchor),
        ])
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            hideTestWindow(window)
            window.rootViewController = nil
        }
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let summary = try #require(summaryLabel(in: view))
        let detail = try #require(durationLabel(in: view))
        for _ in 0..<150 {
            view.layoutIfNeeded()
            if summary.numberOfLines == 0 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        view.layoutIfNeeded()
        #expect(detail.isHidden)
        let line = try #require(foldLineView(in: view))
        let summaryInLine = summary.convert(summary.bounds, to: line)
        // The summary's frame ends one vertical inset above the line's bottom edge, with no gap for the hidden detail.
        #expect(
            abs(line.bounds.maxY - summaryInLine.maxY - ChatFoldLine.verticalInset) < 1,
            "gap under the summary: \(line.bounds.maxY - summaryInLine.maxY)"
        )
    }

    /// A timeline cell sizes itself from this view. At an accessibility size its
    /// text must make the line taller, not spill out of a 44 pt one.
    @Test func chipGrowsAroundItsTextAtAccessibilitySizes() async throws {
        let workLine = makeWorkLine(
            buckets: [.init(kind: .read, count: 4), .init(kind: .tooling, count: 7)],
            startedAt: timestamp,
            intervalEndedAt: Date(timeIntervalSince1970: 9)
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(workLine: workLine)
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        let host = UIViewController()
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.view.topAnchor),
        ])
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { host.traitOverrides.remove(UITraitPreferredContentSizeCategory.self); hideTestWindow(window); window.rootViewController = nil }

        func fittedHeight() -> CGFloat {
            view.layoutIfNeeded()
            return view.systemLayoutSizeFitting(CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        }
        host.traitOverrides.preferredContentSizeCategory = .large
        let standardHeight = fittedHeight()
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        var height = standardHeight
        for _ in 0..<150 {
            height = fittedHeight()
            if height > standardHeight { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(height > standardHeight + 20, "the row stayed \(height) pt at AX5")

        view.frame.size.height = height
        view.layoutIfNeeded()
        let line = try #require(foldLineView(in: view))
        for label in [try #require(summaryLabel(in: view)), try #require(durationLabel(in: view))] where !label.isHidden {
            let labelInView = label.convert(label.bounds, to: view)
            #expect(
                line.frame.insetBy(dx: -0.5, dy: -0.5).contains(labelInView),
                "\"\(label.text ?? "")\" spills out of the line at AX5: \(labelInView) outside \(line.frame)"
            )
        }
    }
}

@MainActor
private func foldLineView(in view: QuietWorkLineTimelineRowContentView) -> ChatFoldLineView? {
    firstFoldLineView(in: view)
}

@MainActor
private func firstFoldLineView(in view: UIView) -> ChatFoldLineView? {
    if let match = view as? ChatFoldLineView { return match }
    for subview in view.subviews {
        if let found = firstFoldLineView(in: subview) { return found }
    }
    return nil
}

@MainActor
private func summaryLabel(in view: QuietWorkLineTimelineRowContentView) -> UILabel? {
    foldLineView(in: view)?.titleLabel
}

@MainActor
private func durationLabel(in view: QuietWorkLineTimelineRowContentView) -> UILabel? {
    foldLineView(in: view)?.detailLabel
}

/// The views VoiceOver would stop on: elements that are not hidden, in a tree
/// whose elements are not hidden either.
@MainActor
private func accessibilityElements(in view: UIView) -> [UIView] {
    guard !view.isHidden, !view.accessibilityElementsHidden else { return [] }
    if view.isAccessibilityElement { return [view] }
    return view.subviews.flatMap(accessibilityElements(in:))
}

@MainActor
private func accessibilityButton(in view: QuietWorkLineTimelineRowContentView) -> UIButton? {
    foldLineView(in: view)?.button
}

private func color(_ lhs: UIColor?, approximatelyEquals rhs: UIColor, tolerance: CGFloat = 0.01) -> Bool {
    guard let lhs else { return false }
    var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
    var rr: CGFloat = 0, rg: CGFloat = 0, rb: CGFloat = 0, ra: CGFloat = 0
    guard lhs.getRed(&lr, green: &lg, blue: &lb, alpha: &la),
          rhs.getRed(&rr, green: &rg, blue: &rb, alpha: &ra)
    else { return false }
    return abs(lr - rr) <= tolerance && abs(lg - rg) <= tolerance && abs(lb - rb) <= tolerance && abs(la - ra) <= tolerance
}
