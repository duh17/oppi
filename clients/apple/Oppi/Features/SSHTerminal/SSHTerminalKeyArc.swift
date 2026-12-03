import GhosttyVt
import UIKit

/// The extra keys behind a fixed key of the keyboard bar: swipe up on the key
/// for the first, or touch and hold to see them all and slide to one. Built
/// from the program's own bindings, so a rebind or another agent changes what
/// is offered without code here.
enum SSHTerminalKeyArc {
    struct Item: Equatable {
        /// The keys, as the bar labels them (`^C`, `Esc Esc`).
        let cap: String
        /// What the keys do, when known (`Interrupt`, the program's `Transcript`).
        let title: String?
        let strokes: [SSHTerminalKeyStroke]
    }

    /// The most a row offers, so it fits a phone held upright.
    static let limit = 6

    /// The items for the fixed key `key` (`SSHTerminalKeymap.FixedKey.id`), the
    /// first being what a swipe up sends. Empty means the key has no gesture.
    static func items(for key: String, actions: [SSHTerminalKeyAction]) -> [Item] {
        let ctrl = GhosttyMods(GHOSTTY_MODS_CTRL)
        let alt = GhosttyMods(GHOSTTY_MODS_ALT)
        var items: [Item]
        switch key {
        case "escape":
            items = base(("escape escape", "Twice"), actions: actions)
        case "control":
            items = base(("ctrl+c", "Interrupt"), ("ctrl+d", "Exit"), actions: actions)
                + programItems(actions, modifiers: ctrl)
        case "alt":
            items = programItems(actions, modifiers: alt)
        case "tab":
            items = base(("shift+tab", nil), actions: actions)
        default:
            items = []
        }
        var seen: [[SSHTerminalKeyStroke]] = []
        items = items.filter { item in
            guard !seen.contains(item.strokes) else { return false }
            seen.append(item.strokes)
            return true
        }
        return Array(items.prefix(limit))
    }

    /// Fixed items, named by the program's action when it binds the same keys.
    private static func base(_ specs: (String, String?)..., actions: [SSHTerminalKeyAction]) -> [Item] {
        specs.compactMap { spec, title in
            guard let strokes = SSHTerminalKeymap.parse(spec, syntax: .plus) else { return nil }
            let named = actions.first { $0.strokes == strokes }?.title
            return Item(cap: strokes.map(\.label).joined(separator: " "), title: named ?? title, strokes: strokes)
        }
    }

    /// The program's actions whose first key is held with exactly `modifiers`.
    private static func programItems(_ actions: [SSHTerminalKeyAction], modifiers: GhosttyMods) -> [Item] {
        actions.compactMap { action in
            guard action.strokes.first?.modifiers == modifiers else { return nil }
            return Item(cap: action.keyLabel, title: action.title, strokes: action.strokes)
        }
    }

    /// The item a finger at (`x`, `y`) picks, in the row's space. Above the
    /// key it is the nearest column, but within `sticky` of the first column
    /// it stays the first, so a swipe that drifts sideways still sends it (and
    /// not ^D). On the key it is `onKey`: the first item for a swipe, none for
    /// a hold. Below the key it is none: dragging down drops the gesture.
    static func selection(
        x: CGFloat, y: CGFloat, columns: [ClosedRange<CGFloat>],
        key: ClosedRange<CGFloat>, onKey: Int?, sticky: CGFloat = 0
    ) -> Int? {
        guard !columns.isEmpty, y <= key.upperBound else { return nil }
        if y >= key.lowerBound { return onKey }
        if distance(x, columns[0]) <= sticky { return 0 }
        return columns.indices.min { lhs, rhs in
            distance(x, columns[lhs]) < distance(x, columns[rhs])
        }
    }

    private static func distance(_ x: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        range.contains(x) ? 0 : min(abs(x - range.lowerBound), abs(x - range.upperBound))
    }
}

/// Puts an arc's gestures on a key: a swipe up sends the first item (when
/// `swipes`), a hold opens the row above the key, and lifting sends the item
/// under the finger. A hold lifted on the key is the key's own tap, so a slow
/// press still works and never sends an item. VoiceOver gets each item as a
/// custom action.
@MainActor
final class SSHTerminalKeyArcControl: NSObject, UIGestureRecognizerDelegate {
    private weak var key: UIView?
    private let items: [SSHTerminalKeyArc.Item]
    private let send: ([SSHTerminalKeyStroke]) -> Void
    private let colors: ComposerThemeColors
    private var row: SSHTerminalKeyArcView?
    private var selected: Int?
    private let tap: () -> Void
    private let feedback = UISelectionFeedbackGenerator()
    private let opened = UIImpactFeedbackGenerator(style: .light)
    /// True while the row is open; the key row must not scroll then.
    private(set) var isOpen = false

    init(
        key: UIView, items: [SSHTerminalKeyArc.Item], swipes: Bool, colors: ComposerThemeColors,
        tap: @escaping () -> Void, send: @escaping ([SSHTerminalKeyStroke]) -> Void
    ) {
        self.key = key
        self.items = items
        self.colors = colors
        self.tap = tap
        self.send = send
        super.init()
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(track(_:)))
        hold.minimumPressDuration = 0.5
        key.addGestureRecognizer(hold)
        if swipes {
            let swipe = UIPanGestureRecognizer(target: self, action: #selector(track(_:)))
            swipe.delegate = self
            key.addGestureRecognizer(swipe)
        }
        key.accessibilityCustomActions = items.map { item in
            UIAccessibilityCustomAction(name: Self.spoken(item)) { [weak self] _ in
                self?.send(item.strokes)
                return true
            }
        }
        let first = items[0]
        key.accessibilityHint = swipes
            ? "Swipe up for \(first.cap). Touch and hold for more keys."
            : "Touch and hold for more keys."
    }

    static func spoken(_ item: SSHTerminalKeyArc.Item) -> String {
        item.title.map { "Send \(item.cap), \($0)" } ?? "Send \(item.cap)"
    }

    /// Only an upward swipe is the key's; a sideways one scrolls the row.
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: pan.view)
        return velocity.y < 0 && abs(velocity.y) > abs(velocity.x)
    }

    @objc private func track(_ gesture: UIGestureRecognizer) {
        guard let key, let window = key.window else { return close() }
        let swipe = gesture is UIPanGestureRecognizer
        let onKey: Int? = swipe ? 0 : nil
        switch gesture.state {
        case .began:
            open(over: key, in: window)
            choose(onKey)
        case .changed:
            guard let row else { return }
            let point = gesture.location(in: row)
            let frame = key.convert(key.bounds, to: row)
            choose(SSHTerminalKeyArc.selection(
                x: point.x, y: point.y, columns: row.columns,
                key: frame.minY...(frame.maxY + 24), onKey: onKey,
                sticky: swipe ? SSHTerminalKeyArcView.itemWidth : 0
            ))
        case .ended:
            let chosen = selected
            let onKeyNow = key.bounds.contains(gesture.location(in: key))
            close()
            if let chosen {
                send(items[chosen].strokes)
            } else if !swipe, onKeyNow {
                tap()
            }
        default:
            close()
        }
    }

    private func open(over key: UIView, in window: UIWindow) {
        close()
        let row = SSHTerminalKeyArcView(items: items, colors: colors)
        let size = row.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let keyFrame = key.convert(key.bounds, to: window)
        // The first item sits over the key, so a swipe straight up lands on it.
        let x = keyFrame.midX - SSHTerminalKeyArcView.inset - SSHTerminalKeyArcView.itemWidth / 2
        let maxX = window.bounds.width - size.width - 8
        row.frame = CGRect(
            x: min(max(8, x), max(8, maxX)),
            y: max(window.safeAreaInsets.top, keyFrame.minY - size.height - 6),
            width: size.width,
            height: size.height
        )
        window.addSubview(row)
        row.layoutIfNeeded()
        self.row = row
        isOpen = true
        feedback.prepare()
        opened.impactOccurred()
    }

    private func choose(_ index: Int?) {
        guard index != selected else { return }
        selected = index
        row?.highlight(index)
        if index != nil { feedback.selectionChanged() }
    }

    func close() {
        row?.removeFromSuperview()
        row = nil
        selected = nil
        isOpen = false
    }
}

/// The row of keys a hold opens above the bar.
final class SSHTerminalKeyArcView: UIView {
    /// Six fit a 375 pt phone with 8 pt to spare each side.
    static let itemWidth: CGFloat = 56
    static let inset: CGFloat = 4

    private var cells: [UIView] = []
    private let colors: ComposerThemeColors

    init(items: [SSHTerminalKeyArc.Item], colors: ComposerThemeColors) {
        self.colors = colors
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityIdentifier = "sshTerminal.keyArc"
        let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        glass.layer.cornerRadius = 18
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 0
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: Self.inset, leading: Self.inset, bottom: Self.inset, trailing: Self.inset
        )
        for item in items {
            let cell = Self.cell(for: item, colors: colors)
            stack.addArrangedSubview(cell)
            cells.append(cell)
        }
        for view in [glass, stack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Each item's horizontal span, in this view's space.
    var columns: [ClosedRange<CGFloat>] {
        cells.map { cell in
            let frame = cell.convert(cell.bounds, to: self)
            return frame.minX...frame.maxX
        }
    }

    func highlight(_ index: Int?) {
        for (offset, cell) in cells.enumerated() {
            cell.backgroundColor = offset == index ? colors.fg.withAlphaComponent(0.2) : .clear
        }
    }

    private static func cell(for item: SSHTerminalKeyArc.Item, colors: ComposerThemeColors) -> UIView {
        let cap = UILabel()
        cap.text = item.cap
        cap.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        cap.textColor = colors.fg
        cap.adjustsFontSizeToFitWidth = true
        cap.minimumScaleFactor = 0.6
        cap.textAlignment = .center
        let title = UILabel()
        title.text = item.title
        // Fixed sizes: the cell is a fixed key, like the bar's own caps.
        title.font = .systemFont(ofSize: 11)
        title.textColor = colors.fg.withAlphaComponent(0.7)
        title.adjustsFontSizeToFitWidth = true
        title.minimumScaleFactor = 0.7
        title.textAlignment = .center
        title.isHidden = item.title == nil
        let stack = UIStackView(arrangedSubviews: [cap, title])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 1
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)
        stack.layer.cornerRadius = 14
        stack.layer.cornerCurve = .continuous
        stack.widthAnchor.constraint(equalToConstant: itemWidth).isActive = true
        stack.heightAnchor.constraint(equalToConstant: 48).isActive = true
        return stack
    }
}
