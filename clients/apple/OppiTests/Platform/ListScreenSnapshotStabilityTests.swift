import Testing
import UIKit
@testable import Oppi

/// The list kit's snapshot and sizing under churn, proven once for every list page: a page whose
/// sections and rows are inserted, deleted, moved, reloaded and grown in any order is always
/// shown as it says, a page that lists an id twice shows it once where it is first, and a row or
/// header whose measure wanders within a device pixel settles, so measuring it again changes nothing.
@Suite("List screen snapshot stability", .serialized)
@MainActor
struct ListScreenSnapshotStabilityTests {
    @Test("Random inserts, deletes, moves, reloads and growing rows always show the page's order", arguments: [UInt64(1), 2, 3, 4])
    func randomChurnShowsThePagesOrder(seed: UInt64) throws {
        let page = ChurnPage()
        let window = try show(page)
        defer { hide(window) }
        var churn = Churn(seed: seed)
        for step in 0..<150 {
            for _ in 0..<churn.int(1...4) { churn.mutate(page) }
            settle(page)
            let expected = page.model.flatMap(\.items)
            try #require(
                page.shownItems == expected,
                "seed \(seed) step \(step): shows \(page.shownItems), page has \(expected)"
            )
            try #require(
                page.dataSource?.snapshot().sectionIdentifiers == page.model.map(\.id),
                "seed \(seed) step \(step): sections"
            )
        }
    }

    @Test("A section or row the page lists twice shows once, where it is first")
    func duplicateIdsShowTheirFirst() throws {
        let page = ChurnPage()
        page.raw = [
            ListSection(1, header: "One", items: [1, 2, 1]),
            ListSection(2, header: "Two", items: [2, 3]),
            ListSection(1, header: "One again", items: [4]),
        ]
        let window = try show(page)
        defer { hide(window) }
        settle(page)
        #expect(page.dataSource?.snapshot().sectionIdentifiers == [1, 2])
        #expect(page.items(in: 1) == [1, 2])
        #expect(page.items(in: 2) == [3])
        #expect(Self.header(in: page, section: 0) == "One", "the first section's heading, not the repeat's")

        // The same again on a list that already shows rows: an update, not a first apply.
        page.raw = [
            ListSection(2, header: "Two", items: [3, 3, 5]),
            ListSection(2, header: "Two again", items: [6]),
            ListSection(1, header: "One", items: [5, 1]),
        ]
        settle(page)
        #expect(page.dataSource?.snapshot().sectionIdentifiers == [2, 1])
        #expect(page.items(in: 2) == [3, 5])
        #expect(page.items(in: 1) == [1])
    }

    @Test("A header measured one pixel shorter keeps its height; one pixel taller takes it")
    func headerKeepsItsHeightOnAOnePixelWobble() throws {
        let page = ChurnPage()
        page.model = [.init(id: 1, items: [1])]
        let window = try show(page)
        defer { hide(window) }
        settle(page)
        let scale = page.collectionView.traitCollection.displayScale
        try #require(scale > 1, "no display scale: \(scale)")
        let layout = page.collectionView.collectionViewLayout
        let original = try #require(layout.layoutAttributesForSupplementaryView(
            ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0)
        ))
        func measured(_ change: CGFloat) throws -> (height: CGFloat, invalidates: Bool) {
            let preferred = try #require(original.copy() as? UICollectionViewLayoutAttributes)
            preferred.size.height = original.size.height + change
            let invalidates = layout.shouldInvalidateLayout(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
            return (preferred.size.height, invalidates)
        }
        let shorter = try measured(-1 / scale)
        #expect(shorter.height == original.size.height && !shorter.invalidates, "one pixel shorter: \(shorter)")
        let taller = try measured(1 / scale)
        #expect(taller.height == original.size.height + 1 / scale && taller.invalidates, "one pixel taller: \(taller)")
        let muchShorter = try measured(-4)
        #expect(muchShorter.height == original.size.height - 4 && muchShorter.invalidates, "4 pt shorter: \(muchShorter)")
    }

    @Test("A row measured again gives the size it has, even when its measure wanders within a pixel")
    func measuringTwiceGivesTheSameSize() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let scale = scene.traitCollection.displayScale
        try #require(scale > 1, "no display scale: \(scale)")
        let page = ChurnPage()
        page.model = [.init(id: 1, items: [1])]
        // A row whose measure moves a fifth of a pixel across the half-pixel line as its frame
        // changes, as text a hair from a pixel line can: UIKit rounds a measure to the nearest pixel,
        // so it comes out a pixel over 50 at 50, then 50 at a pixel over.
        page.fitted = { height in height == 50 ? 50 + 0.6 / scale : 50 + 0.4 / scale }
        let window = try show(page)
        defer { hide(window) }
        settle(page)
        let list = page.collectionView
        let path = try #require(page.indexPath(for: 1))
        let cell = try #require(list.cellForItem(at: path))
        let current = try #require(list.collectionViewLayout.layoutAttributesForItem(at: path))
        // As the list measures a shown row: the cell's measure, on the nearest pixel, to the layout.
        func measure(_ attributes: UICollectionViewLayoutAttributes) throws -> (size: CGSize, invalidates: Bool) {
            let input = try #require(attributes.copy() as? UICollectionViewLayoutAttributes)
            let preferred = cell.preferredLayoutAttributesFitting(input)
            preferred.size.height = (preferred.size.height * scale).rounded() / scale
            let invalidates = list.collectionViewLayout.shouldInvalidateLayout(
                forPreferredLayoutAttributes: preferred, withOriginalAttributes: attributes
            )
            return (preferred.size, invalidates)
        }
        let first = try measure(current)
        let again = try #require(current.copy() as? UICollectionViewLayoutAttributes)
        again.size = first.size
        let second = try measure(again)
        #expect(first.size == current.size, "measured \(first.size), laid out \(current.size)")
        #expect(second.size == first.size, "measured \(first.size), then \(second.size)")
        #expect(!first.invalidates && !second.invalidates, "a measure that changed nothing asked for a new layout")
    }

    // MARK: - Helpers

    private func show(_ page: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        page.view.layoutIfNeeded()
        return window
    }

    private func hide(_ window: UIWindow) {
        hideTestWindow(window)
        window.rootViewController = nil
    }

    /// One update as the app runs it: the pass builds the rows, the layout after it applies them.
    private func settle(_ page: ChurnPage) {
        page.setNeedsUpdateProperties()
        page.updatePropertiesIfNeeded()
        page.view.layoutIfNeeded()
    }

    private static func header(in page: ChurnPage, section: Int) -> String? {
        let view = page.collectionView.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)
        ) as? UICollectionViewListCell
        return (view?.contentConfiguration as? UIListContentConfiguration)?.text
    }
}

/// Seeded changes to a `ChurnPage`: sections and rows inserted, deleted and moved, rows that grow
/// a line or shrink, rows drawn by the other cell class (a reload), and folds that come and go (a
/// section reload).
@MainActor
private struct Churn {
    private var random: SeededRandomNumberGenerator
    private var nextID = 1

    init(seed: UInt64) {
        random = SeededRandomNumberGenerator(seed: seed)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }

    private mutating func newID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private mutating func anyItem(_ page: ChurnPage) -> (section: Int, index: Int)? {
        let filled = page.model.indices.filter { !page.model[$0].items.isEmpty }
        guard let section = filled.randomElement(using: &random) else { return nil }
        return (section, int(0...page.model[section].items.count - 1))
    }

    mutating func mutate(_ page: ChurnPage) {
        if page.model.isEmpty {
            page.model.append(.init(id: newID(), items: []))
            return
        }
        let section = int(0...page.model.count - 1)
        switch int(0...9) {
        case 0:
            page.model.insert(.init(id: newID(), items: (0..<int(0...3)).map { _ in newID() }), at: int(0...page.model.count))
        case 1:
            if page.model.count > 1 { page.model.remove(at: section) }
        case 2:
            let moved = page.model.remove(at: section)
            page.model.insert(moved, at: int(0...page.model.count))
        case 3:
            page.model[section].items.insert(newID(), at: int(0...page.model[section].items.count))
        case 4:
            if let at = anyItem(page) { page.model[at.section].items.remove(at: at.index) }
        case 5:
            if let at = anyItem(page) {
                let item = page.model[at.section].items.remove(at: at.index)
                let to = int(0...page.model.count - 1)
                page.model[to].items.insert(item, at: int(0...page.model[to].items.count))
            }
        case 6, 7:
            if let at = anyItem(page) {
                let item = page.model[at.section].items[at.index]
                page.lines[item] = max(0, (page.lines[item] ?? 0) + int(-1...4))
            }
        case 8:
            if let at = anyItem(page) {
                let item = page.model[at.section].items[at.index]
                page.kinds[item] = 1 - (page.kinds[item] ?? 0)
            }
        default:
            page.model[section].folds.toggle()
        }
    }
}

/// A list page whose sections and rows the test sets: rows of text that grow a line at a time, in
/// one of two cell classes, under headings that fold or not.
private final class ChurnPage: ListScreenController<Int, Int> {
    struct Model {
        var id: Int
        var items: [Int]
        var folds = false
    }

    var model: [Model] = []
    /// The sections as given, repeats and all; nil draws `model`.
    var raw: [ListSection<Int, Int>]?
    /// Extra lines under each row's title.
    var lines: [Int: Int] = [:]
    /// Which cell class draws a row: 0 the plain one, 1 the other.
    var kinds: [Int: Int] = [:]
    /// The height a row says it needs, from the height it has; nil leaves it to its content.
    var fitted: ((CGFloat) -> CGFloat)?

    init() {
        super.init(title: "Churn", listIdentifier: "test.churn.list", headers: true, footers: true)
    }

    override func sections() -> [ListSection<Int, Int>] {
        raw ?? model.map { section in
            ListSection(
                section.id,
                header: "Section \(section.id)",
                footer: section.id.isMultiple(of: 3) ? "Footer of section \(section.id)" : nil,
                items: section.items,
                fold: section.folds ? ListFold(isFolded: false, identifier: "test.churn.fold.\(section.id)", toggle: {}) : nil
            )
        }
    }

    override func inputs(of item: Int) -> AnyHashable { AnyHashable([lines[item] ?? 0, kinds[item] ?? 0]) }

    override func cellKind(of item: Int) -> AnyHashable { AnyHashable(kinds[item] ?? 0) }

    private lazy var plainRow = UICollectionView.CellRegistration<FittedCell, Int> { [weak self] cell, _, item in
        self?.fill(cell, item: item)
    }

    private lazy var otherRow = UICollectionView.CellRegistration<OtherCell, Int> { [weak self] cell, _, item in
        self?.fill(cell, item: item)
    }

    override func prepareRegistrations() { _ = (plainRow, otherRow) }

    override func dequeue(_ item: Int, at indexPath: IndexPath) -> UICollectionViewCell {
        (kinds[item] ?? 0) == 0
            ? collectionView.dequeueConfiguredReusableCell(using: plainRow, for: indexPath, item: item)
            : collectionView.dequeueConfiguredReusableCell(using: otherRow, for: indexPath, item: item)
    }

    private func fill(_ cell: FittedCell, item: Int) {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = "Row \(item)"
        content.secondaryText = Array(repeating: "a line of the row's output", count: lines[item] ?? 0).joined(separator: "\n")
        cell.contentConfiguration = content
        cell.fitted = fitted
    }

    class FittedCell: UICollectionViewListCell {
        var fitted: ((CGFloat) -> CGFloat)?

        override func preferredLayoutAttributesFitting(
            _ layoutAttributes: UICollectionViewLayoutAttributes
        ) -> UICollectionViewLayoutAttributes {
            guard let fitted else { return super.preferredLayoutAttributesFitting(layoutAttributes) }
            layoutAttributes.size.height = fitted(layoutAttributes.size.height)
            return layoutAttributes
        }
    }

    final class OtherCell: FittedCell {}
}
