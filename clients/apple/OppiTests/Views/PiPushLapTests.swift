import CoreGraphics
import Testing
@testable import Oppi

/// The pushed Pi mark's lap (`PiPushLap`) plays like a tiny Sokoban, so the mark
/// never reads as broken: nothing overlaps or leaves the lattice, a block only
/// moves when the pusher beside it shoves or tugs it one cell, and the lap starts
/// (the Reduce Motion still frame) with the mark whole.
@Suite("Pi push lap")
@MainActor
struct PiPushLapTests {
    private typealias Cell = PiPushLap.Cell

    /// The lattice cells each block covers at home, read from the mark's own geometry.
    private func homeCells() -> [[Cell]] {
        PiAvatarRenderer.blocks.map(\.pathInCells).map { path in
            (0..<4).flatMap { row in
                (0..<4).compactMap { col in
                    path.contains(CGPoint(x: Double(col) + 0.5, y: Double(row) + 0.5))
                        ? Cell(Int8(col + PiPushLap.markOrigin), Int8(row + PiPushLap.markOrigin))
                        : nil
                }
            }
        }
    }

    private func cells(of block: [Cell], at offset: Cell) -> [Cell] {
        block.map { Cell($0.col + offset.col, $0.row + offset.row) }
    }

    @Test func nothingOverlapsOrLeavesTheLattice() throws {
        let home = homeCells()
        try #require(home.map(\.count) == [4, 4, 2], "the bar, stem, and leg cover 4, 4, and 2 cells")
        let size = Int8(PiPushLap.gridSize)
        for (index, beat) in PiPushLap.beats.enumerated() {
            let occupied = home.indices.flatMap { cells(of: home[$0], at: beat.offset($0)) } + [beat.pusher]
            #expect(Set(occupied.map { [$0.col, $0.row] }).count == occupied.count, "beat \(index) overlaps")
            #expect(occupied.allSatisfy { (0..<size).contains($0.col) && (0..<size).contains($0.row) }, "beat \(index) leaves the lattice")
        }
    }

    @Test func blocksMoveOnlyWithThePusherBesideThem() throws {
        let home = homeCells()
        let beats = PiPushLap.beats
        try #require(home.indices.allSatisfy { beats[0].offset($0) == Cell(0, 0) }, "beat 0 is the mark whole")
        for index in beats.indices {
            let from = beats[index]
            let to = beats[(index + 1) % beats.count]
            let step = Cell(to.pusher.col - from.pusher.col, to.pusher.row - from.pusher.row)
            #expect(abs(Int(step.col)) + abs(Int(step.row)) <= 1, "beat \(index): the pusher steps at most one cell")
            for block in home.indices where to.offset(block) != from.offset(block) {
                let moved = Cell(to.offset(block).col - from.offset(block).col, to.offset(block).row - from.offset(block).row)
                #expect(moved == step && step != Cell(0, 0), "beat \(index): block \(block) moves only with the pusher")
                let before = cells(of: home[block], at: from.offset(block))
                let ahead = Cell(from.pusher.col + step.col, from.pusher.row + step.row)
                let behind = Cell(from.pusher.col - step.col, from.pusher.row - step.row)
                #expect(before.contains(ahead) || before.contains(behind), "beat \(index): block \(block) is shoved or tugged, not moved from afar")
            }
        }
    }
}
