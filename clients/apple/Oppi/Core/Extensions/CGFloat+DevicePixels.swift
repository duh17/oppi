import CoreGraphics

extension CGFloat {
    /// This length rounded up to whole device pixels at `scale` (a trait collection's
    /// `displayScale`). A self-sized height between two pixels can land on either side of one as
    /// it is measured again, and UIKit takes each new measure for a change to lay out; on the
    /// pixel grid, measuring again gives the same length. The thousandth of a pixel taken off
    /// first keeps a length already on the grid where it is, whatever float error it carries.
    /// A scale of 0 (a view out of a window) leaves the length as it is.
    func ceiledToPixel(scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return self }
        return (self * scale - 0.001).rounded(.up) / scale
    }
}
