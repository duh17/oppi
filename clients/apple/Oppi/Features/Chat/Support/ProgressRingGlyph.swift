import UIKit

/// A progress ring: a track and an arc from 12 o'clock, sized by its container.
/// A fraction draws its arc; no fraction draws a dashed full ring, "going on, no
/// position yet". Paint only; the view that owns the ring speaks its value.
///
/// Used by document block loading and the composer's attachments.
final class ProgressRingGlyph: UIView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()

    init(lineWidth: CGFloat = 2.5) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for shape in [track, arc] as [CAShapeLayer] {
            shape.fillColor = UIColor.clear.cgColor
            shape.lineWidth = lineWidth
            shape.lineCap = .round
            layer.addSublayer(shape)
        }
        // A new arc starts empty, so its first fraction never sweeps back from full.
        arc.strokeEnd = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// How long the arc takes to reach a new fraction. Progress lands every
    /// percent, so each sweep picks up from where the arc is drawn now and the
    /// fill glides instead of stepping.
    static let sweepDuration: CFTimeInterval = 0.35

    /// On screen the arc eases to a new fraction from where it is drawn now; off
    /// screen (a ring just built) or with Reduce Motion it steps, so it never
    /// sweeps in from a full circle. A ring leaving the dashed "no position yet"
    /// look fills from empty.
    func apply(track trackColor: UIColor, arc arcColor: UIColor, fraction: Double?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.strokeColor = trackColor.cgColor
        arc.strokeColor = arcColor.cgColor
        if let fraction {
            let target = CGFloat(min(1, max(0, fraction)))
            let wasIndeterminate = arc.lineDashPattern != nil
            // A refresh with the same fraction leaves a sweep under way alone.
            guard wasIndeterminate || arc.strokeEnd != target else {
                CATransaction.commit()
                return
            }
            let drawn = wasIndeterminate ? 0 : (arc.presentation()?.strokeEnd ?? arc.strokeEnd)
            arc.lineDashPattern = nil
            arc.strokeEnd = target
            if window != nil, !UIAccessibility.isReduceMotionEnabled, drawn != target {
                let sweep = CABasicAnimation(keyPath: "strokeEnd")
                sweep.fromValue = drawn
                sweep.toValue = target
                sweep.duration = Self.sweepDuration
                sweep.timingFunction = CAMediaTimingFunction(name: .easeOut)
                arc.add(sweep, forKey: "strokeEnd")
            } else {
                arc.removeAnimation(forKey: "strokeEnd")
            }
        } else {
            arc.removeAnimation(forKey: "strokeEnd")
            arc.lineDashPattern = [2, 3]
            arc.strokeEnd = 1
        }
        CATransaction.commit()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let path = UIBezierPath(
            arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
            radius: (side - arc.lineWidth) / 2,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [track, arc] as [CAShapeLayer] {
            shape.path = path.cgPath
            shape.frame = bounds
        }
        CATransaction.commit()
    }
}
