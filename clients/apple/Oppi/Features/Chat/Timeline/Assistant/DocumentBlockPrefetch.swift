import UIKit

/// Reads a finished document's charts and embedded table and map files ahead
/// (`VegaLiteChartLoader.prefetch`) and shows one line of progress while it
/// does (`progressView`), for a note in the reader or a long message in chat.
/// The text and the blocks' reserved frames show at once; the line counts the
/// blocks drawn so far and goes away when the last is ready.
@MainActor
final class DocumentBlockPrefetch {
    let progressView = DocumentBlockProgressView()
    private var task: Task<Void, Never>?
    private var document: String?

    /// Starts reading the blocks of `document`, built as `segments`, unless it
    /// is the document already being read; a document with none shows nothing.
    func start(document: String, segments: [FlatSegment], access: MarkdownResourceAccess, palette: ThemePalette) {
        guard document != self.document else { return }
        cancel()
        self.document = document
        let blocks = VegaLiteChartLoader.prefetchBlocks(in: segments)
        guard !blocks.isEmpty else { return }
        let view = progressView
        view.palette = palette
        task = Task {
            await VegaLiteChartLoader.prefetch(blocks: blocks, access: access) { ready, total in
                view.show(ready: ready, of: total)
            }
        }
    }

    /// Stops reading and hides the line: the document went away or is streaming again.
    func cancel() {
        task?.cancel()
        task = nil
        document = nil
        progressView.show(ready: 0, of: 0)
    }

    isolated deinit {
        task?.cancel()
    }
}

/// One line for a document whose blocks are still loading: a determinate ring
/// (the attachment upload's `ProgressRingGlyph`) and "Drawing charts · 12 of
/// 34". It appears only when the work outlasts a moment, so a note that draws
/// at once never flashes it, and nothing in it animates but the ring's fill.
@MainActor
final class DocumentBlockProgressView: UIView {
    var palette: ThemePalette? {
        didSet { applyColors() }
    }

    private let ring = ProgressRingGlyph(lineWidth: 2)
    private let label = UILabel()
    private var showTask: Task<Void, Never>?
    private var fraction: Double = 0

    /// How long blocks may load before the line shows.
    static let appearanceDelay: Duration = .milliseconds(300)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        layer.cornerRadius = 13
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        label.font = UIFont.monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        label.adjustsFontForContentSizeCategory = true
        let stack = UIStackView(arrangedSubviews: [ring, label])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            ring.widthAnchor.constraint(equalToConstant: 12),
            ring.heightAnchor.constraint(equalToConstant: 12),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        accessibilityIdentifier = "document.blockProgress"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `ready` of `total` blocks drawn: the line while some are not, nothing once all are.
    func show(ready: Int, of total: Int) {
        guard total > 0, ready < total else {
            showTask?.cancel()
            showTask = nil
            isHidden = true
            return
        }
        let text = String(localized: "Drawing charts · \(ready) of \(total)")
        label.text = text
        accessibilityLabel = text
        fraction = Double(ready) / Double(total)
        applyColors()
        guard isHidden, showTask == nil else { return }
        showTask = Task { [weak self] in
            try? await Task.sleep(for: Self.appearanceDelay)
            guard let self, !Task.isCancelled else { return }
            self.showTask = nil
            self.isHidden = false
        }
    }

    private func applyColors() {
        guard let palette else { return }
        backgroundColor = palette.ui.bgHighlight
        layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor
        label.textColor = palette.ui.comment
        ring.apply(track: palette.ui.comment.withAlphaComponent(0.3), arc: palette.ui.blue, fraction: fraction)
    }
}
