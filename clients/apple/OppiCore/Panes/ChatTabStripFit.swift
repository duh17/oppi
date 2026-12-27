import CoreGraphics

/// Fits a chat's tabs into a width: natural widths when they fit, else one
/// named tab, picture-width tabs beside it, and "+N" for the rest.
enum ChatTabStripFit {
    /// A picture tab is one touch target wide.
    static let side: CGFloat = 44

    struct Tab: Equatable {
        var isChat: Bool
        var isShown: Bool
        var isNew: Bool
        var nameWidth: CGFloat
    }

    struct Result: Equatable {
        /// Per tab; nil is behind "+N".
        var widths: [CGFloat?]
        var named: Set<Int>
        var hidden: Int
        var hiddenHasNew: Bool
    }

    static func fit(_ tabs: [Tab], room: CGFloat, closes: Bool) -> Result {
        func naturalWidth(_ tab: Tab) -> CGFloat {
            let close: CGFloat = closes && tab.isShown && !tab.isChat ? 26 : 0
            let width = tab.nameWidth + (tab.isChat ? 55 : 28) + close
            return max(side, min(170, width))
        }

        let naturals = tabs.map(naturalWidth)
        if naturals.reduce(0, +) <= room || tabs.isEmpty {
            return Result(
                widths: naturals.map(Optional.some),
                named: Set(tabs.indices),
                hidden: 0,
                hiddenHasNew: false
            )
        }

        guard let shownIndex = tabs.firstIndex(where: \.isShown) else {
            return fitPictures(tabs, room: room)
        }

        let shownNatural = naturals[shownIndex]
        let reserved = max(92, min(shownNatural, 104))
        let most = max(1, Int((room - reserved) / side))
        let others = tabs.indices.filter { $0 != shownIndex }
        var widths = [CGFloat?](repeating: nil, count: tabs.count)
        let named: Set<Int> = [shownIndex]

        let pictures: Int
        let hidden: Int
        let hiddenHasNew: Bool
        if others.count <= most {
            pictures = others.count
            hidden = 0
            hiddenHasNew = false
            for index in others { widths[index] = side }
        } else {
            let keepCount = max(1, most - 1)
            var priority: [Int] = []
            if let chatIndex = tabs.indices.first(where: { $0 != shownIndex && tabs[$0].isChat }) {
                priority.append(chatIndex)
            }
            for index in others where !priority.contains(index) {
                priority.append(index)
            }
            let kept = Array(priority.prefix(keepCount))
            let keptSet = Set(kept)
            for index in kept { widths[index] = side }
            let hiddenIndices = others.filter { !keptSet.contains($0) }
            pictures = kept.count
            hidden = hiddenIndices.count
            hiddenHasNew = hiddenIndices.contains { tabs[$0].isNew }
        }

        let available = room - side * CGFloat(pictures) - (hidden > 0 ? side : 0)
        widths[shownIndex] = min(available, max(92, shownNatural))
        return Result(widths: widths, named: named, hidden: hidden, hiddenHasNew: hiddenHasNew)
    }

    /// No shown tab to name: pictures only, with "+N" when they overflow.
    private static func fitPictures(_ tabs: [Tab], room: CGFloat) -> Result {
        let capacity = max(0, Int(room / side))
        if tabs.count <= capacity {
            return Result(
                widths: tabs.map { _ in Optional(side) },
                named: [],
                hidden: 0,
                hiddenHasNew: false
            )
        }
        let keep = max(0, capacity - 1)
        var widths = [CGFloat?](repeating: nil, count: tabs.count)
        for index in 0..<keep { widths[index] = side }
        let hiddenHasNew = tabs.enumerated().contains { $0.offset >= keep && $0.element.isNew }
        return Result(widths: widths, named: [], hidden: tabs.count - keep, hiddenHasNew: hiddenHasNew)
    }
}
