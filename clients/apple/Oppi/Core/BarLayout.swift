import Foundation

/// A button a customizable bar can show, or offer in its … menu when hidden
/// (or a place the sidebar can show). `allCases` is the default order;
/// `defaultShown` is what the bar draws before anyone chooses.
protocol BarLayoutAction: RawRepresentable, CaseIterable, Hashable, Sendable where RawValue == String {
    static var defaultShown: Set<Self> { get }
    /// Where an action a saved layout has never seen goes: one a later version
    /// added, or one met for the first time (a server's plugin place). Each
    /// kind states its own rule; there is no default.
    static var unseen: BarLayoutUnseenRule { get }
}

/// What a saved layout does with an action it has never seen, meaning one
/// absent from its order.
enum BarLayoutUnseenRule: Sendable {
    /// Appended to the end and left out of `shown`: a bar keeps exactly the
    /// buttons someone chose, and the new one waits in the … menu.
    case appendHidden
    /// Inserted after the action before it in the default order (first when
    /// none is), and shown: a new sidebar place arrives where it would sit
    /// without a saved layout, because hiding it is the person's choice.
    case shownInDefaultPlace
}

/// Which buttons a customizable bar shows, and in what order (Chat's top bar,
/// the SSH terminal's bottom bar, the file reader's bar), or which places the
/// sidebar shows (`WorkspaceSidebarLayout`).
///
/// Every action is in `order`; the ones in `shown` are drawn in the bar in that
/// order, and the rest are offered in the … menu, also in that order. Showing
/// fewer than all of them, or none, is a valid choice: the … menu always stays.
/// The preference holds both lists, so a hidden action keeps its place for when
/// it comes back.
struct BarLayout<Action: BarLayoutAction>: Hashable, Sendable {
    /// Every action in the user's order.
    private(set) var order: [Action]
    /// The actions the bar draws. The rest are in the … menu.
    private(set) var shown: Set<Action>

    /// A saved layout is used exactly as saved; an action added after it was
    /// saved is placed by `Action.unseen`.
    static var defaultValue: Self { Self(order: Array(Action.allCases), shown: Action.defaultShown) }

    /// The bar someone gets without choosing one.
    var isDefault: Bool { self == Self.defaultValue }

    /// A stored order missing an action, or naming one twice, still covers every
    /// case exactly once: a missing one is placed by `Action.unseen`.
    init(order: [Action], shown: Set<Action>) {
        var seen = Set<Action>()
        var normalized: [Action] = []
        for action in order where seen.insert(action).inserted {
            normalized.append(action)
        }
        (self.order, self.shown) = Self.placing(unseenOf: Array(Action.allCases), order: normalized, shown: shown)
    }

    /// The layout with each action of `defaultOrder` it has never seen placed by
    /// `Action.unseen`. `init` does this for the cases; a kind whose actions are
    /// not all cases (the sidebar's plugin places) passes the rest here, in
    /// their default order.
    func placingUnseen(_ defaultOrder: [Action]) -> Self {
        let placed = Self.placing(unseenOf: defaultOrder, order: order, shown: shown)
        return Self(order: placed.order, shown: placed.shown)
    }

    private static func placing(
        unseenOf defaultOrder: [Action],
        order: [Action],
        shown: Set<Action>
    ) -> (order: [Action], shown: Set<Action>) {
        var order = order
        var shown = shown
        var known = Set(order)
        for (index, action) in defaultOrder.enumerated() where known.insert(action).inserted {
            switch Action.unseen {
            case .appendHidden:
                order.append(action)
            case .shownInDefaultPlace:
                let predecessor = defaultOrder[..<index].reversed().lazy.compactMap { order.firstIndex(of: $0) }.first
                order.insert(action, at: predecessor.map { $0 + 1 } ?? 0)
                shown.insert(action)
            }
        }
        return (order, shown)
    }

    /// The encoded form, so the preference holds raw values and an unknown one
    /// decodes as missing instead of failing.
    init(storedOrder: [String], storedShown: [String]) {
        self.init(
            order: storedOrder.compactMap(Action.init(rawValue:)),
            shown: Set(storedShown.compactMap(Action.init(rawValue:)))
        )
    }

    var storedOrder: [String] { order.map(\.rawValue) }
    var storedShown: [String] { order.filter(shown.contains).map(\.rawValue) }

    func isShown(_ action: Action) -> Bool { shown.contains(action) }

    /// Shows or hides one action. The order does not change, so a hidden action
    /// returns to the place it left.
    func setting(_ action: Action, shown isShown: Bool) -> Self {
        var next = shown
        if isShown { next.insert(action) } else { next.remove(action) }
        return Self(order: order, shown: next)
    }

    /// Appends an action that is not in the order yet (a bar whose actions
    /// are not all known at compile time, like the SSH terminal's custom
    /// keys). One already in the order keeps its place and state.
    func adding(_ action: Action, shown isShown: Bool) -> Self {
        guard !order.contains(action) else { return self }
        var next = shown
        if isShown { next.insert(action) }
        return Self(order: order + [action], shown: next)
    }

    /// Drops an action from the order and the shown set. `init` puts back one
    /// of `allCases`, so this is for actions that are not cases.
    func removing(_ action: Action) -> Self {
        var next = shown
        next.remove(action)
        return Self(order: order.filter { $0 != action }, shown: next)
    }

    /// Puts `visible`, the order of some of the actions, in the places those
    /// actions held. Every other action keeps its place and its shown state, so
    /// a screen that offers only some actions can reorder them without
    /// rewriting the rest.
    func reordering(_ visible: [Action]) -> Self {
        var next = visible.makeIterator()
        let members = Set(visible)
        return Self(order: order.map { members.contains($0) ? (next.next() ?? $0) : $0 }, shown: shown)
    }

    /// What the bar draws, in order: the shown actions this screen can offer.
    /// An action it cannot offer is not drawn and not offered in the menu
    /// either, because a button that could only fail is worse than no button.
    func bar(available: Set<Action>) -> [Action] {
        order.filter { shown.contains($0) && available.contains($0) }
    }

    /// What the … menu offers, in order: the actions the bar does not draw.
    func menu(available: Set<Action>) -> [Action] {
        order.filter { !shown.contains($0) && available.contains($0) }
    }
}

/// Where a bar layout is kept: two string arrays in UserDefaults, device-local.
/// Both keys missing (a fresh install, or one that never changed the setting)
/// is the default bar. Only `save` writes them, so a stored layout is always a
/// choice someone made; a hidden-everything choice stores an empty list.
struct BarLayoutPreference<Action: BarLayoutAction>: Sendable {
    let orderKey: String
    let shownKey: String
    let didChangeNotification: Notification.Name

    func layout(in defaults: UserDefaults) -> BarLayout<Action> {
        guard let order = defaults.stringArray(forKey: orderKey),
              let shown = defaults.stringArray(forKey: shownKey)
        else { return .defaultValue }
        return BarLayout(storedOrder: order, storedShown: shown)
    }

    /// Whether somebody has chosen.
    func isSaved(in defaults: UserDefaults) -> Bool {
        defaults.stringArray(forKey: orderKey) != nil && defaults.stringArray(forKey: shownKey) != nil
    }

    /// `current`: what the person saw as they chose, where that is not the stored or default layout.
    func save(_ layout: BarLayout<Action>, over current: BarLayout<Action>? = nil, in defaults: UserDefaults) {
        guard layout != current ?? self.layout(in: defaults) else { return }
        defaults.set(layout.storedOrder, forKey: orderKey)
        defaults.set(layout.storedShown, forKey: shownKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Forgets the saved layout, so the bar is back to the default.
    func reset(in defaults: UserDefaults) {
        guard defaults.stringArray(forKey: orderKey) != nil || defaults.stringArray(forKey: shownKey) != nil else {
            return
        }
        defaults.removeObject(forKey: orderKey)
        defaults.removeObject(forKey: shownKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}

/// One button a bar can draw or its … menu can offer. Usually one per action;
/// an action can stand for several (the terminal's Program Shortcuts is a key
/// cap per shortcut), each its own slot.
protocol BarSlot {
    associatedtype Action: BarLayoutAction
    /// Unique among the slots one placement lays out.
    var id: String { get }
    /// The action this slot belongs to.
    var item: Action { get }
    /// Whether turning the action off moves this slot into the … menu.
    var menuWhenTurnedOff: Bool { get }
    /// Whether this slot moves into the … menu when the bar has no room for it.
    var menuWhenCrowdedOut: Bool { get }
}

extension BarSlot {
    var menuWhenTurnedOff: Bool { true }
    var menuWhenCrowdedOut: Bool { true }
}

/// What a bar draws, in order, and what its … menu offers, in order.
struct BarPlacement<Slot: BarSlot & Equatable>: Equatable {
    var bar: [Slot]
    var menu: [Slot]
}

extension BarLayout {
    /// The rules every customizable bar shares. The user's order is the
    /// priority: the shown slots that fit `capacity` are drawn, and the rest
    /// leave from the end into the menu. A turned-off action stays in the
    /// order and is offered in the menu. An action the screen cannot offer
    /// (`available`) is in neither, so a button that could only fail is never
    /// shown. `slots` gives the buttons an action stands for here.
    func placement<Slot: BarSlot & Equatable>(
        available: Set<Action>,
        capacity: Int,
        slots: (Action) -> [Slot]
    ) -> BarPlacement<Slot> where Slot.Action == Action {
        let drawn = bar(available: available).flatMap(slots)
        let fits = Array(drawn.prefix(max(0, capacity)))
        let crowdedOut = Set(drawn.dropFirst(fits.count).map(\.id))
        let turnedOff = Set(menu(available: available))
        let menu = order.flatMap(slots).filter { slot in
            if crowdedOut.contains(slot.id) { return slot.menuWhenCrowdedOut }
            return turnedOff.contains(slot.item) && slot.menuWhenTurnedOff
        }
        return BarPlacement(bar: fits, menu: menu)
    }
}

/// How many whole buttons fit a bar: its width less what the fixed items take
/// (Back, the title's minimum, …), in slots of one button's width. Text size
/// does not change it: every slot is a fixed 44 pt.
enum BarCapacity {
    static let slotWidth: CGFloat = 44

    static func slots(width: CGFloat, fixed: CGFloat, slotWidth: CGFloat = slotWidth) -> Int {
        guard slotWidth > 0 else { return 0 }
        return max(0, Int(((width - fixed) / slotWidth).rounded(.down)))
    }
}
