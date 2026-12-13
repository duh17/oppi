import Foundation
import Testing
import UIKit
@testable import Oppi

/// Running work on a plugin page, drawn from `protocol/screens.json`'s `runningWork` page (background
/// jobs): an item's count, bar and Stop, its output behind a chevron, a section that opens folded,
/// and a section of place tiles. Every count on the page moves with the page's one clock, and only while the
/// page shows; Stop asks first and then sends `act` for its row with no values of the app's.
@MainActor
@Suite("Plugin screen running work", .serialized)
struct PluginScreenRunningWorkTests {
    private static let entry = "test.entry"

    /// The running-work page with every `since` moved to `start`, so its counts read from it.
    private static func runningWork(since start: Date) throws -> JSONValue {
        struct Fixture: Decodable { let pages: [String: JSONValue] }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
        let ms = start.timeIntervalSince1970 * 1000
        func moved(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(let fields):
                .object(Dictionary(uniqueKeysWithValues: fields.map { key, field in
                    (key, key == "since" ? .number(ms) : moved(field))
                }))
            case .array(let items): .array(items.map(moved))
            default: value
            }
        }
        return moved(try #require(fixture.pages["runningWork"]))
    }

    private func show(_ screen: PluginScreenViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1200)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func screen(_ root: AppRootEnvironment = makeTestAppRoot()) -> PluginScreenViewController {
        PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root)
    }

    /// Runs the page's passes and lays it out until `ready` holds and a row shows, unless the page is
    /// one `needsRows: false` says shows none (a folded section is only its header).
    @discardableResult
    private func settle(_ screen: PluginScreenViewController, needsRows: Bool = true, until ready: @escaping () -> Bool = { true }) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.setNeedsUpdateProperties()
            screen.updatePropertiesIfNeeded()
            screen.view.window?.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return (!needsRows || !screen.collectionView.visibleCells.isEmpty) && ready()
        }
    }

    private func id(_ section: String, _ row: String) -> String { "screen.\(Self.entry).list.\(section).\(row)" }

    private func views<T: UIView>(_ type: T.Type, _ identifier: String, in screen: PluginScreenViewController) -> [T] {
        screen.collectionView.visibleCells.flatMap { cell in
            ([cell] + Self.descendants(of: cell)).compactMap { $0 as? T }.filter { $0.accessibilityIdentifier == identifier }
        }
    }

    /// The shown cell that holds `view`.
    private func cell(holding view: UIView, in screen: PluginScreenViewController) -> UICollectionViewCell? {
        screen.collectionView.visibleCells.first { view.isDescendant(of: $0) }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func items(in section: String, of screen: PluginScreenViewController) -> [String] {
        screen.items(in: section)
    }

    private func header(_ section: String, of screen: PluginScreenViewController) -> ListHeaderCell? {
        headerView(section, of: screen) as? ListHeaderCell
    }

    private func headerView(_ section: String, of screen: PluginScreenViewController) -> UICollectionReusableView? {
        guard let index = screen.dataSource?.snapshot().sectionIdentifiers.firstIndex(of: section) else { return nil }
        screen.collectionView.layoutIfNeeded()
        return screen.collectionView.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: index)
        )
    }

    /// `view`'s leading edge in the list's coordinates.
    private func leading(_ view: UIView, in screen: PluginScreenViewController) -> CGFloat {
        view.convert(view.bounds, to: screen.collectionView).minX
    }

    /// Where the separator of the cell that holds `view` starts, in the list's coordinates.
    private func separatorStart(of view: UIView, in screen: PluginScreenViewController) -> CGFloat? {
        guard let cell = cell(holding: view, in: screen) as? UICollectionViewListCell else { return nil }
        return cell.convert(cell.separatorLayoutGuide.layoutFrame, to: screen.collectionView).minX
    }

    /// `ago` seconds before now, on a whole second: a count read from it at a whole second later
    /// is exact, with no fraction lost to the trip through milliseconds.
    private static func wholeSecond(ago: TimeInterval) -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - ago).rounded(.down))
    }

    @Test("an item with a chosen icon leads with it, in the symbol's column, and one without keeps its symbol")
    func itemLeadsWithItsIcon() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: Date())))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.dev"), in: screen).isEmpty }
        func lead(_ row: String, title text: String) throws -> (icons: [IconChoiceUIView], symbols: [UIImageView], titleX: CGFloat) {
            let button = try #require(views(UIButton.self, id("running", row), in: screen).first)
            let cell = try #require(cell(holding: button, in: screen))
            let all = Self.descendants(of: cell)
            let title = try #require(all.compactMap { $0 as? UILabel }.first { $0.text == text })
            return (
                all.compactMap { $0 as? IconChoiceUIView },
                all.compactMap { $0 as? UIImageView }.filter { $0.image?.isSymbolImage == true && !($0.superview is IconChoiceUIView) && $0.bounds.width == PluginScreenStyle.symbolWidth },
                title.convert(title.bounds, to: cell).minX
            )
        }
        let dev = try lead("job.dev", title: "bun run dev")
        let test = try lead("job.test", title: "npm test")
        #expect(dev.icons.count == 1, "the row with an icon draws it")
        #expect(dev.symbols.isEmpty, "and not its symbol")
        #expect(test.icons.isEmpty && test.symbols.count == 1, "a row without one keeps its symbol")
        // The icon stands in the symbol's column: both titles start at one edge.
        #expect(abs(dev.titleX - test.titleX) < 0.5)
    }

    @Test("a running item shows its count, its bar and its Stop; the tiles show their places")
    func runningItemDraws() async throws {
        let start = Self.wholeSecond(ago: 83)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: start)))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).isEmpty }

        let row = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        let cell = try #require(cell(holding: row, in: screen))
        screen.tickElapsed(at: start.addingTimeInterval(83))
        let count = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenElapsedLabel }.first)
        #expect(count.text == "1:23")
        #expect(row.accessibilityLabel == "npm test")
        #expect(row.accessibilityValue == "server · 214 of 512 files, Running, 1 minute, 23 seconds, 42%")
        let bar = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenProgressBar }.first)
        #expect(bar.progress == 0.42)

        // Stop: a small outlined button, red for its destructive action, its own element after
        // the row's; and the chevron that opens the output.
        let stop = try #require(views(UIButton.self, id("running", "job.test.action"), in: screen).first)
        #expect(stop.configuration?.title == "Stop" && stop.isEnabled)
        #expect(stop.tintColor == ThemeRuntimeState.currentPalette().ui.red)
        let chevron = try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first)
        #expect(chevron.accessibilityValue == "Collapsed")
        #expect(cell.accessibilityElements as? [UIView] == [row, stop, chevron])
        // The row's taps go to its own button where it sits, to the row elsewhere.
        #expect(cell.hitTest(stop.convert(CGPoint(x: stop.bounds.midX, y: stop.bounds.midY), to: cell), with: nil) === stop)
        #expect(cell.hitTest(CGPoint(x: 30, y: cell.bounds.midY), with: nil) === row)

        // The places as tiles, each a button under its own id.
        await settle(screen) { screen.collectionView.visibleCells.contains { $0.accessibilityIdentifier == self.id("output", "sim") } }
        let tiles = ["coverage", "log", "sim"].compactMap { tile in
            screen.collectionView.visibleCells.first { $0.accessibilityIdentifier == id("output", tile) }
        }
        #expect(tiles.count == 3)
        #expect(tiles.allSatisfy { $0 is PluginScreenTileCell && $0.accessibilityTraits.contains(.button) })
        #expect(tiles.first?.accessibilityLabel?.hasPrefix("Coverage") == true)
    }

    @Test("one clock per page: it runs while the page shows a count, and one tick moves every count")
    func onePageClock() async throws {
        let start = Self.wholeSecond(ago: 10)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        // A page without a count has no clock.
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object(["kind": .string("item"), "id": .string("a"), "title": .string("idle")])]),
            ])]),
        ])))
        await settle(screen)
        #expect(!screen.isCounting)

        screen.receive(.value(watch: "w", value: try Self.runningWork(since: start)))
        await settle(screen) { screen.isCounting }
        #expect(screen.isCounting)
        let counts = screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }.compactMap { $0 as? PluginScreenElapsedLabel }
        #expect(counts.count == 2)
        screen.tickElapsed(at: start.addingTimeInterval(3725))
        #expect(counts.map(\.text) == ["1:02:05", "1:02:05"])

        // Off screen, no clock.
        window.rootViewController = UIViewController()
        #expect(await waitForMainActorCondition { !screen.isCounting })
    }

    @Test("a running item keeps the row it drew while it is pressed and repainted, and its count keeps moving")
    func pressedRowKeepsItsViews() async throws {
        let start = Self.wholeSecond(ago: 10)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: start)))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).isEmpty }
        let row = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        let cell = try #require(cell(holding: row, in: screen) as? UICollectionViewListCell)
        let drawn = { Self.descendants(of: cell.contentView).map(ObjectIdentifier.init) }
        let before = drawn()
        let count = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenElapsedLabel }.first)

        // A press and its release, and a repaint, as the row's own highlight and the list's theme
        // pass send them: each applies the row's configuration again.
        cell.isHighlighted = true
        cell.layoutIfNeeded()
        cell.isHighlighted = false
        cell.layoutIfNeeded()
        cell.setNeedsUpdateConfiguration()
        cell.layoutIfNeeded()
        // Built again, the row's views and constraints were new, and the list measured it again.
        #expect(drawn() == before, "the row drew itself again")
        screen.tickElapsed(at: start.addingTimeInterval(65))
        #expect(count.window != nil && count.text == "1:05")
    }

    @Test("a section the server sends collapsed opens folded; its header folds it, and the page keeps the choice")
    func collapsedSectionFolds() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        let page = try Self.runningWork(since: Date())
        screen.receive(.value(watch: "w", value: page))
        await settle(screen)
        #expect(items(in: "finished", of: screen).isEmpty)
        let folded = try #require(header("finished", of: screen))
        #expect(folded.accessibilityIdentifier == "screen.\(Self.entry).list.finished")
        #expect(folded.accessibilityLabel == "Finished" && folded.accessibilityValue == "Collapsed")
        #expect(folded.accessibilityTraits.contains(.button))
        // A section the server leaves unfoldable keeps the plain heading every list has.
        let plain = try #require(headerView("running", of: screen))
        #expect(!(plain is ListHeaderCell))
        #expect(type(of: plain) == UICollectionViewListCell.self)

        #expect(folded.accessibilityActivate())
        await settle(screen) { self.items(in: "finished", of: screen) == ["job.lint"] }
        #expect(header("finished", of: screen)?.accessibilityValue == "Expanded")

        // The server sends the page again, still `collapsed`: the person's choice holds.
        screen.receive(.value(watch: "w", value: page))
        await settle(screen)
        #expect(items(in: "finished", of: screen) == ["job.lint"])

        #expect(header("finished", of: screen)?.accessibilityActivate() == true)
        await settle(screen) { self.items(in: "finished", of: screen).isEmpty }
    }

    @Test("a holding surface's control ends the first header line, right after its chevron and at its size, as sections come and go")
    func firstHeaderHoldsTheHostsControls() async throws {
        let screen = screen()
        // One glyph button, as a chat view's drawer gives its page.
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: ListHeaderCell.symbolConfiguration)
        configuration.contentInsets = .zero
        let controls = UIButton(configuration: configuration)
        screen.topTrailingControls = controls
        let window = try show(screen)
        defer { hideTestWindow(window) }
        let full = try Self.runningWork(since: Date())
        // Shown first, so the page's own "connect to a server" row, which appearing without a
        // server adds, is gone with the value.
        await settle(screen)
        screen.receive(.value(watch: "w", value: full))
        await settle(screen) { screen.dataSource?.snapshot().sectionIdentifiers.first == "running" }
        /// The fold chevron's trailing edge, from the header's own trailing edge.
        func chevronGap(_ section: String) throws -> CGFloat {
            let header = try #require(
                header(section, of: screen),
                "no \(section) header in \(screen.dataSource?.snapshot().sectionIdentifiers ?? [])"
            )
            let chevron = try #require(
                Self.descendants(of: header).compactMap { $0 as? UIImageView }.first { $0.image != nil },
                "no chevron in \(Self.descendants(of: header).map { "\(type(of: $0))" })"
            )
            return header.bounds.maxX - chevron.convert(chevron.bounds, to: header).maxX
        }
        // Finished is not the first section: its chevron keeps the sheet's edge, and the
        // controls are on the first header's line.
        #expect(try chevronGap("finished") < 40)
        #expect(try controls.isDescendant(of: #require(headerView("running", of: screen))))

        // The jobs ended: Finished is the page's first section now, under the host's controls.
        guard case .object(var fields) = full, case .array(let sections)? = fields["sections"] else {
            throw CocoaError(.coderReadCorrupt)
        }
        fields["sections"] = .array(sections.filter { section in
            if case .object(let s) = section, s["id"] == .string("finished") { return true }
            return false
        })
        screen.receive(.value(watch: "w", value: .object(fields)))
        await settle(screen, needsRows: false) { screen.dataSource?.snapshot().sectionIdentifiers.first == "finished" }
        let first = try #require(header("finished", of: screen))
        let chevron = try #require(
            Self.descendants(of: first).compactMap { $0 as? UIImageView }.first { $0.image != nil && !$0.isDescendant(of: controls) }
        )
        let chevronFrame = chevron.convert(chevron.bounds, to: first)
        let controlsFrame = controls.convert(controls.bounds, to: first)
        let glyph = try #require(controls.imageView)
        let glyphFrame = glyph.convert(glyph.bounds, to: first)
        #expect(
            controlsFrame.minX >= chevronFrame.maxX && controlsFrame.minX - chevronFrame.maxX <= 20
                && first.bounds.maxX - controlsFrame.maxX < 40,
            "the control ends the line, right after the chevron: chevron \(chevronFrame), control \(controlsFrame), header \(first.bounds)"
        )
        // On one line, centred on one another.
        #expect(abs(chevronFrame.midY - glyphFrame.midY) < 1, "chevron \(chevronFrame) vs glyph \(glyphFrame)")
        #expect(controls.isDescendant(of: first), "the controls moved to the new first header")
        // The fold stays one element beside them, still a button that folds.
        let elements = try #require(first.accessibilityElements)
        #expect(elements.count == 2 && (elements.last as? UIView) === controls)
        let fold = try #require(elements.first as? UIAccessibilityElement)
        #expect(fold.accessibilityIdentifier == "screen.\(Self.entry).list.finished")
        #expect(fold.accessibilityTraits.contains(.button))
    }

    /// A holding surface's controls that note each header they land in: put straight into one, or
    /// in a view a header then takes in.
    private final class TrackedControls: UIStackView {
        var holders: [ObjectIdentifier] = []

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            noteHeader()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            noteHeader()
        }

        private func noteHeader() {
            var view = superview
            while let current = view, !(current is UICollectionReusableView) { view = current.superview }
            if let header = view { holders.append(ObjectIdentifier(header)) }
        }
    }

    @Test("a holding surface's controls belong to one header at a time, as a section comes above them, a detail opens and a section unfolds")
    func hostsControlsBelongToOneHeaderAtATime() async throws {
        let screen = screen()
        let controls = TrackedControls(arrangedSubviews: (0..<2).map { _ in
            let button = UIButton()
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 32), button.heightAnchor.constraint(equalToConstant: 32),
            ])
            return button
        })
        controls.spacing = 8
        screen.topTrailingControls = controls
        let window = try show(screen)
        defer { hideTestWindow(window) }
        /// The headers the controls went to while `change` settled, one entry per stay. Two
        /// headers holding one view take it from each other on every layout pass.
        func moves(_ change: () -> Void, until ready: @escaping () -> Bool) async -> [ObjectIdentifier] {
            controls.holders = []
            change()
            _ = await waitForMainActorCondition(timeout: .seconds(3)) {
                screen.setNeedsUpdateProperties()
                screen.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
                return ready()
            }
            var stays: [ObjectIdentifier] = []
            for holder in controls.holders where stays.last != holder { stays.append(holder) }
            return stays
        }
        // Only what finished at first, under the controls; then a job starts, and Running comes
        // above it, its header taking the controls while Finished's still shows.
        await settle(screen)
        let full = try Self.runningWork(since: Date())
        guard case .object(var fields) = full, case .array(let sections)? = fields["sections"] else {
            throw CocoaError(.coderReadCorrupt)
        }
        fields["sections"] = .array(sections.filter { section in
            if case .object(let s) = section, s["id"] == .string("finished") { return true }
            return false
        })
        let first = { screen.dataSource?.snapshot().sectionIdentifiers.first }
        let finishedOnly = await moves(
            { screen.receive(.value(watch: "w", value: .object(fields))) },
            until: { first() == "finished" && self.header("finished", of: screen) != nil }
        )
        #expect(finishedOnly.count <= 1, "the controls went back and forth between headers: \(finishedOnly)")
        let started = await moves(
            { screen.receive(.value(watch: "w", value: full)) },
            until: { first() == "running" && !self.items(in: "running", of: screen).isEmpty }
        )
        #expect(started.count == 1, "the controls did not go once to Running's header: \(started)")
        // The chevron and the fold, as their taps send them, leave the controls where they are.
        let chevron = try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first)
        let detail = await moves(
            { chevron.sendActions(for: .primaryActionTriggered) },
            until: { self.items(in: "running", of: screen).count == 4 }
        )
        #expect(detail.isEmpty, "the chevron moved the controls: \(detail)")
        let finished = try #require(header("finished", of: screen))
        let unfolded = await moves(
            { _ = finished.accessibilityActivate() },
            until: { self.items(in: "finished", of: screen) == ["job.lint"] }
        )
        #expect(unfolded.isEmpty, "the fold moved the controls: \(unfolded)")
        #expect(try controls.isDescendant(of: #require(headerView("running", of: screen))), "the controls left the first header")
    }

    @Test("a first section without a header still gets a header line for the holding surface's controls")
    func headerlessFirstSectionHoldsTheHostsControls() async throws {
        let screen = screen()
        let buttons = (0..<2).map { _ in
            let button = UIButton()
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 32), button.heightAnchor.constraint(equalToConstant: 32),
            ])
            return button
        }
        let controls = UIStackView(arrangedSubviews: buttons)
        controls.spacing = 8
        screen.topTrailingControls = controls
        let window = try show(screen)
        defer { hideTestWindow(window) }
        await settle(screen)
        let page: JSONValue = .object([
            "title": .string("Board"),
            "sections": .array([.object([
                "id": .string("items"),
                "rows": .array([.object(["kind": .string("item"), "id": .string("a"), "title": .string("Ship it")])]),
            ])]),
        ])
        screen.receive(.value(watch: "w", value: page))
        await settle(screen) { screen.dataSource?.snapshot().sectionIdentifiers.first == "items" }
        let header = try #require(headerView("items", of: screen), "the headerless section has no header line")
        #expect(controls.isDescendant(of: header))
        let frame = controls.convert(controls.bounds, to: header)
        #expect(frame.width >= 72 && header.bounds.contains(frame), "the controls lie inside the header: \(frame)")
    }

    @Test("a section whose fold comes or goes gets the other header in place")
    func foldFlipReloadsTheHeader() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        func page(collapsed: Bool?) -> JSONValue {
            var section: [String: JSONValue] = [
                "id": .string("jobs"), "header": .string("Jobs"),
                "rows": .array([.object(["kind": .string("item"), "id": .string("a"), "title": .string("lint")])]),
            ]
            if let collapsed { section["collapsed"] = .bool(collapsed) }
            return .object(["title": .string("Jobs"), "sections": .array([.object(section)])])
        }
        screen.receive(.value(watch: "w", value: page(collapsed: nil)))
        await settle(screen)
        #expect(header("jobs", of: screen) == nil, "a section without a fold has the plain heading")

        screen.receive(.value(watch: "w", value: page(collapsed: false)))
        await settle(screen) { self.header("jobs", of: screen) != nil }
        #expect(header("jobs", of: screen)?.accessibilityValue == "Expanded")

        screen.receive(.value(watch: "w", value: page(collapsed: nil)))
        await settle(screen) { self.header("jobs", of: screen) == nil }
        #expect(type(of: try #require(headerView("jobs", of: screen))) == UICollectionViewListCell.self)
    }

    @Test("an item's detail opens in place under it, one step in, from its chevron")
    func detailOpensInPlace() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: Date())))
        await settle(screen)
        #expect(items(in: "running", of: screen) == ["job.test", "job.dev"])

        try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first).sendActions(for: .primaryActionTriggered)
        await settle(screen) { self.items(in: "running", of: screen).count == 4 }
        #expect(items(in: "running", of: screen) == ["job.test", "job.test.output", "job.test.command", "job.dev"])
        let output = try #require(views(UICollectionViewListCell.self, id("running", "job.test.output"), in: screen).first)
        // The detail starts where its item's title does, and so do the lines between and after
        // it, so the next item reads as the parent's peer.
        let parentRow = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        let parentCell = try #require(cell(holding: parentRow, in: screen))
        let title = try #require(Self.descendants(of: parentCell).compactMap { $0 as? UILabel }.first { $0.text == "npm test" })
        let titleX = leading(title, in: screen)
        let tail = try #require(Self.descendants(of: output).compactMap { $0 as? UITextView }.first)
        #expect(abs(leading(tail, in: screen) - titleX) < 1, "\(leading(tail, in: screen)) vs \(titleX)")
        let command = try #require(views(UICollectionViewListCell.self, id("running", "job.test.command"), in: screen).first)
        let label = try #require(Self.descendants(of: command).compactMap { $0 as? UILabel }.first { $0.text == "Command" })
        #expect(abs(leading(label, in: screen) - titleX) < 1, "\(leading(label, in: screen)) vs \(titleX)")
        for detail in [output, command] {
            let start = try #require(separatorStart(of: detail, in: screen))
            #expect(abs(start - titleX) < 1, "separator at \(start) vs \(titleX)")
        }
        #expect(output.accessibilityLabel?.contains("tests/plugin-host.test.ts 14/52") == true)
        let mono = Self.descendants(of: output).compactMap { $0 as? UITextView }.first?.font
        #expect(mono?.fontName.lowercased().contains("mono") == true, "\(String(describing: mono))")
        #expect(views(UIButton.self, id("running", "job.test.detail"), in: screen).first?.accessibilityValue == "Expanded")

        try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first).sendActions(for: .primaryActionTriggered)
        await settle(screen) { self.items(in: "running", of: screen).count == 2 }
    }

    /// The running-work page over a scripted stream: what the app sent (`frames`), and the watch.
    @MainActor
    private struct Live {
        let screen: PluginScreenViewController
        let window: UIWindow
        let stream: PluginScreenStream
        let socket: ScriptedScreenSocket
        let watchId: String
        let scope: TestURLProtocol.RouteScope

        var frames: [JSONValue] { socket.sent.compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } }
        var acts: [JSONValue] { frames.filter { $0.field("type") == .string("act") } }

        func end() async {
            stream.unwatch(watchId)
            _ = await scope.settle()
            scope.end()
            hideTestWindow(window)
        }
    }

    /// Opens the running-work page on a scripted stream and waits for its jobs to draw.
    private func live() async throws -> Live {
        // The tiles read their places over the page's server: none of them is there.
        let scope = TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil))
            return (Data(#"{"error":"Not found"}"#.utf8), response)
        }
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:running-work", apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: "sha256:running-work"))
        let factory = ScriptedScreenSocketFactory(pings: [])
        let screenURL = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                PluginScreenStream.Endpoint(
                    url: screenURL,
                    token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil,
                    tlsServerName: nil, tunnelRoute: .direct
                )
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        let screen = screen(root)
        let window = try show(screen)

        let socket = try await factory.socket(0)
        let frames = { socket.sent.compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } }
        #expect(await waitForMainActorCondition { frames().contains { $0.field("type") == .string("watch") } })
        let watch = try #require(frames().first { $0.field("type") == .string("watch") }?.field("watch"))
        guard case .string(let watchId) = watch else { throw CocoaError(.coderReadCorrupt) }
        let value = try JSONEncoder().encode(JSONValue.object([
            "type": .string("value"), "watch": watch, "value": try Self.runningWork(since: Date()),
        ]))
        socket.yield(String(decoding: value, as: UTF8.self))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).isEmpty }
        return Live(screen: screen, window: window, stream: stream, socket: socket, watchId: watchId, scope: scope)
    }

    /// The confirmation `screen` presents, once it is up; it confirms with `button`.
    private func confirm(_ button: String, on screen: PluginScreenViewController) async throws -> UIAlertController {
        var found: UIAlertController?
        #expect(await waitForMainActorCondition {
            found = screen.presentedViewController as? UIAlertController
            return found?.isBeingPresented == false
        })
        let alert = try #require(found)
        let confirm = try #require(alert.actions.first { $0.title == button })
        #expect(confirm.style == .destructive)
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = unsafeBitCast(try #require(confirm.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        handler(confirm)
        return alert
    }

    @Test("Stop asks first, then sends act for its row and action, with no values of the app's")
    func stopSendsActForItsRow() async throws {
        let live = try await live()
        let screen = live.screen

        try #require(views(UIButton.self, id("running", "job.test.action"), in: screen).first).sendActions(for: .primaryActionTriggered)
        let alert = try await confirm("Stop", on: screen)
        #expect(alert.title == "Stop npm test?" && alert.message == "Its output so far is kept.")

        #expect(await waitForMainActorCondition { !live.acts.isEmpty })
        let act = try #require(live.acts.first)
        let call = try #require(act.field("call"))
        #expect(act == .object([
            "type": .string("act"), "watch": .string(live.watchId), "call": call,
            "action": .string("stop"), "row": .string("job.test"),
        ]))
        guard case .string(let callId) = call else { throw CocoaError(.coderReadCorrupt) }
        // While it runs, the row's button is off.
        await settle(screen)
        #expect(views(UIButton.self, id("running", "job.test.action"), in: screen).first?.isEnabled == false)
        live.socket.yield(#"{"type":"result","call":"\#(callId)","ok":true}"#)
        await settle(screen) { self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).first?.isEnabled == true }
        #expect(views(UIButton.self, id("running", "job.test.action"), in: screen).first?.isEnabled == true)
        await live.end()
    }

    @Test("an item's actions are its trailing swipe, its context menu and its VoiceOver actions, each sending act for its row")
    func itemActionsSwipeAndMenu() async throws {
        let live = try await live()
        let screen = live.screen

        // Stop asks first, so a full swipe does not run it; its symbol and red draw it.
        let swipe = try #require(screen.trailingSwipeActions(for: "job.test"))
        #expect(swipe.actions.map(\.title) == ["Stop"])
        #expect(!swipe.performsFirstActionWithFullSwipe)
        let stop = try #require(swipe.actions.first)
        #expect(stop.image != nil && stop.backgroundColor == SettingsStyle.current.destructive)
        // A row without actions has no swipe, and its button stays its only action.
        #expect(screen.trailingSwipeActions(for: "job.dev") == nil)

        // The context menu offers the same, red.
        let path = try #require(screen.indexPath(for: "job.test"))
        #expect(screen.collectionView(screen.collectionView, contextMenuConfigurationForItemsAt: [path], point: .zero) != nil)
        #expect(screen.rowMenu(for: "job.test")?.children.compactMap { ($0 as? UIAction).map { [$0.title: $0.attributes.contains(.destructive)] } } == [["Stop": true]])
        // VoiceOver reaches it on the row.
        let element = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        #expect(element.accessibilityCustomActions?.map(\.name) == ["Stop"])

        stop.handler(stop, screen.view) { _ in }
        _ = try await confirm("Stop", on: screen)
        #expect(await waitForMainActorCondition { !live.acts.isEmpty })
        let act = try #require(live.acts.first)
        #expect(act.field("action") == .string("stop") && act.field("row") == .string("job.test") && act.field("values") == nil)
        // While it runs, the row offers no action to send again.
        await settle(screen)
        #expect(screen.trailingSwipeActions(for: "job.test") == nil)

        // Remove asks nothing: a full swipe runs it, and it sends at once.
        #expect(await waitForMainActorCondition { screen.presentedViewController == nil }, "Stop's confirmation is gone")
        let remove = try #require(screen.trailingSwipeActions(for: "job.lint"))
        #expect(remove.actions.map(\.title) == ["Remove"] && remove.performsFirstActionWithFullSwipe)
        let removeAction = try #require(remove.actions.first)
        removeAction.handler(removeAction, screen.view) { _ in }
        #expect(await waitForMainActorCondition { live.acts.count == 2 })
        #expect(live.acts.last?.field("action") == .string("remove") && live.acts.last?.field("row") == .string("job.lint"))
        #expect(screen.presentedViewController == nil)
        await live.end()
    }

    @Test("a gone tile opens and drags nothing: a tap asks in a centred alert with Cancel, then sends act for its row")
    func goneTileTapRunsItsAction() async throws {
        let live = try await live()
        let screen = live.screen
        // The test log's place is gone: its tap removes it, after asking.
        func marked(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(var fields):
                if fields["id"] == .string("log"), fields["kind"] == .string("item") {
                    fields["gone"] = .bool(true)
                    fields["action"] = .object([
                        "id": .string("forget"), "title": .string("Remove Pin"), "role": .string("destructive"),
                        "confirm": .object([
                            "title": .string("\u{201C}Test log\u{201D} isn\u{2019}t there anymore"),
                            "button": .string("Remove Pin"),
                        ]),
                    ])
                }
                return .object(fields.mapValues(marked))
            case .array(let items): return .array(items.map(marked))
            default: return value
            }
        }
        let value = try JSONEncoder().encode(JSONValue.object([
            "type": .string("value"), "watch": .string(live.watchId), "value": marked(try Self.runningWork(since: Date())),
        ]))
        live.socket.yield(String(decoding: value, as: UTF8.self))
        await settle(screen) {
            (screen.tileDrawing(of: "log")).map { if case .tile(let tile) = $0 { tile.isDimmed } else { false } } == true
        }
        let path = try #require(screen.indexPath(for: "log"))
        #expect(screen.dragItems(at: path).isEmpty)
        #expect(screen.paneEntry(of: try #require(screen.locate("log")?.row)) == nil)

        screen.select("log")
        let alert = try await confirm("Remove Pin", on: screen)
        #expect(alert.title == "\u{201C}Test log\u{201D} isn\u{2019}t there anymore")
        // An unexpected problem: a centred alert the person can cancel, never a popover over the tile.
        #expect(alert.preferredStyle == .alert)
        #expect(alert.popoverPresentationController?.sourceView == nil)
        #expect(alert.actions.contains { $0.style == .cancel })
        #expect(await waitForMainActorCondition { !live.acts.isEmpty })
        let act = try #require(live.acts.first)
        #expect(act.field("action") == .string("forget") && act.field("row") == .string("log") && act.field("values") == nil)
        await live.end()
    }

    @Test("an item row with only a title is a full 44-point row")
    func titleOnlyItemIsAFullRow() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object(["kind": .string("item"), "id": .string("a"), "title": .string("lint")])]),
            ])]),
        ])))
        await settle(screen)
        let row = try #require(views(UIButton.self, id("main", "a"), in: screen).first)
        let cell = try #require(cell(holding: row, in: screen))
        #expect(cell.frame.height >= 44, "\(cell.frame.height)")
    }

    @Test("in a section where some items have an action, every item's count and percentage stand in one column")
    func countsShareOneColumn() async throws {
        let since = JSONValue.number(Date().timeIntervalSince1970 * 1000 - 65000)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        func job(_ id: String, action: Bool, detail: Bool) -> JSONValue {
            var fields: [String: JSONValue] = [
                "kind": .string("item"), "id": .string(id), "title": .string(id), "since": since, "progress": .number(0.5),
                "status": .object(["text": .string("Running")]),
            ]
            if action { fields["action"] = .object(["id": .string("stop"), "title": .string("Stop")]) }
            if detail { fields["detail"] = .array([.object(["kind": .string("text"), "id": .string("\(id).out"), "text": .string("ok")])]) }
            return .object(fields)
        }
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([job("a", action: true, detail: true), job("b", action: true, detail: false), job("c", action: false, detail: false)]),
            ])]),
        ])))
        await settle(screen) { self.items(in: "main", of: screen).count == 3 }
        screen.collectionView.layoutIfNeeded()
        let edges = try ["a", "b", "c"].map { id in
            let row = try #require(views(UIButton.self, self.id("main", id), in: screen).first)
            let cell = try #require(cell(holding: row, in: screen))
            let count = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenElapsedLabel }.first)
            let percent = try #require(Self.descendants(of: cell).compactMap { $0 as? UILabel }.first { $0.text == "50%" })
            return (count.convert(count.bounds, to: screen.collectionView).maxX, percent.convert(percent.bounds, to: screen.collectionView).maxX)
        }
        for edge in edges.dropFirst() {
            #expect(abs(edge.0 - edges[0].0) < 1, "count \(edge.0) vs \(edges[0].0)")
            #expect(abs(edge.1 - edges[0].1) < 1, "percent \(edge.1) vs \(edges[0].1)")
        }
        #expect(abs(edges[0].0 - edges[0].1) < 1, "count \(edges[0].0) vs percent \(edges[0].1)")
    }

    @Test("running rows keep their count and their buttons in fixed columns, a detail row's too, and a tick moves none")
    func runningColumnsHold() async throws {
        let now = Self.wholeSecond(ago: 0)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        func job(_ id: String, ago: TimeInterval, detail: [JSONValue] = []) -> JSONValue {
            var fields: [String: JSONValue] = [
                "kind": .string("item"), "id": .string(id), "title": .string(id), "symbol": .string("terminal"),
                "since": .number(now.addingTimeInterval(-ago).timeIntervalSince1970 * 1000),
                "status": .object(["text": .string("Running \u{00B7} app \u{00B7} 0.4% \u{00B7} 12 MB \u{00B7} :5173")]),
                "action": .object(["id": .string("stop"), "title": .string("Stop")]),
            ]
            if !detail.isEmpty { fields["detail"] = .array(detail) }
            return .object(fields)
        }
        let step = JSONValue.object([
            "kind": .string("item"), "id": .string("fresh.lint"), "title": .string("lint the changed files"),
            "status": .object(["text": .string("3 warnings")]),
            "action": .object(["id": .string("retry"), "title": .string("Retry")]),
        ])
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("running"), "header": .string("Running"),
                "rows": .array([
                    job("fresh", ago: 7, detail: [step]), job("build", ago: 252), job("hour", ago: 3592), job("server", ago: 3802),
                    job("night", ago: 36202),
                ]),
            ])]),
        ])))
        await settle(screen) { self.items(in: "running", of: screen).count == 5 }
        try #require(views(UIButton.self, id("running", "fresh.detail"), in: screen).first).sendActions(for: .primaryActionTriggered)
        await settle(screen) { !self.views(UIButton.self, self.id("running", "fresh.lint.action"), in: screen).isEmpty }
        screen.tickElapsed(at: now)
        screen.collectionView.layoutIfNeeded()

        /// Each row's count and button frames, and its button's top from its title's, in the list.
        func columns() throws -> [(count: CGRect?, button: CGRect, buttonFromTitle: CGFloat)] {
            try [("fresh", "fresh"), ("build", "build"), ("hour", "hour"), ("server", "server"), ("night", "night"), ("fresh.lint", "lint the changed files")]
                .map { id, title in
                    let button = try #require(views(UIButton.self, self.id("running", "\(id).action"), in: screen).first)
                    let cell = try #require(cell(holding: button, in: screen))
                    let label = try #require(Self.descendants(of: cell).compactMap { $0 as? UILabel }.first { $0.text == title })
                    let count = Self.descendants(of: cell).compactMap { $0 as? PluginScreenElapsedLabel }.first
                    let list = screen.collectionView
                    let frame = button.convert(button.bounds, to: list)
                    return (count.map { $0.convert($0.bounds, to: list) }, frame, frame.minY - label.convert(label.bounds, to: list).minY)
                }
        }
        let before = try columns()
        let counts = before.compactMap(\.count)
        #expect(counts.count == 5)
        for row in before.dropFirst() {
            #expect(abs(row.button.minX - before[0].button.minX) < 0.5, "button \(row.button) vs \(before[0].button)")
            #expect(abs(row.button.width - before[0].button.width) < 0.5, "button \(row.button) vs \(before[0].button)")
            #expect(abs(row.buttonFromTitle - before[0].buttonFromTitle) < 0.5, "\(row.buttonFromTitle) vs \(before[0].buttonFromTitle)")
        }
        for count in counts.dropFirst() {
            #expect(abs(count.maxX - counts[0].maxX) < 0.5 && abs(count.width - counts[0].width) < 0.5, "count \(count) vs \(counts[0])")
        }
        // The detail's chevron stands on the title's line too, beside the button.
        let chevron = try #require(views(UIButton.self, id("running", "fresh.detail"), in: screen).first)
        let chevronFrame = chevron.convert(chevron.bounds, to: screen.collectionView)
        #expect(chevronFrame.minX >= before[0].button.maxX, "chevron \(chevronFrame) vs button \(before[0].button)")
        #expect(chevronFrame.midY > before[0].button.minY && chevronFrame.midY < before[0].button.maxY, "chevron \(chevronFrame)")
        // A glyph high, it still takes a 44 pt tall tap.
        let chevronCell = try #require(cell(holding: chevron, in: screen))
        for offset: CGFloat in [-20, 20] {
            let point = chevron.convert(CGPoint(x: chevron.bounds.midX, y: chevron.bounds.midY + offset), to: chevronCell)
            #expect(chevronCell.hitTest(point, with: nil) === chevron, "\(offset) pt from the chevron's middle")
        }
        let texts = { screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }.compactMap { $0 as? PluginScreenElapsedLabel }.map(\.text) }
        #expect(Set(texts()) == ["0:07", "4:12", "59:52", "1:03:22", "10:03:22"])

        // 0:07 → 1:00 and 59:52 → 1:00:45: the widest times there are, and nothing moves.
        screen.tickElapsed(at: now.addingTimeInterval(53))
        screen.collectionView.layoutIfNeeded()
        #expect(Set(texts()) == ["1:00", "5:05", "1:00:45", "1:04:15", "10:04:15"])
        // Ten hours fits the column whole: nothing cut.
        let long = try #require(
            screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }.compactMap { $0 as? PluginScreenElapsedLabel }
                .first { $0.text == "10:04:15" }
        )
        #expect(long.intrinsicContentSize.width <= long.bounds.width + 0.5, "\(long.intrinsicContentSize) in \(long.bounds)")
        let after = try columns()
        for (old, new) in zip(before, after) {
            #expect(old.count == new.count, "count \(String(describing: old.count)) \u{2192} \(String(describing: new.count))")
            #expect(old.button == new.button, "button \(old.button) \u{2192} \(new.button)")
        }
    }

    @Test("a row that another cell draws under the same id is reloaded, not reconfigured")
    func rowChangesItsCell() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        func page(_ rows: [JSONValue]) -> JSONValue {
            .object(["title": .string("Jobs"), "sections": .array([.object(["id": .string("main"), "rows": .array(rows)])])])
        }
        let text = { (style: String) in
            JSONValue.object(["kind": .string("text"), "id": .string("x"), "text": .string("out"), "style": .string(style)])
        }
        let item = JSONValue.object(["kind": .string("item"), "id": .string("x"), "title": .string("job")])
        let other = JSONValue.object(["kind": .string("item"), "id": .string("y"), "title": .string("other")])
        func drawn() -> UICollectionViewCell? {
            screen.collectionView.layoutIfNeeded()
            return screen.dataSource?.indexPath(for: .item("x")).flatMap(screen.collectionView.cellForItem(at:))
        }
        // An item (a card), then a text row (a plain row), then a footnote alone in its section (a
        // note, a card again), then a footnote beside another row (a plain row), each in place.
        for (rows, card) in [([item], true), ([text("body")], false), ([text("footnote")], true), ([text("footnote"), other], false)] {
            screen.receive(.value(watch: "w", value: page(rows)))
            await settle(screen) {
                screen.dataSource?.snapshot().sectionIdentifiers.contains("main") == true && self.items(in: "main", of: screen).count == rows.count
            }
            let cell = try #require(drawn())
            #expect((cell is SidebarListCell) == card, "\(type(of: cell)) for \(rows)")
        }
    }

    @Test("a known row with a field it cannot read draws its text, with no control to act through")
    func unreadableFieldFailsClosed() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object([
                    "kind": .string("button"), "id": .string("wipe"), "title": .string("Wipe"), "action": .string("wipe"),
                    "role": .string("destructive"), "confirm": .string("Sure?"), "fallback": .string("Wipe (update Oppi)"),
                ])]),
            ])]),
        ])))
        await settle(screen)
        let row = try #require(views(UICollectionViewListCell.self, id("main", "wipe"), in: screen).first)
        #expect(row.accessibilityLabel == "Wipe (update Oppi)")
        #expect(Self.descendants(of: row).compactMap { $0 as? UIControl }.isEmpty)
    }
}

private extension JSONValue {
    func field(_ name: String) -> JSONValue? {
        if case .object(let fields) = self { return fields[name] }
        return nil
    }
}
