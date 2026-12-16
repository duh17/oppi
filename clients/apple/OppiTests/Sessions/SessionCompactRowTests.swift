import Foundation
import Testing
import UIKit
@testable import Oppi

/// A compact row (a lead's session listed under its open card): the circle at the compact share of the
/// Icon Size, its model always beside the one detail Settings › Session Rows › Row Detail picks, and no
/// unread dot below the top level.
@MainActor
@Suite("Session compact row")
struct SessionCompactRowTests {
    private let catalog = [
        ModelInfo(id: "anthropic/claude-opus-5-5", name: "Claude Opus 5.5", provider: "anthropic", contextWindow: 200_000),
    ]

    private func session() -> Session {
        var session = Session(
            id: "compact",
            workspaceId: "ws",
            workspaceName: "shop-app",
            name: "worker-dead-code-sweep-server",
            status: .ready,
            createdAt: Date(timeIntervalSince1970: 1_000),
            lastActivity: Date(timeIntervalSince1970: 1_000),
            model: "anthropic/claude-opus-5-5",
            messageCount: 12,
            tokens: TokenUsage(input: 8_000, output: 1_200),
            cost: 1.4
        )
        session.contextTokens = 50_000
        session.contextWindow = 200_000
        session.programStatus = ProgramStatus(state: .idle, since: Date(timeIntervalSince1970: 1_000))
        return session
    }

    /// The facts the row shows (`automationElements`, the views its VoiceOver label joins), as text.
    private func spoken(
        _ detail: SessionRowDetail,
        in window: UIWindow,
        session: Session? = nil,
        width: CGFloat = 360
    ) -> String {
        let row = SessionRowView(combinesAccessibility: true, layout: .compact)
        row.frame = CGRect(x: 0, y: 0, width: width, height: 44)
        window.addSubview(row)
        defer { row.removeFromSuperview() }
        row.apply(
            SessionRowView.Content(
                presentation: SessionRowPresentationBuilder.make(
                    session: session ?? self.session(), workspaceContext: "shop-app", catalogModels: catalog
                ),
                compactDetail: detail
            ),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        window.layoutIfNeeded()
        return text(of: row)
    }

    private func text(of row: SessionRowView?) -> String {
        let facts = (row?.automationElements ?? []).compactMap { $0 as? UIView }
        return facts.compactMap { ($0 as? UILabel)?.text ?? $0.accessibilityLabel }.joined(separator: ", ")
    }

    @Test func rowDetailPicksTheOneMetricTheRowShowsBesideTheModel() {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }
        let cost = SessionFormatting.costString(1.4)
        let model = "Claude Opus 5.5"

        let context = spoken(.context, in: window)
        #expect(context.contains("25%"))
        #expect(context.contains(model))
        #expect(!context.contains(cost))

        let costRow = spoken(.cost, in: window)
        #expect(costRow.contains(cost))
        #expect(costRow.contains(model))
        #expect(!costRow.contains("25%"))

        let workspace = spoken(.workspace, in: window)
        #expect(workspace.contains("Workspace shop-app"))
        #expect(workspace.contains(model))
        #expect(!workspace.contains("25%") && !workspace.contains(cost))

        let timeRow = spoken(.time, in: window)
        #expect(timeRow.contains(model))
        #expect(!timeRow.contains("25%") && !timeRow.contains(cost))

        let filesRow = spoken(.files, in: window)
        #expect(filesRow.contains(model))
        #expect(!filesRow.contains("25%") && !filesRow.contains(cost))

        // Every choice keeps the name, model, and the status VoiceOver reads, and shows nothing else.
        for detail in SessionRowDetail.allCases {
            let label = spoken(detail, in: window)
            #expect(label.contains("worker-dead-code-sweep-server"), "\(detail) name")
            #expect(label.contains(model), "\(detail) model")
            #expect(label.contains("Idle"), "\(detail) status")
        }
    }

    @Test func modelIsAlwaysShownAndStoredModelDetailFallsBackToTheDefault() {
        #expect(SessionRowDetail.allCases.map(\.rawValue) == ["context", "cost", "workspace", "time", "files"])
        let suite = "SessionCompactRowTests.model"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("model", forKey: AppPreferenceStore.Appearance.sessionRowDetailKey)
        #expect(
            AppPreferenceStore.Appearance.sessionRowDetail(in: defaults) == .context,
            "A stored model choice falls back to the default now that every compact row shows the model"
        )
    }

    /// The model truncates before its detail and status so the compact row keeps its two short lines.
    @Test func aLongModelTruncatesBeforeTheDetailAndStatus() throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }
        var long = session()
        long.model = "anthropic/claude-opus-5-5-with-an-extremely-long-model-name-for-narrow-rows"
        let row = SessionRowView(combinesAccessibility: true, layout: .compact)
        row.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        window.addSubview(row)
        defer { row.removeFromSuperview() }
        row.apply(
            SessionRowView.Content(presentation: SessionRowPresentationBuilder.make(session: long)),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        row.frame.size.height = row.systemLayoutSizeFitting(
            CGSize(width: 300, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        window.layoutIfNeeded()

        func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
            root.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: $0, type) }
        }
        let labels = descendants(of: row, UILabel.self).filter { !$0.isHidden }
        let model = try #require(labels.first {
            ($0.text ?? $0.attributedText?.string ?? "").lowercased().contains("claude-opus")
        })
        let percent = try #require(labels.first { $0.text == "25%" })
        let status = try #require(labels.first { $0.text == "Idle" })
        #expect(model.bounds.width < model.intrinsicContentSize.width - 1, "The long model should truncate")
        #expect(percent.bounds.width >= percent.intrinsicContentSize.width - 0.5, "The detail stays whole")
        #expect(status.bounds.width >= status.intrinsicContentSize.width - 0.5, "The status stays whole")
        #expect(row.bounds.height < 64, "A compact row keeps its two short lines")
    }

    /// The unseen-outcome dot draws on a top-level row and never inside an expanded thread; a blocked
    /// child keeps its dot at any depth.
    @Test func subAgentRowsNeverDrawTheUnreadDot() throws {
        var unread = session()
        unread.status = .ready
        unread.programStatus = ProgramStatus(
            state: .error, message: "boom", since: Date(timeIntervalSince1970: 2_000)
        )
        var blocked = session()
        blocked.status = .ready
        blocked.programStatus = ProgramStatus(
            state: .blocked, kind: .question, since: Date(timeIntervalSince1970: 2_000)
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 300))
        window.isHidden = false
        defer { hideTestWindow(window) }
        let actions = SessionListRowActions(
            open: { _ in }, toggleThread: { _ in }, toggleStoppedMembers: { _ in },
            stop: { _ in }, resume: { _ in }, delete: { _ in nil }, lockTarget: { _ in nil }
        )
        func dot(for session: Session, depth: Int, statusWord: String) throws -> UIView {
            let entry = SessionListEntry(session: session, thread: nil, outsideRoot: nil, depth: depth)
            let view = SessionListEntryConfiguration(
                row: SessionListRowContent(
                    entry: entry,
                    presentation: SessionRowPresentationBuilder.make(session: session),
                    statuses: [:]
                ),
                display: .standard,
                themeID: .dark,
                iconAssetCache: nil,
                actions: actions
            ).makeContentView()
            view.frame = CGRect(x: 0, y: 0, width: 360, height: depth >= 2 ? 60 : 90)
            window.addSubview(view)
            window.layoutIfNeeded()
            defer { view.removeFromSuperview() }

            func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
                root.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: $0, type) }
            }
            let row = try #require(descendants(of: view, SessionRowView.self).first)
            let iconContainer = try #require(row.subviews.first { $0.subviews.contains { $0 is SessionGridBadgeView } })
            let dot = try #require(iconContainer.subviews.first { !($0 is SessionGridBadgeView) })
            let statusTexts = descendants(of: row, UILabel.self).compactMap(\.text)
            #expect(statusTexts.contains(statusWord), "Status stays in the row: \(statusTexts)")
            return dot
        }
        #expect(try dot(for: unread, depth: 0, statusWord: "Error").isHidden == false, "A top-level row keeps its unread dot")
        #expect(try dot(for: unread, depth: 1, statusWord: "Error").isHidden, "A thread child never draws the unread dot")
        #expect(try dot(for: unread, depth: 2, statusWord: "Error").isHidden, "A lead's compact member never draws the unread dot")
        #expect(try dot(for: blocked, depth: 1, statusWord: "Question").isHidden == false, "A blocked thread child keeps its dot")
        #expect(try dot(for: blocked, depth: 2, statusWord: "Question").isHidden == false, "A blocked compact member keeps its dot")
    }

    /// A row inside an expanded thread resolves as if never seen: a finished child reads Done and an
    /// errored one Error whether seen or not; a top-level row keeps Idle once seen.
    @Test func threadRowsReadDoneAndErrorWhetherSeenWhileTopLevelKeepsIdle() throws {
        let since = Date(timeIntervalSince1970: 1_000)
        let seenAt = since.addingTimeInterval(60)
        var done = session()
        done.programStatus = ProgramStatus(state: .done, since: since)
        var failed = done
        failed.programStatus = ProgramStatus(state: .error, message: "boom", since: since)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 300))
        window.isHidden = false
        defer { hideTestWindow(window) }
        let actions = SessionListRowActions(
            open: { _ in }, toggleThread: { _ in }, toggleStoppedMembers: { _ in },
            stop: { _ in }, resume: { _ in }, delete: { _ in nil }, lockTarget: { _ in nil }
        )
        func statusWord(for session: Session, depth: Int, seenAt: Date?) throws -> String {
            let entry = SessionListEntry(session: session, thread: nil, outsideRoot: nil, depth: depth)
            let view = SessionListEntryConfiguration(
                row: SessionListRowContent(
                    entry: entry,
                    presentation: SessionRowPresentationBuilder.make(session: session, seenAt: seenAt),
                    statuses: [:]
                ),
                display: .standard,
                themeID: .dark,
                iconAssetCache: nil,
                actions: actions
            ).makeContentView()
            view.frame = CGRect(x: 0, y: 0, width: 360, height: depth >= 2 ? 60 : 90)
            window.addSubview(view)
            window.layoutIfNeeded()
            defer { view.removeFromSuperview() }

            func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
                root.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: $0, type) }
            }
            let labels = descendants(of: view, UILabel.self).filter { !$0.isHidden }.compactMap(\.text)
            let words = SessionStatusKind.allCases.map(\.label)
            return try #require(labels.first { words.contains($0) }, "No status word in \(labels)")
        }

        #expect(try statusWord(for: done, depth: 0, seenAt: seenAt) == "Idle", "A seen top-level Done row reads Idle")
        #expect(try statusWord(for: done, depth: 1, seenAt: seenAt) == "Done", "A thread child reads Done even after being seen")
        #expect(try statusWord(for: done, depth: 2, seenAt: seenAt) == "Done", "A compact member reads Done even after being seen")
        #expect(try statusWord(for: done, depth: 2, seenAt: nil) == "Done")
        #expect(try statusWord(for: failed, depth: 0, seenAt: seenAt) == "Idle", "A seen top-level Error row reads Idle")
        #expect(try statusWord(for: failed, depth: 1, seenAt: seenAt) == "Error")
        #expect(try statusWord(for: failed, depth: 2, seenAt: seenAt) == "Error")
    }

    /// The list's own row reads Row Detail from the saved setting, follows a change while it is on screen,
    /// and shows the time when Row Detail is Time even with Details › Time off.
    @Test func theListRowReadsTheSavedRowDetail() {
        let key = AppPreferenceStore.Appearance.sessionRowDetailKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            NotificationCenter.default.post(name: AppPreferenceStore.Appearance.sessionRowDetailDidChangeNotification, object: nil)
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }

        let entry = SessionListEntry(session: session(), thread: nil, outsideRoot: nil, depth: 2)
        var display = SessionRowDisplay.standard
        display.showsTime = false
        let configuration = SessionListEntryConfiguration(
            row: SessionListRowContent(
                entry: entry,
                presentation: SessionRowPresentationBuilder.make(session: entry.session),
                statuses: [:]
            ),
            display: display,
            themeID: .dark,
            iconAssetCache: nil,
            actions: SessionListRowActions(
                open: { _ in }, toggleThread: { _ in }, toggleStoppedMembers: { _ in },
                stop: { _ in }, resume: { _ in }, delete: { _ in nil }, lockTarget: { _ in nil }
            )
        )
        UserDefaults.standard.set(SessionRowDetail.cost.rawValue, forKey: key)
        let view = configuration.makeContentView()
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 60)
        window.addSubview(view)
        window.layoutIfNeeded()
        func label() -> String {
            let rows = view.subviews.flatMap { [$0] + $0.subviews }.compactMap { $0 as? SessionRowView }
            return text(of: rows.first)
        }
        let cost = SessionFormatting.costString(1.4)
        #expect(label().contains(cost))
        #expect(!label().contains("25%"))

        // Settings saves through the device store, whose hook posts the change.
        UserDefaults.standard.set(SessionRowDetail.time.rawValue, forKey: key)
        NotificationCenter.default.post(name: AppPreferenceStore.Appearance.sessionRowDetailDidChangeNotification, object: nil)
        window.layoutIfNeeded()
        let time = Date(timeIntervalSince1970: 1_000).relativeString(relativeTo: Date())
        #expect(!label().contains(cost))
        #expect(label().contains(time), "Row Detail Time shows the time though Details › Time is off")
    }

    @Test func theCircleIsTheCompactShareOfTheIconSize() {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.isHidden = false
        defer { hideTestWindow(window) }
        let row = SessionRowView(combinesAccessibility: true, layout: .compact)
        row.frame = CGRect(x: 0, y: 0, width: 360, height: 44)
        window.addSubview(row)
        row.apply(
            SessionRowView.Content(presentation: SessionRowPresentationBuilder.make(session: session())),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        window.layoutIfNeeded()
        func badges(in view: UIView) -> [SessionGridBadgeView] {
            view.subviews.flatMap { ([$0 as? SessionGridBadgeView].compactMap { $0 }) + badges(in: $0) }
        }
        let expected = SessionRowIdentity.current.scaled(SessionRowIdentity.compactScale)
        #expect(badges(in: row).first?.bounds.width == expected.side)
        #expect(row.textInset == expected.textInset)
    }
}

/// A compact row's context detail: how full the session's window is.
@Suite("Session context usage")
struct SessionContextUsageTests {
    private func session(_ id: String, tokens: Int?, window: Int?, model: String = "custom/model") -> Session {
        var session = Session(
            id: id,
            workspaceId: "ws",
            name: id,
            status: .ready,
            createdAt: Date(timeIntervalSince1970: 0),
            lastActivity: Date(timeIntervalSince1970: 0),
            model: model,
            messageCount: 1,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0
        )
        session.contextTokens = tokens
        session.contextWindow = window
        return session
    }

    @Test func theFractionSkipsUnknownWindowsAndCapsAtFull() {
        #expect(SessionContextUsage.fraction(of: session("most", tokens: 166_000, window: 200_000)) == 0.83)
        #expect(SessionContextUsage.fraction(of: session("no-use", tokens: nil, window: 200_000)) == nil)
        #expect(SessionContextUsage.fraction(of: session("no-window", tokens: 900_000, window: nil)) == nil)
        #expect(SessionContextUsage.fraction(of: session("zero", tokens: 10, window: 0)) == nil)
        // A full window caps at 1: a session past its window is full, not 120 %.
        #expect(SessionContextUsage.fraction(of: session("past", tokens: 240_000, window: 200_000)) == 1)
    }
}
