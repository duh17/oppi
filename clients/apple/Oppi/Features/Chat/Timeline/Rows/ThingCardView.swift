import UIKit

/// A thing of the server's in the chat: one a message mentions, or the one something was sent from. Its picture as it
/// was then, its name and the word for its kind; without a picture its symbol. A tap opens its link. Behind the lock
/// where it lives (`ThingCard.isBehindLock`) it says none of these, and opens to that lock.
final class ThingCardView: UIControl {
    typealias FetchStill = (_ attachmentId: String) async throws -> Data

    let card: ThingCard
    /// The session of the chat it is in, which its picture's id belongs to.
    private let sessionId: String?
    private let fetchStill: FetchStill?
    private let textColor: UIColor
    private let palette: ThemePalette
    private let picture = UIImageView()
    private let symbol = UIImageView()
    private let name = UILabel()
    private let kind = UILabel()
    private var loading: Task<Void, Never>?
    private var isBehindLock: Bool?

    /// Also while it loads, so the chat never jumps.
    static let pictureHeight: CGFloat = 160

    init(
        card: ThingCard, identifier: String?, textColor: UIColor, palette: ThemePalette, sessionId: String? = nil, fetchStill: FetchStill?
    ) {
        self.card = card
        self.sessionId = sessionId
        self.fetchStill = fetchStill
        self.textColor = textColor
        self.palette = palette
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = textColor.withAlphaComponent(0.06)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = textColor.withAlphaComponent(0.14).cgColor
        clipsToBounds = true

        // Whole: a drawing's edges are part of it.
        picture.contentMode = .scaleAspectFit
        picture.isHidden = true

        symbol.tintColor = palette.ui.blue
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        symbol.setContentCompressionResistancePriority(.required, for: .horizontal)
        for (label, font, alpha) in [(name, UIFont.scaled(.subheadline, .semibold), 1), (kind, UIFont.scaled(.footnote), 0.75)] {
            label.font = font
            label.adjustsFontForContentSizeCategory = true
            label.textColor = textColor.withAlphaComponent(alpha)
        }
        name.numberOfLines = 2
        let words = UIStackView(arrangedSubviews: [name, kind])
        words.axis = .vertical
        words.spacing = 1
        let chevron = UIImageView(image: UIImage.scaledSymbol(
            "chevron.forward", style: .footnote, weight: .semibold, color: textColor.withAlphaComponent(0.5)
        ))
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [symbol, words, chevron])
        row.alignment = .center
        row.spacing = 10
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 9, leading: 12, bottom: 9, trailing: 12)
        let stack = UIStackView(arrangedSubviews: [picture, row])
        stack.axis = .vertical
        // The control takes the touch, not what is in it.
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let end = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        end.priority = .required - 1
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), end,
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            picture.heightAnchor.constraint(equalToConstant: Self.pictureHeight),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = identifier
        addAction(UIAction { [weak self] _ in self?.open() }, for: .touchUpInside)
        draw(isBehindLock: card.isBehindLock())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { loading?.cancel() }

    /// Follows the lock: Observation runs this again when it closes or opens, the thing's home is known, or its server
    /// can be asked.
    override func updateProperties() {
        super.updateProperties()
        let next = card.isBehindLock()
        if next != isBehindLock { draw(isBehindLock: next) }
        card.askHome(from: self)
    }

    private func draw(isBehindLock: Bool) {
        self.isBehindLock = isBehindLock
        name.text = isBehindLock ? ServerPlaceWords.thing : card.title
        kind.text = isBehindLock ? String(localized: "Locked") : card.type
        symbol.image = card.image(isBehindLock: isBehindLock)
        accessibilityLabel = [name.text, kind.text].compactMap(\.self).joined(separator: ", ")
        // The slot stays under a lock, as empty as while it loads: the chat below doesn't move.
        picture.isHidden = card.still == nil || fetchStill == nil
        show(nil)
        loading?.cancel()
        if !isBehindLock { load() }
    }

    private func load() {
        guard let still = card.still, let fetchStill else { return }
        // Another chat, or another server's, may have the same id for another picture. Larger than a photo's thumbnail
        // of the same store.
        let key = "\(card.target?.server ?? "")/\(still)@card"
        if let sessionId, let known = ImageDecodeCache.storedAttachmentThumbnail(for: key, sessionId: sessionId) {
            return show(known)
        }
        loading = Task { [weak self, sessionId] in
            let image: UIImage? = if let data = try? await fetchStill(still) {
                await Task.detached(priority: .userInitiated) { ImageMediaInspector.downsampledImage(data: data, maxPixelSize: 1200) }.value
            } else { nil }
            guard !Task.isCancelled, let self else { return }
            if let image, let sessionId { ImageDecodeCache.storeStoredAttachmentThumbnail(image, for: key, sessionId: sessionId) }
            show(image)
        }
    }

    private func show(_ image: UIImage?) {
        picture.image = image
        // The slot goes on in the picture's own ground.
        picture.backgroundColor = image?.ground ?? textColor.withAlphaComponent(0.05)
    }

    private func open() {
        guard let url = URL(string: card.link), case .success(let link)? = PaneLinkCodec.decode(url) else { return }
        AppRootEnvironment.near(self)?.opener.follow(AppOpenRequest(link: link, origin: .link, sourceServerID: nil))
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    /// VoiceOver runs the same action a tap does.
    override func accessibilityActivate() -> Bool {
        sendActions(for: .touchUpInside)
        return true
    }
}

extension ThingCard {
    /// The symbol the server gave it; behind a lock, the lock's.
    func image(isBehindLock: Bool) -> UIImage {
        isBehindLock ? .icon(.statusLocked) : UIImage(systemName: symbol) ?? .icon(.fileDocument)
    }
}

private extension UIImage {
    /// The color most of the picture has, read at 64 places; nil for one that can't be read or is see-through there.
    var ground: UIColor? {
        guard let cgImage else { return nil }
        let side = 8
        var pixels = [UInt32](repeating: 0, count: side * side)
        let isRead = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        let counts = pixels.reduce(into: [UInt32: Int]()) { $0[$1, default: 0] += 1 }
        guard isRead, let most = counts.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key.littleEndian, most >> 24 == 255
        else { return nil }
        func part(_ shift: UInt32) -> CGFloat { CGFloat(most >> shift & 255) / 255 }
        return UIColor(red: part(0), green: part(8), blue: part(16), alpha: 1)
    }
}
