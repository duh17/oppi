import QuartzCore
import UIKit

/// The pusher's lap round the Pi mark (`PiPushLayer`), built once.
///
/// The mark stands on a 6 × 6 lattice: its own 4 × 4 cells
/// (`PiAvatarRenderer.blocks`) in the middle and a one-cell ring round
/// it where the pusher walks. Each beat says where the pusher stands and how
/// far each of the mark's three blocks is off its home, in whole cells.
///
/// Going round, the pusher shoves each block one cell into a gap the mark
/// leaves open, waits, and tugs it home: the stem from the left, the leg from
/// below, the top bar from the right. A block only ever moves with the pusher
/// beside it, one cell, into a free cell, so the mark is whole again before
/// the pusher moves on. Beat 0 is the mark whole, the pusher beside its stem:
/// the still frame.
enum PiPushLap {
    /// A lattice cell, or a block's offset from home, in cells.
    struct Cell: Equatable {
        var col: Int8
        var row: Int8

        init(_ col: Int8, _ row: Int8) {
            self.col = col
            self.row = row
        }
    }

    /// Where everything stands on one beat.
    struct Beat: Equatable {
        var pusher: Cell
        var bar = Cell(0, 0)
        var stem = Cell(0, 0)
        var leg = Cell(0, 0)

        /// The offset of block `index`, in `PiAvatarRenderer.blocks` order.
        func offset(_ index: Int) -> Cell {
            switch index {
            case 0: bar
            case 1: stem
            default: leg
            }
        }

        /// Whether every block is at home: the mark whole.
        var isWhole: Bool {
            bar == Cell(0, 0) && stem == Cell(0, 0) && leg == Cell(0, 0)
        }
    }

    static let gridSize = 6
    /// The lattice cell of the mark's top-left corner.
    static let markOrigin = 1
    /// One beat: a step of the walk, or a shove.
    static let beatDuration: TimeInterval = 0.2

    static let beats: [Beat] = {
        var beat = Beat(pusher: Cell(0, 3))
        var beats: [Beat] = []
        func rest(_ count: Int) {
            for _ in 0..<count { beats.append(beat) }
        }
        func walk(_ cells: [Cell]) {
            for cell in cells {
                beat.pusher = cell
                beats.append(beat)
            }
        }
        /// The pusher steps one cell and the block it touches goes with it: a
        /// shove when the block is ahead of it, a tug when it is behind.
        func move(_ block: WritableKeyPath<Beat, Cell>, _ col: Int8, _ row: Int8) {
            beat.pusher.col += col
            beat.pusher.row += row
            beat[keyPath: block].col += col
            beat[keyPath: block].row += row
            beats.append(beat)
        }

        rest(2)
        move(\.stem, 1, 0)
        rest(2)
        move(\.stem, -1, 0)
        rest(1)
        walk([Cell(0, 4), Cell(0, 5), Cell(1, 5), Cell(2, 5), Cell(3, 5), Cell(4, 5)])
        move(\.leg, 0, -1)
        rest(2)
        move(\.leg, 0, 1)
        rest(1)
        walk([Cell(5, 5), Cell(5, 4), Cell(5, 3), Cell(5, 2), Cell(5, 1), Cell(4, 1)])
        move(\.bar, -1, 0)
        rest(2)
        move(\.bar, 1, 0)
        rest(1)
        // Back over the top and down to beat 0.
        walk([Cell(4, 0), Cell(3, 0), Cell(2, 0), Cell(1, 0), Cell(0, 0), Cell(0, 1), Cell(0, 2)])
        return beats
    }()
}

/// Draws one frame of `PiPushLap` on a bare CALayer: the mark's three blocks
/// in their colors and the pusher as a dot. In one color, the whole mark is
/// filled as one shape while every block is at home, as
/// `PiAvatarRenderer.render` does, so shared edges leave no seam.
///
///
/// This layer does not own timing: `PiPushUIView` calls `advance()` on a
/// Timer and then `setNeedsDisplay()`, as `GameOfLifeUIView` drives
/// `GameOfLifeLayer`. Each beat plays over `framesPerBeat` frames, eased, so
/// a step glides instead of jumping. Drawing a frame allocates nothing.
final class PiPushLayer: CALayer {
    static let framesPerBeat = 4
    static let frameCount = PiPushLap.beats.count * framesPerBeat
    /// The pusher's diameter, as a share of a cell.
    private static let pusherFraction: CGFloat = 0.7

    /// The blocks' fills, in `PiAvatarRenderer.blocks` order.
    var blockColors: [CGColor] = Array(repeating: UIColor.label.cgColor, count: 3)
    /// Set when every block has the same fill (Monochrome): the whole mark is
    /// then one shape while it stands whole.
    var isOneColor = false
    var pusherColor: CGColor = UIColor.label.cgColor
    /// The blocks at home, in this layer's points. The view sets them on layout.
    var blockPaths: [CGPath] = []
    /// The blocks at home joined into one path, in this layer's points.
    var markPath: CGPath = CGMutablePath()

    /// The frame drawn next, 0 ..< `frameCount`.
    private(set) var frameIndex = 0

    override init() {
        super.init()
        isOpaque = false
        needsDisplayOnBoundsChange = true
    }

    override init(layer: Any) {
        if let other = layer as? PiPushLayer {
            blockColors = other.blockColors
            isOneColor = other.isOneColor
            pusherColor = other.pusherColor
            blockPaths = other.blockPaths
            markPath = other.markPath
            frameIndex = other.frameIndex
        }
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not supported") }

    func advance() {
        frameIndex = (frameIndex + 1) % Self.frameCount
    }

    /// Back to beat 0: the mark whole.
    func rewind() {
        frameIndex = 0
    }

    override func draw(in ctx: CGContext) {
        let pitch = bounds.width / CGFloat(PiPushLap.gridSize)
        guard pitch > 0 else { return }
        let beats = PiPushLap.beats
        let beat = frameIndex / Self.framesPerBeat
        let from = beats[beat]
        let to = beats[(beat + 1) % beats.count]
        let progress = CGFloat(frameIndex % Self.framesPerBeat) / CGFloat(Self.framesPerBeat)
        let eased = progress * progress * (3 - 2 * progress)

        if isOneColor, from.isWhole, to.isWhole, let color = blockColors.first {
            ctx.addPath(markPath)
            ctx.setFillColor(color)
            ctx.fillPath()
        } else {
            drawBlocks(in: ctx, from: from, to: to, eased: eased, pitch: pitch)
        }

        let pusher = Self.mix(from.pusher, to.pusher, eased)
        let side = pitch * Self.pusherFraction
        ctx.setFillColor(pusherColor)
        ctx.fillEllipse(in: CGRect(
            x: (pusher.x + 0.5) * pitch - side / 2,
            y: (pusher.y + 0.5) * pitch - side / 2,
            width: side,
            height: side
        ))
    }

    private func drawBlocks(in ctx: CGContext, from: PiPushLap.Beat, to: PiPushLap.Beat, eased: CGFloat, pitch: CGFloat) {
        for (index, (path, color)) in zip(blockPaths, blockColors).enumerated() {
            let offset = Self.mix(from.offset(index), to.offset(index), eased)
            ctx.saveGState()
            ctx.translateBy(x: offset.x * pitch, y: offset.y * pitch)
            ctx.addPath(path)
            ctx.setFillColor(color)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    private static func mix(_ a: PiPushLap.Cell, _ b: PiPushLap.Cell, _ t: CGFloat) -> CGPoint {
        CGPoint(
            x: CGFloat(a.col) + CGFloat(b.col - a.col) * t,
            y: CGFloat(a.row) + CGFloat(b.row - a.row) * t
        )
    }
}
