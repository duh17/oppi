import UIKit

/// The line numbers beside full-screen code, drawn at each logical line's
/// TextKit fragment so soft-wrapped continuations stay unnumbered.
final class CodeLineNumberGutterView: UIView {
    struct Row: Equatable {
        let text: String
        let y: CGFloat
        let height: CGFloat
        let isHighlighted: Bool
        let showsHighlightMarker: Bool
    }

    var font: UIFont = AppFont.monoMedium {
        didSet { setNeedsDisplay() }
    }

    var textColor: UIColor = .secondaryLabel {
        didSet { setNeedsDisplay() }
    }

    var rows: [Row] = [] {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        guard !rows.isEmpty else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byClipping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]

        for row in rows {
            let rowRect = CGRect(x: 0, y: row.y, width: bounds.width, height: row.height)
            guard rowRect.intersects(rect) else { continue }
            if row.isHighlighted && row.showsHighlightMarker {
                let markerRect = CGRect(
                    x: 1,
                    y: row.y + max(0, (row.height - font.lineHeight) / 2),
                    width: min(8, bounds.width),
                    height: font.lineHeight
                )
                let markerAttributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor,
                ]
                ("▸" as NSString).draw(
                    with: markerRect,
                    options: [.usesLineFragmentOrigin],
                    attributes: markerAttributes,
                    context: nil
                )
            }
            (row.text as NSString).draw(
                with: rowRect,
                options: [.usesLineFragmentOrigin],
                attributes: attributes,
                context: nil
            )
        }
    }
}
