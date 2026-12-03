import UIKit

/// The working spinner's Pi mark being pushed around: a dot in the model's
/// color walks round the mark and shoves its blocks out of place and back
/// (`PiPushLap`). The blocks take the mark's brand colors, or the theme's
/// foreground when the Pi icon is set to Monochrome, like the mark at the top
/// of a chat (`PiAvatarRenderer`).
///
/// Lifecycle mirrors `GameOfLifeUIView`: a repeating Timer advances a
/// `PiPushLayer` while the view is in a window, shown, and not frozen. When it
/// stops, the mark goes back to whole, so a frozen spinner (Reduce Motion)
/// holds the whole mark with the dot beside it.
final class PiPushUIView: UIView {
    /// Tick interval in seconds: 20 frames a second.
    static let tickInterval: TimeInterval = PiPushLap.beatDuration / TimeInterval(PiPushLayer.framesPerBeat)

    private let piLayer = PiPushLayer()
    nonisolated(unsafe) private var timer: Timer?

    init() {
        super.init(frame: .zero)
        layer.addSublayer(piLayer)
        isOpaque = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        timer?.invalidate()
        timer = nil
    }

    /// Colors for `tint` (the model's color, for the dot) over `palette`.
    func apply(tint: UIColor, palette: ThemePalette) {
        let monochrome = AppPreferences.Appearance.piIconStyle == .monochrome
        let fg = palette.ui.fg.resolvedColor(with: traitCollection).cgColor
        piLayer.blockColors = PiAvatarRenderer.blocks.map { monochrome ? fg : $0.color.cgColor }
        piLayer.isOneColor = monochrome
        piLayer.pusherColor = tint.resolvedColor(with: traitCollection).cgColor
        piLayer.setNeedsDisplay()
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if piLayer.frame != bounds {
            piLayer.frame = bounds
            let pitch = bounds.width / CGFloat(PiPushLap.gridSize)
            let origin = CGFloat(PiPushLap.markOrigin)
            let toPoints = CGAffineTransform(scaleX: pitch, y: pitch).translatedBy(x: origin, y: origin)
            let mark = CGMutablePath()
            piLayer.blockPaths = PiAvatarRenderer.blocks.map { block in
                let path = CGMutablePath()
                path.addPath(block.pathInCells, transform: toPoints)
                mark.addPath(path)
                return path
            }
            piLayer.markPath = mark
        }
        piLayer.contentsScale = traitCollection.displayScale
        CATransaction.commit()
    }

    // MARK: - Window Lifecycle

    override var isHidden: Bool {
        didSet { updateAnimationRunning() }
    }

    /// Holds the whole mark still, for Reduce Motion: `WorkingSpinnerUIView` sets it.
    var isFrozen = false {
        didSet { updateAnimationRunning() }
    }

    /// Whether frames advance now: in a window, shown, and not frozen.
    var isTicking: Bool { timer != nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateAnimationRunning()
    }

    private func updateAnimationRunning() {
        if window != nil, !isHidden, !isFrozen {
            startAnimation()
        } else {
            stopAnimation()
        }
    }

    // MARK: - Animation

    private func startAnimation() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(
            timeInterval: Self.tickInterval,
            target: self,
            selector: #selector(handleTimerTick),
            userInfo: nil,
            repeats: true
        )
    }

    private func stopAnimation() {
        timer?.invalidate()
        timer = nil
        guard piLayer.frameIndex != 0 else { return }
        piLayer.rewind()
        piLayer.setNeedsDisplay()
    }

    @objc private func handleTimerTick() {
        piLayer.advance()
        piLayer.setNeedsDisplay()
    }
}
