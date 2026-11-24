import Testing
import UIKit
@testable import Oppi

/// What a session list animates.
///
/// A list applies a snapshot on every streaming event: a working session's
/// cost, tokens, and time change, and nothing on screen moves. Animating that
/// pass draws the row inside an animated update, where a reconfigured row can
/// keep the height its cell had and squeeze its title into the neighbour above
/// (`SessionRowView.arrangeDetailRows` has the same failure for a row
/// configured twice inside one animation). Only a pass that moves rows —
/// inserts, removes, or lists one elsewhere — animates.
@MainActor
@Suite("Session list updates animate only when rows move")
struct SessionListAnimationTests {
    private func snapshot(_ sections: [(String, [String])]) -> NSDiffableDataSourceSnapshot<String, String> {
        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        snapshot.appendSections(sections.map(\.0))
        for (section, items) in sections {
            snapshot.appendItems(items, toSection: section)
        }
        return snapshot
    }

    /// Rows that only changed their values stay where they are, and the pass is
    /// applied without animation.
    @Test func rowsThatOnlyChangedTheirValuesDoNotAnimate() {
        let applied = snapshot([("working", ["worker-a", "worker-b", "worker-c"])])
        var next = applied
        next.reconfigureItems(["worker-a", "worker-b", "worker-c"])
        #expect(!SessionListSnapshotStructure.movesRows(from: applied, to: next))
    }

    /// Two rows trading places is a move, and animates.
    @Test func reorderedRowsAnimate() {
        let applied = snapshot([("working", ["worker-a", "worker-b"])])
        #expect(SessionListSnapshotStructure.movesRows(from: applied, to: snapshot([("working", ["worker-b", "worker-a"])])))
    }

    /// A row that changes section animates, such as Working to Your Turn.
    @Test func aRowChangingSectionAnimates() {
        let applied = snapshot([("yourTurn", []), ("working", ["worker-a", "worker-b"])])
        let next = snapshot([("yourTurn", ["worker-b"]), ("working", ["worker-a"])])
        #expect(SessionListSnapshotStructure.movesRows(from: applied, to: next))
    }

    /// An inserted or removed row animates, and so does a new section: its header
    /// has to draw.
    @Test func insertingRemovingOrAddingASectionAnimates() {
        let applied = snapshot([("working", ["worker-a"])])
        #expect(SessionListSnapshotStructure.movesRows(from: applied, to: snapshot([("working", ["worker-a", "worker-b"])])))
        #expect(SessionListSnapshotStructure.movesRows(from: snapshot([("working", ["worker-a", "worker-b"])]), to: applied))
        #expect(SessionListSnapshotStructure.movesRows(
            from: applied, to: snapshot([("working", ["worker-a"]), ("stopped", ["worker-old"])])
        ))
    }
}
