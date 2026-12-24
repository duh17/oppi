import UIKit

/// An artifact as a small picture, the same wherever one is shown (a question, the Inbox, a
/// plugin's page):
///
/// ```
/// ┌────────────┐  its picture, a still of it, or a clip's first frame with a play sign and its
/// │     ▶      │  length; else the sign of its kind, and with room its name, type and size.
/// │ 0:06       │  A spinner while it loads; when it can't be shown, why (`trouble`).
/// └────────────┘
/// ```
///
/// Give it a size and `apply` a file: it reads through its owner's `ArtifactLoader` while it is in a
/// window, and shows what it last had meanwhile. It takes no touch: what a tap does is its owner's,
/// `retry()` included. `ArtifactPreviews` makes the pictures, and is where a kind gets its own.
@MainActor
final class ArtifactPreviewView: UIView {
    /// Its colours and type, from its owner.
    struct Look {
        /// Behind a picture that doesn't fill the view, and behind a sign.
        var backing: UIColor
        var text: UIColor
        /// The sign of a file that has no picture.
        var sign: UIColor
        var font: UIFont
    }

    /// Why there is no picture, for an owner that says it elsewhere; nil once there is one.
    var onTrouble: ((ArtifactPreviews.Trouble?) -> Void)?
    /// Whether the view is large enough for words: a tile is, a row's small square isn't.
    var hasRoomForWords = false

    private let imageView = UIImageView()
    private let symbolView = UIImageView()
    private let playView = UIImageView()
    private let lengthLabel = InsetLabel(insets: UIEdgeInsets(top: 1, left: 6, bottom: 1, right: 6), capsule: true)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let wordsLabel = UILabel()
    private let signStack = UIStackView()
    private var shown: Shown?
    /// Whether `shown` has still to be read, or was given up as the view left its window.
    private var isWaiting = false
    private var look: Look?
    private var loader: ArtifactLoader?
    private var task: Task<Void, Never>?
    private(set) var trouble: ArtifactPreviews.Trouble?

    private struct Shown: Equatable {
        let file: ArtifactFile
        let origin: String
        let side: CGFloat
        /// What it is drawn in, when it has no colours of its own.
        let theme: ThemeID?
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        wordsLabel.numberOfLines = 0
        wordsLabel.textAlignment = .center
        signStack.axis = .vertical
        signStack.alignment = .center
        signStack.spacing = 4
        signStack.addArrangedSubview(symbolView)
        signStack.addArrangedSubview(wordsLabel)
        // White on a shade reads on any picture, in any theme.
        let shade = UIColor.black.withAlphaComponent(0.55)
        playView.image = .icon(.actionPlay, UIImage.SymbolConfiguration(pointSize: 30).applying(
            UIImage.SymbolConfiguration(paletteColors: [.white, shade])
        ))
        playView.contentMode = .scaleAspectFit
        lengthLabel.textColor = .white
        lengthLabel.backgroundColor = shade
        for view in [imageView, signStack, playView, lengthLabel, spinner] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            signStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            signStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            signStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            playView.centerXAnchor.constraint(equalTo: centerXAnchor),
            playView.centerYAnchor.constraint(equalTo: centerYAnchor),
            playView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.6),
            lengthLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            lengthLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { task?.cancel() }

    /// Shows `file`, drawn at most `side` points wide.
    func apply(_ file: ArtifactFile, side: CGFloat, from loader: ArtifactLoader, look: Look) {
        self.loader = loader
        self.look = look
        backgroundColor = look.backing
        spinner.color = look.text
        symbolView.tintColor = trouble == nil ? look.sign : look.text
        wordsLabel.textColor = look.text
        wordsLabel.font = look.font
        lengthLabel.font = look.font
        let next = Shown(file: file, origin: loader.origin, side: side, theme: ArtifactPreviews.theme(for: file.kind))
        guard next != shown else { return }
        shown = next
        load()
    }

    /// Off screen nothing is read or drawn; back on it, what was given up starts again.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            task?.cancel()
        } else if isWaiting {
            load()
        }
    }

    /// Reads the file once more after a read that failed.
    func retry() {
        guard trouble?.canRetry == true else { return }
        load()
    }

    private func load() {
        task?.cancel()
        isWaiting = false
        guard let shown, let loader else { return }
        let file = shown.file
        guard ArtifactPreviews.hasPreview(file.kind) else {
            show(nil, trouble: nil, of: file)
            return
        }
        let scale = max(traitCollection.displayScale, 1)
        let pixels = shown.side * scale
        let last = ArtifactPreviews.last(file, from: loader, pixels: pixels)
        show(last, trouble: nil, of: file)
        if last == nil {
            signStack.isHidden = true
            spinner.startAnimating()
        }
        isWaiting = true
        guard window != nil else { return }
        task = Task { [weak self] in
            let made: ArtifactPreviews.Preview?, trouble: ArtifactPreviews.Trouble?
            do {
                (made, trouble) = (try await ArtifactPreviews.preview(of: file, from: loader, pixels: pixels, scale: scale), nil)
            } catch let found as ArtifactPreviews.Trouble {
                (made, trouble) = (nil, found)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.isWaiting = false
            self?.show(made, trouble: trouble, of: file)
        }
    }

    private func show(_ preview: ArtifactPreviews.Preview?, trouble: ArtifactPreviews.Trouble?, of file: ArtifactFile) {
        spinner.stopAnimating()
        imageView.image = preview?.image
        // A nearly square one fills its square; any other is shown whole.
        let ratio = preview.map { $0.image.size.width / max($0.image.size.height, 1) } ?? 1
        imageView.contentMode = (0.8...1.25).contains(ratio) ? .scaleAspectFill : .scaleAspectFit
        playView.isHidden = preview == nil || file.kind != .clip
        lengthLabel.text = preview?.length.map {
            Duration.seconds($0.rounded()).formatted(.time(pattern: $0 < 3600 ? .minuteSecond : .hourMinuteSecond))
        }
        lengthLabel.isHidden = lengthLabel.text == nil || !hasRoomForWords
        signStack.isHidden = preview != nil
        let configuration = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
        symbolView.image = trouble == nil
            ? UIImage(systemName: file.symbol, withConfiguration: configuration)
            : .icon(.statusWarning, configuration)
        symbolView.tintColor = trouble == nil ? look?.sign : look?.text
        wordsLabel.text = trouble?.words ?? "\(file.name)\n\(file.typeAndSize)"
        wordsLabel.isHidden = !hasRoomForWords
        self.trouble = trouble
        onTrouble?(trouble)
    }
}
