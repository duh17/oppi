import UIKit

// MARK: - Sheet

/// An approval sheet: its list (a subclass's rows, an `ApprovalHeaderCell` first), the answers pinned under it
/// (`ApprovalActionBar`), and a tick each second while on screen, which a subclass makes the header's input so its
/// countdown redraws. It cannot be swiped away: a sheet that left without an answer would leave the caller waiting.
@MainActor
class ApprovalSheetController<Section: Hashable & Sendable, Item: Hashable & Sendable>: ListScreenController<Section, Item> {
    private let actionBar: ApprovalActionBar
    private var expiryTimer: Timer?
    private var barHeight: CGFloat = 0
    /// Seconds on screen.
    private(set) var tick = 0

    init(title: String, listIdentifier: String, actionBar: ApprovalActionBar, onAnswer: @escaping (ApprovalAnswer) -> Void) {
        self.actionBar = actionBar
        super.init(title: title, listIdentifier: listIdentifier, headers: true)
        actionBar.onAnswer = onAnswer
        isModalInPresentation = true
    }

    isolated deinit {
        expiryTimer?.invalidate()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actionBar)
        NSLayoutConstraint.activate([
            actionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            actionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.isModalInPresentation = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        expiryTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick += 1
                self.setNeedsUpdateProperties()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let height = actionBar.bounds.height
        guard height != barHeight else { return }
        barHeight = height
        let inset = max(0, height - view.safeAreaInsets.bottom)
        collectionView.contentInset.bottom = inset
        collectionView.verticalScrollIndicatorInsets.bottom = inset
    }

    override func updateProperties() {
        super.updateProperties()
        actionBar.configure(palette: ThemeRuntimeState.currentPalette())
    }
}

// MARK: - Header

/// Who asks, centered on an approval sheet (no card) under the icon of what is asked: the session's name (the
/// machine's when it has none), the caller line (Agent and model on which machine), and the countdown.
final class ApprovalHeaderCell: UICollectionViewListCell {
    /// Decorative: the sheet's title already names what is asked.
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let callerLabel = UILabel()
    private let expiryLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        titleLabel.font = UIFont.scaled(.title3, .bold)
        callerLabel.font = .preferredFont(forTextStyle: .subheadline)
        expiryLabel.font = UIFont.scaled(.subheadline, monospacedDigits: true)
        for label in [titleLabel, callerLabel, expiryLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        iconView.contentMode = .center
        iconView.isAccessibilityElement = false
        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel, callerLabel, expiryLabel])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.setCustomSpacing(10, after: iconView)
        stack.setCustomSpacing(6, after: callerLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `identifiers` prefixes the labels' accessibility ids: `<prefix>.header.session`, `<prefix>.header.caller` and
    /// `<prefix>.expires`.
    func configure(icon: IconRole, title: String, caller: String, expiresAt: Date, now: Date, identifiers: String) {
        let palette = ThemeRuntimeState.currentPalette()
        // Scales with Large Title type, capped so accessibility sizes keep the details near the top.
        // A fixed point size: a text-style or scaled-font configuration re-scales past any cap as it draws.
        let iconSize = min(UIFontMetrics(forTextStyle: .largeTitle).scaledValue(for: 34, compatibleWith: traitCollection), 44)
        iconView.image = .icon(icon, UIImage.SymbolConfiguration(pointSize: iconSize, weight: .regular, scale: .large))
        iconView.tintColor = palette.ui.blue
        titleLabel.text = title
        titleLabel.textColor = palette.ui.fg
        callerLabel.text = caller
        callerLabel.textColor = palette.ui.fgDim
        expiryLabel.text = Self.expiry(expiresAt, now: now)
        expiryLabel.textColor = palette.ui.fgDim
        titleLabel.accessibilityIdentifier = "\(identifiers).header.session"
        callerLabel.accessibilityIdentifier = "\(identifiers).header.caller"
        expiryLabel.accessibilityIdentifier = "\(identifiers).expires"
    }

    /// "Expires in 1:53", "Expires in 42s", and "Expired" once the time is up.
    static func expiry(_ expiresAt: Date, now: Date) -> String {
        let seconds = Int(expiresAt.timeIntervalSince(now).rounded(.down))
        guard seconds > 0 else { return String(localized: "Expired") }
        return seconds >= 60
            ? String(localized: "Expires in \(seconds / 60):\(String(format: "%02d", seconds % 60))")
            : String(localized: "Expires in \(seconds)s")
    }
}

// MARK: - Actions

/// The three answers on an opaque bar pinned to the bottom of an approval sheet, the primary one filled on top and
/// Deny plain, over a footnote: what Always Allow covers, and that leaving Oppi denies.
final class ApprovalActionBar: UIView {
    var onAnswer: ((ApprovalAnswer) -> Void)?

    private let primaryIsAlways: Bool
    private let alwaysTitle: String
    private let allowOnceButton = UIButton(configuration: .filled())
    private let alwaysButton = UIButton(configuration: .filled())
    private let denyButton = UIButton(configuration: .gray())
    private let noteLabel = UILabel()
    private let hairline = UIView()
    private lazy var hairlineHeight = hairline.heightAnchor.constraint(equalToConstant: 1)

    /// `identifiers` prefixes the buttons' and note's accessibility ids (`<prefix>.allowOnce`).
    init(primaryIsAlways: Bool, alwaysTitle: String, note: String, identifiers: String) {
        self.primaryIsAlways = primaryIsAlways
        self.alwaysTitle = alwaysTitle
        super.init(frame: .zero)
        allowOnceButton.accessibilityIdentifier = "\(identifiers).allowOnce"
        alwaysButton.accessibilityIdentifier = "\(identifiers).alwaysAllow"
        denyButton.accessibilityIdentifier = "\(identifiers).deny"
        noteLabel.accessibilityIdentifier = "\(identifiers).note"
        allowOnceButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.allowOnce) }, for: .touchUpInside)
        alwaysButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.alwaysAllow) }, for: .touchUpInside)
        denyButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.deny) }, for: .touchUpInside)
        noteLabel.font = .preferredFont(forTextStyle: .footnote)
        noteLabel.adjustsFontForContentSizeCategory = true
        noteLabel.numberOfLines = 0
        noteLabel.textAlignment = .center
        noteLabel.text = note
        let ordered = primaryIsAlways ? [alwaysButton, allowOnceButton, denyButton] : [allowOnceButton, alwaysButton, denyButton]
        let stack = UIStackView(arrangedSubviews: ordered + [noteLabel])
        stack.axis = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(10, after: denyButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(hairline)
        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairlineHeight,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        hairlineHeight.constant = 1 / max(traitCollection.displayScale, 1)
    }

    func configure(palette: ThemePalette) {
        backgroundColor = palette.ui.bg
        hairline.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        noteLabel.textColor = palette.ui.fgDim
        func button(_ title: String, _ style: UIButton.Configuration) -> UIButton.Configuration {
            var configuration = style
            configuration.title = title
            configuration.buttonSize = .medium
            configuration.cornerStyle = .capsule
            return configuration
        }
        var primary = UIButton.Configuration.filled()
        primary.baseBackgroundColor = palette.ui.blue
        var secondary = UIButton.Configuration.tinted()
        secondary.baseBackgroundColor = palette.ui.blue
        secondary.baseForegroundColor = palette.ui.blue
        var deny = UIButton.Configuration.gray()
        deny.baseForegroundColor = palette.ui.fg
        allowOnceButton.configuration = button(String(localized: "Allow Once"), primaryIsAlways ? secondary : primary)
        alwaysButton.configuration = button(alwaysTitle, primaryIsAlways ? primary : secondary)
        denyButton.configuration = button(String(localized: "Deny"), deny)
    }
}
