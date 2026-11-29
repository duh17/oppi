import UIKit
import Testing
@testable import Oppi

@Suite("QuietWorkLineRowContent")
@MainActor
struct QuietWorkLineRowContentTests {
    private let timestamp = Date(timeIntervalSince1970: 0)

    /// A settled pill keeps the time it started (`liveStartedAt`) and the time it
    /// stopped (`intervalEndedAt`); a thinking-only one with no start has no time.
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
        #expect(summary.attributedText?.string == "Worked")
        #expect(try #require(durationLabel(in: view)).text == "12s \u{00B7} 1 step")
        #expect(try #require(durationLabel(in: view)).isHidden == false)
        #expect(try #require(accessibilityButton(in: view)).accessibilityLabel == "Worked 12s \u{00B7} 1 step")
    }

    @Test func thinkingOnlyPillSaysThought() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(buckets: [], startedAt: timestamp, intervalEndedAt: Date(timeIntervalSince1970: 5))
            )
        )
        #expect(try #require(summaryLabel(in: view)).attributedText?.string == "Thought")
        #expect(try #require(durationLabel(in: view)).text == "5s")
    }

    /// A visible cell is reconfigured in place (stream update, tap, press)
    /// without a new layout pass. The pill must stay a capsule anyway.
    @Test func pillStaysACapsuleWhenReconfiguredInPlace() throws {
        let buckets: [QuietWorkBucket] = [.init(kind: .tooling, count: 2)]
        func pill(_ workLine: QuietTimelineWorkLine, isHighlighted: Bool = false) -> QuietWorkLineTimelineRowConfiguration {
            QuietWorkLineTimelineRowConfiguration(
                workLine: workLine,
                isHighlighted: isHighlighted
            )
        }
        let view = QuietWorkLineTimelineRowContentView(
            configuration: pill(makeWorkLine(buckets: buckets, isLive: true))
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        view.layoutIfNeeded()
        let chip = try #require(chipView(in: view))
        let capsuleRadius = chip.bounds.height / 2
        #expect(capsuleRadius > 0)

        let reconfigurations = [
            pill(makeWorkLine(buckets: buckets, isLive: true)),
            pill(makeWorkLine(buckets: buckets)),
            pill(makeWorkLine(buckets: buckets, isExpanded: true)),
            pill(makeWorkLine(buckets: buckets, isExpanded: true), isHighlighted: true),
            pill(makeWorkLine(buckets: buckets)),
        ]
        for configuration in reconfigurations {
            view.configuration = configuration
            #expect(chip.layer.cornerRadius == capsuleRadius)
        }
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
        let darkText = try #require(label.attributedText)
        let darkForeground = try #require(attributedColor(in: darkText, for: "Worked"))

        ThemeRuntimeState.setThemeID(.light)
        view.configuration = configuration
        let lightText = try #require(label.attributedText)
        let lightForeground = try #require(attributedColor(in: lightText, for: "Worked"))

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
        let summary = try #require(label.attributedText)
        let foreground = try #require(attributedColor(in: summary, for: "Working"))
        #expect(color(foreground, approximatelyEquals: ThemeRuntimeState.currentPalette().ui.blue))
        #expect(try #require(accessibilityButton(in: view)).accessibilityValue == "Working, Collapsed")
    }

    /// The pill is neutral beside the reply prose: no border, and a fill that is
    /// not the user bubble's.
    @Test func pillFillIsNeutralAndBorderless() throws {
        let view = QuietWorkLineTimelineRowContentView(
            configuration: QuietWorkLineTimelineRowConfiguration(
                workLine: makeWorkLine(buckets: [.init(kind: .tooling, count: 1)])
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        view.layoutIfNeeded()

        let chip = try #require(chipView(in: view))
        let palette = ThemeRuntimeState.currentPalette()
        #expect(color(chip.backgroundColor, approximatelyEquals: palette.ui.bgHighlight))
        #expect(color(chip.backgroundColor, approximatelyEquals: palette.ui.userMessageBg) == false)
        #expect(chip.layer.borderWidth == 0)
    }

    /// Stacked, a chip with no detail line ends under its summary, with no gap for the hidden label.
    @Test func stackedChipWithoutDetailEndsUnderItsSummary() async throws {
        // Nothing to say after the verb: no time and no steps is a thinking-only
        // pill with no clock, so its detail label is hidden.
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
        let chip = try #require(chipView(in: view)).frame
        // The summary's frame ends one stacked padding (10 pt) above the chip's bottom edge.
        #expect(abs(chip.maxY - summary.frame.maxY - 10) < 1, "gap under the summary: \(chip.maxY - summary.frame.maxY)")
    }

    /// A timeline cell sizes itself from this view. At an accessibility size its
    /// text must make the chip taller, not spill out of a 44 pt one.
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
        let chip = try #require(chipView(in: view)).frame
        for label in [try #require(summaryLabel(in: view)), try #require(durationLabel(in: view))] where !label.isHidden {
            #expect(
                chip.insetBy(dx: -0.5, dy: -0.5).contains(label.frame),
                "\"\(label.attributedText?.string ?? label.text ?? "")\" spills out of the chip at AX5: \(label.frame) outside \(chip)"
            )
        }
    }
}

@MainActor
private func chipView(in view: QuietWorkLineTimelineRowContentView) -> UIView? {
    Mirror(reflecting: view).children.first { $0.label == "chipView" }?.value as? UIView
}

@MainActor
private func summaryLabel(in view: QuietWorkLineTimelineRowContentView) -> UILabel? {
    Mirror(reflecting: view).children.first { $0.label == "summaryLabel" }?.value as? UILabel
}

@MainActor
private func durationLabel(in view: QuietWorkLineTimelineRowContentView) -> UILabel? {
    Mirror(reflecting: view).children.first { $0.label == "durationLabel" }?.value as? UILabel
}

@MainActor
private func accessibilityButton(in view: QuietWorkLineTimelineRowContentView) -> UIButton? {
    Mirror(reflecting: view).children.first { $0.label == "button" }?.value as? UIButton
}

private func attributedColor(in attributed: NSAttributedString, for text: String) -> UIColor? {
    let range = (attributed.string as NSString).range(of: text)
    guard range.location != NSNotFound else { return nil }
    return attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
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
