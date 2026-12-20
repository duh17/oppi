import UIKit

/// The motion a chat icon runs. Each one moves the whole symbol, so it suits the Sketch set's one-layer art;
/// an effect that needs layers (draw-on, variable colour) has no case here.
enum ChatIconMotion: Equatable {
    case none
    /// Something running now: the whole symbol turns clockwise without stopping.
    case spin
    /// A state just reached (a finished check, a new block): one bounce.
    case bounce
    /// An error just reached: one wiggle.
    case wiggle
    /// Waiting on the person: a wiggle every 3 seconds.
    case periodicWiggle

    /// What actually runs: nothing while Reduce Motion is on.
    func resolved(reduceMotion: Bool) -> Self {
        reduceMotion ? .none : self
    }

    /// A motion that keeps going, so it starts again when its icon comes back on screen; a one-shot is spent.
    var repeats: Bool {
        self == .spin || self == .periodicWiggle
    }
}

/// A chat status icon that a reused row reconfigures often (a streaming tool row): it swaps its image and restarts
/// its motion only when the role or the motion changed, so a running spin keeps turning. The motion runs only
/// on screen and stops at once when Reduce Motion turns on; a repeating one starts again when either ends.
final class ChatIconView: UIImageView {
    private var role: IconRole?
    private var motion: ChatIconMotion = .none
    /// Whether `motion` is running now.
    private var isMoving = false

    init() {
        super.init(frame: .zero)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateMotion),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ role: IconRole, motion: ChatIconMotion = .none) {
        guard role != self.role || motion != self.motion else { return }
        if role != self.role { image = .chatIcon(role) }
        self.role = role
        self.motion = motion
        isMoving = canMove && motion != .none
        runChatMotion(isMoving ? motion : .none)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMotion()
    }

    private var canMove: Bool {
        window != nil && !UIAccessibility.isReduceMotionEnabled
    }

    @objc private func updateMotion() {
        let moves = canMove && motion.repeats
        guard moves != isMoving else { return }
        isMoving = moves
        runChatMotion(moves ? motion : .none)
    }
}

extension UIImageView {
    /// Replaces the symbol's effects with `motion`, or with none while Reduce Motion is on.
    func runChatMotion(_ motion: ChatIconMotion, reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled) {
        removeAllSymbolEffects(options: .default, animated: false)
        switch motion.resolved(reduceMotion: reduceMotion) {
        case .none: break
        case .spin: addSymbolEffect(.rotate.wholeSymbol.clockwise, options: .repeat(.continuous))
        case .bounce: addSymbolEffect(.bounce, options: .nonRepeating)
        case .wiggle: addSymbolEffect(.wiggle, options: .nonRepeating)
        case .periodicWiggle: addSymbolEffect(.wiggle, options: .repeat(.periodic(delay: 3)))
        }
    }
}
