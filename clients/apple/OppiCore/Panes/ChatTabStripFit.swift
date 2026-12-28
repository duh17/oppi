import CoreGraphics

/// Fits a chat's tabs into a width: natural widths when they fit, else one
/// named tab and picture-width tabs beside it. The "+" after them says how
/// many more have no room, in the place it has anyway.
enum ChatTabStripFit {
    /// A picture tab is one touch target wide.
    static let side: CGFloat = 44
    /// What × takes beside the name.
    static let closeWidth: CGFloat = 22

    struct Tab: Equatable {
        var isChat: Bool
        var isShown: Bool
        var isNew: Bool
        var nameWidth: CGFloat
    }

    struct Result: Equatable {
        /// Per tab; nil has no room.
        var widths: [CGFloat?]
        var named: Set<Int>
        var hidden: Int
        var hiddenHasNew: Bool
        /// The shown tab has room for its ×.
        var closes = false
    }

    /// `closes` asks for × on the shown tab. A view open alone always has it; among several it goes where it would cut
    /// the shown name.
    static func fit(_ tabs: [Tab], room: CGFloat, closes: Bool) -> Result {
        let closes = closes && tabs.contains { $0.isShown && !$0.isChat }
        let close = closes ? closeWidth : 0
        let widest: CGFloat = tabs.count == 1 ? 320 : 170
        let naturals = tabs.map { tab in
            let width = min(widest, tab.nameWidth + (tab.isChat ? 60 : 28))
            return max(side, tab.isShown ? width + close : width)
        }
        if naturals.reduce(0, +) <= room || tabs.isEmpty {
            return Result(
                widths: naturals.map(Optional.some),
                named: Set(tabs.indices),
                hidden: 0,
                hiddenHasNew: false,
                closes: closes
            )
        }

        guard let shownIndex = tabs.firstIndex(where: \.isShown) else {
            return fitPictures(tabs, room: room)
        }

        let shownNatural = naturals[shownIndex]
        // A column has no chat to keep beside the shown name, so more of it can stay.
        let reserved = max(92, min(shownNatural, tabs.contains(where: \.isChat) ? 104 : 140))
        let most = max(1, Int((room - reserved) / side))
        let others = tabs.indices.filter { $0 != shownIndex }
        var widths = [CGFloat?](repeating: nil, count: tabs.count)
        let named: Set<Int> = [shownIndex]

        // The chat stays first.
        let priority = others.filter { tabs[$0].isChat } + others.filter { !tabs[$0].isChat }
        let kept = priority.prefix(most)
        let hidden = priority.dropFirst(most)
        for index in kept { widths[index] = side }

        let available = room - side * CGFloat(kept.count)
        let isAlone = tabs.count { !$0.isChat } == 1
        let keepsClose = closes && (isAlone || available >= shownNatural)
        widths[shownIndex] = min(available, max(side, keepsClose ? shownNatural : shownNatural - close))
        return Result(
            widths: widths, named: named, hidden: hidden.count, hiddenHasNew: hidden.contains { tabs[$0].isNew },
            closes: keepsClose
        )
    }

    /// No shown tab to name: pictures only.
    private static func fitPictures(_ tabs: [Tab], room: CGFloat) -> Result {
        let keep = min(tabs.count, max(0, Int(room / side)))
        return Result(
            widths: tabs.indices.map { $0 < keep ? side : nil }, named: [], hidden: tabs.count - keep,
            hiddenHasNew: tabs.dropFirst(keep).contains { $0.isNew }
        )
    }
}
