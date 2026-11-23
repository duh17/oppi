import Foundation
import Testing
import UIKit
@testable import Oppi

/// A row can change kind under its ID: a system note that becomes a
/// compaction marker, a custom card that gains terminal output. A row keeps the
/// registration of its kind at first dequeue while it stays in the snapshot, so
/// UIKit can reconfigure an existing or kept cell in place as its new kind
/// without throwing
/// "Attempted to dequeue a cell for a different registration ... when
/// reconfiguring an item".
@Suite("TimelineRowKindChange")
@MainActor
struct TimelineRowKindChangeTests {
    private let timestamp = Date(timeIntervalSince1970: 0)

    @Test(arguments: [false, true])
    func aRowThatChangesKindRedrawsAsItsNewKind(isBusy: Bool) {
        let harness = makeWindowedTimelineHarness(sessionId: "row-kind-change")
        let user = ChatItem.userMessage(id: "user-1", text: "Compact, please", timestamp: timestamp)

        harness.applyItems([user, .systemEvent(id: "event-1", message: "Model changed")], isBusy: isBusy)
        #expect(contentConfiguration(of: "event-1", in: harness) is SystemTimelineRowConfiguration)

        harness.applyItems([user, .systemEvent(id: "event-1", message: "Compacting context...")], isBusy: isBusy)
        #expect(contentConfiguration(of: "event-1", in: harness) is CompactionTimelineRowConfiguration)

        harness.applyItems([user, .systemEvent(id: "event-1", message: "Model changed again")], isBusy: isBusy)
        #expect(contentConfiguration(of: "event-1", in: harness) is SystemTimelineRowConfiguration)
    }

    /// UIKit keeps the cells of rows that just scrolled off screen and puts
    /// them back without the data source when the rows return. A kept cell
    /// with a pending redraw is reconfigured on its way back through the cell
    /// provider, which threw when the row's kind had changed meanwhile in an
    /// apply that did not count the row as changed: during streaming that
    /// apply compares only rows expected to change, and a card that gains
    /// terminal output is not one. Without the pending redraw the kept cell
    /// came back drawn as the old kind.
    ///
    /// It needs a scene window (UIKit keeps no cells for a sceneless one) and
    /// a plain collection view (the anchored one holds its reading position
    /// against programmatic scrolling).
    @Test(arguments: [true, false])
    func aRowThatChangesKindOffScreenComesBackAsItsNewKind(pendingRedraw: Bool) {
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        let harness = makeWindowedTimelineHarness(
            sessionId: "row-kind-change-offscreen",
            useAnchoredCollectionView: false,
            window: window
        )
        let collectionView = harness.collectionView
        func items(cardTitle: String = "Card", terminal: Bool = false, reply: String = "Working") -> [ChatItem] {
            var card = TraceEventPresentation(kind: "custom", title: cardTitle, subtitle: nil,
                status: "completed", body: "producer command", fields: nil, accent: "success")
            if terminal {
                card.output = .init(kind: "terminal", entryId: "1", command: "producer command", truncated: nil)
            }
            return [.customEvent(id: "card", message: "Card", presentation: card)]
                + (1..<40).map { .userMessage(id: "user-\($0)", text: "Message \($0)", timestamp: timestamp) }
                + [.assistantMessage(id: "reply", text: reply, timestamp: timestamp)]
        }
        func scroll(by step: CGFloat) {
            for _ in 0..<14 {
                let y = max(0, collectionView.contentOffset.y + step)
                collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let cardIndex = IndexPath(item: 0, section: 0)

        harness.applyItems(items(), isBusy: false)
        collectionView.setContentOffset(.zero, animated: false)
        collectionView.layoutIfNeeded()
        #expect(contentConfiguration(of: "card", in: harness) is CustomTimelineRowConfiguration)
        scroll(by: 14)
        #expect(!collectionView.indexPathsForVisibleItems.contains(cardIndex))

        if pendingRedraw {
            harness.applyItems(items(cardTitle: "Card, renamed"), isBusy: false)
        }
        harness.applyItems(
            items(cardTitle: pendingRedraw ? "Card, renamed" : "Card", terminal: true, reply: "Working on it"),
            isBusy: true,
            streamingID: "reply"
        )
        // The reconfigure is owed once: the off-screen row has no cell now,
        // and a later apply must not reconfigure it again.
        #expect(harness.coordinator.cellKindChangedIDs().isEmpty)
        scroll(by: -14)

        #expect(collectionView.indexPathsForVisibleItems.contains(cardIndex))
        #expect(contentConfiguration(of: "card", in: harness) is CollapsedToolTimelineRowConfiguration)
    }

    /// A row whose kept cell owes a redraw leaves the snapshot and comes back
    /// as another kind. UIKit can still reconfigure the kept cell while it
    /// applies the removal, through the registration that made it, so the row
    /// must keep that registration until the apply that removes it returns.
    @Test
    func aRowThatLeavesWithAKeptCellComesBackAsItsNewKind() {
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        let harness = makeWindowedTimelineHarness(
            sessionId: "row-kind-change-leaves",
            useAnchoredCollectionView: false,
            window: window
        )
        let collectionView = harness.collectionView
        func items(card cardTitle: String?, terminal: Bool = false) -> [ChatItem] {
            var rows: [ChatItem] = []
            if let cardTitle {
                var card = TraceEventPresentation(kind: "custom", title: cardTitle, subtitle: nil,
                    status: "completed", body: "producer command", fields: nil, accent: "success")
                if terminal {
                    card.output = .init(kind: "terminal", entryId: "1", command: "producer command", truncated: nil)
                }
                rows.append(.customEvent(id: "card", message: "Card", presentation: card))
            }
            return rows
                + (1..<40).map { .userMessage(id: "user-\($0)", text: "Message \($0)", timestamp: timestamp) }
                + [.assistantMessage(id: "reply", text: "Working", timestamp: timestamp)]
        }

        harness.applyItems(items(card: "Card"), isBusy: false)
        collectionView.setContentOffset(.zero, animated: false)
        collectionView.layoutIfNeeded()
        #expect(contentConfiguration(of: "card", in: harness) is CustomTimelineRowConfiguration)
        // Scroll the card off screen; UIKit keeps its cell.
        for _ in 0..<14 {
            collectionView.setContentOffset(CGPoint(x: 0, y: collectionView.contentOffset.y + 14), animated: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        #expect(!collectionView.indexPathsForVisibleItems.contains(IndexPath(item: 0, section: 0)))

        // The card owes a redraw, comes back into view without a run-loop turn,
        // leaves the snapshot, and returns as the terminal kind.
        harness.applyItems(items(card: "Card, renamed"), isBusy: false)
        collectionView.setContentOffset(.zero, animated: false)
        harness.applyItems(items(card: nil), isBusy: false)
        harness.applyItems(items(card: "Card, renamed", terminal: true), isBusy: false)
        collectionView.setContentOffset(.zero, animated: false)
        collectionView.layoutIfNeeded()

        #expect(contentConfiguration(of: "card", in: harness) is CollapsedToolTimelineRowConfiguration)
    }

    /// Proves the reconfiguration invariant directly: reconfiguring an existing
    /// cell whose row changed kind in `currentItemByID` (without a snapshot
    /// reload) must redraw it as the new kind instead of throwing "Attempted
    /// to dequeue a cell for a different registration". This tests the dequeue
    /// invariant rather than replaying UIKit's idle-time prefetch path
    /// (`_updatePrefetchItemIfNeeded` → `_reconfigureCell`), which hits the
    /// same cell-provider dequeue in production.
    @Test
    func aKeptCellTakesItsRowsNewKind() {
        let harness = makeWindowedTimelineHarness(
            sessionId: "row-kind-change-kept-cell",
            useAnchoredCollectionView: false
        )
        defer { hideTestWindow(harness.window) }
        let user = ChatItem.userMessage(id: "user-1", text: "Run the producer", timestamp: timestamp)

        harness.applyItems([user, .systemEvent(id: "event-1", message: "Model changed")], isBusy: false)
        #expect(contentConfiguration(of: "event-1", in: harness) is SystemTimelineRowConfiguration)

        // The card gains terminal output, which moves the row to the tool kind
        // under the same ID while the existing cell is still held. Choosing the
        // registration from the row's current kind made the reconfigure below
        // dequeue through the tool registration for a cell created by the
        // system registration, which threw.
        var card = TraceEventPresentation(
            kind: "custom",
            title: "Card",
            subtitle: nil,
            status: "completed",
            body: "producer command",
            fields: nil,
            accent: "success"
        )
        card.output = .init(kind: "terminal", entryId: "1", command: "producer command", truncated: nil)
        harness.coordinator.currentItemByID["event-1"] = .customEvent(
            id: "event-1",
            message: "Model changed",
            presentation: card
        )

        guard let dataSource = harness.coordinator.dataSource else {
            Issue.record("timeline has no data source")
            return
        }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(["event-1"])
        dataSource.apply(snapshot, animatingDifferences: false)
        harness.collectionView.layoutIfNeeded()

        #expect(contentConfiguration(of: "event-1", in: harness) is CollapsedToolTimelineRowConfiguration)
    }

    /// An assistant row reused from another kind (or freshly allocated) creates a new `AssistantTimelineRowContentView`
    /// with zero bounds. Its first `preferredLayoutAttributesFitting` must
    /// measure at the target column width rather than falling back to 320 pt,
    /// otherwise the layout caches the wider-wrapped height and shifts the
    /// viewport when the cell settles after layout.
    @Test
    func aFreshAssistantRowMeasuresAtTargetWidthOnFirstFit() {
        let cell = SafeSizingCell(frame: CGRect(x: 0, y: 0, width: 358, height: 100))
        cell.contentConfiguration = AssistantTimelineRowConfiguration(
            text: String(repeating: "Long line 7 with content. ", count: 8),
            isStreaming: false,
            canFork: false,
            onFork: nil
        )

        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        attributes.frame = CGRect(x: 0, y: 0, width: 358, height: 100)
        let firstHeight = cell.preferredLayoutAttributesFitting(attributes).size.height

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 358, height: 800))
        defer { hideTestWindow(window) }
        cell.frame = CGRect(x: 0, y: 0, width: 358, height: firstHeight)
        window.addSubview(cell)
        window.layoutIfNeeded()

        attributes.frame = CGRect(x: 0, y: 0, width: 358, height: firstHeight)
        let settledHeight = cell.preferredLayoutAttributesFitting(attributes).size.height

        #expect(
            abs(firstHeight - settledHeight) <= 1.0,
            "first fit measured \(firstHeight)pt, settled height is \(settledHeight)pt"
        )
    }

    private func contentConfiguration(of itemID: String, in harness: WindowedTimelineHarness) -> (any UIContentConfiguration)? {
        guard let index = harness.coordinator.currentIDs.firstIndex(of: itemID),
              let cell = harness.collectionView.cellForItem(at: IndexPath(item: index, section: 0))
        else { return nil }
        return cell.contentConfiguration
    }
}
