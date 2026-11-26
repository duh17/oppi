import CoreGraphics

/// One layer's marks by where they were drawn, for scrubs and taps.
///
/// Targets are sorted along the layer's category axis (x, or y for
/// horizontal bars), so the nearest mark to a scrub is a binary search: a
/// frame costs O(log n) however long the series is (the device bench put a
/// whole scrub frame over a million points at 0.06 ms).
struct VegaLiteHitIndex: Sendable {
    struct Target: Equatable, Sendable {
        /// The row in the layer's table.
        let row: Int
        /// Where the mark sits: a point's centre, a bar's top centre, a line vertex.
        let point: CGPoint
        /// The bar or rect a tap can land in; nil for points, lines and rules.
        let rect: CGRect?
        /// The slice a tap can land in, for an arc.
        var sector: Sector?

        func contains(_ point: CGPoint) -> Bool {
            rect?.contains(point) == true || sector?.contains(point) == true
        }
    }

    /// One slice of a ring: angles clockwise from twelve o'clock, in radians.
    struct Sector: Equatable, Sendable {
        let center: CGPoint
        let radius: CGFloat
        let start: CGFloat
        let end: CGFloat

        func contains(_ point: CGPoint) -> Bool {
            let dx = point.x - center.x, dy = point.y - center.y
            guard dx * dx + dy * dy <= radius * radius else { return false }
            var angle = atan2(dx, -dy)
            if angle < 0 { angle += 2 * .pi }
            return angle >= start && angle < end
        }
    }

    enum Axis: Sendable { case x, y }

    let axis: Axis
    /// Sorted along `axis`.
    let targets: [Target]

    init(_ targets: [Target], axis: Axis) {
        self.axis = axis
        self.targets = targets.sorted { a, b in
            let pa = Self.along(a.point, axis), pb = Self.along(b.point, axis)
            return pa != pb ? pa < pb : a.row < b.row
        }
    }

    private static func along(_ point: CGPoint, _ axis: Axis) -> CGFloat { axis == .x ? point.x : point.y }
    private static func across(_ point: CGPoint, _ axis: Axis) -> CGFloat { axis == .x ? point.y : point.x }

    /// The first index whose position along the axis is at least `value`.
    private func lowerBound(_ value: CGFloat) -> Int {
        var low = 0, high = targets.count
        while low < high {
            let mid = (low + high) / 2
            if Self.along(targets[mid].point, axis) < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The mark nearest `point` along the axis; of marks at that same
    /// position (series sharing an x), the one nearest across it.
    func nearest(to point: CGPoint) -> Target? {
        guard !targets.isEmpty else { return nil }
        let wanted = Self.along(point, axis)
        let bound = lowerBound(wanted)
        var best = min(bound, targets.count - 1)
        if bound > 0, abs(Self.along(targets[bound - 1].point, axis) - wanted) <= abs(Self.along(targets[best].point, axis) - wanted) {
            best = bound - 1
        }
        let position = Self.along(targets[best].point, axis)
        var start = best, end = best
        while start > 0, abs(Self.along(targets[start - 1].point, axis) - position) < 0.5 { start -= 1 }
        while end < targets.count - 1, abs(Self.along(targets[end + 1].point, axis) - position) < 0.5 { end += 1 }
        let across = Self.across(point, axis)
        return targets[start ... end].min { abs(Self.across($0.point, axis) - across) < abs(Self.across($1.point, axis) - across) }
    }

    /// The mark a tap at `point` lands on: a bar or rect that holds it, else
    /// the nearest point within `tolerance`. With `nearest` (the param asked
    /// for it), the nearest mark anywhere.
    func hit(at point: CGPoint, tolerance: CGFloat, nearest: Bool) -> Target? {
        if let inside = targets.last(where: { $0.contains(point) }) { return inside }
        if nearest { return self.nearest(to: point) }
        let along = Self.along(point, axis)
        var best: Target?
        var bestDistance = tolerance
        for target in targets[lowerBound(along - tolerance)...] {
            if Self.along(target.point, axis) > along + tolerance { break }
            let distance = hypot(target.point.x - point.x, target.point.y - point.y)
            if distance <= bestDistance {
                bestDistance = distance
                best = target
            }
        }
        if best == nil {
            // A bar shorter than a finger is still tapped by its column.
            best = targets.first { target in
                guard let rect = target.rect else { return false }
                let grown = axis == .x ? rect.insetBy(dx: 0, dy: -tolerance) : rect.insetBy(dx: -tolerance, dy: 0)
                return grown.contains(point)
            }
        }
        return best
    }
}
