import UIKit

struct MessageQueueSurfaceConfiguration {
    let queue: MessageQueueState
    /// Nil when the host cannot withdraw a queued message: no remove buttons.
    let onRemove: ((String) async throws -> Void)?
    /// Nil when the host cannot hand the whole queue back: no Edit in composer.
    let onEditInComposer: (() async throws -> Void)?
    /// What this chat's server calls the busy send modes.
    var words: BusySendWords = .followUp
    /// Nil unless the host supports withdrawing one waiting message into the composer without `take_queue`.
    var onEditItem: ((MessageQueueItem) async throws -> Void)? = nil
    var error: String? = nil
    /// Clears `error` at its source: the error auto-dismisses and has a Dismiss button.
    var onDismissError: () -> Void = {}

    var hasVisibleEntry: Bool { !queue.steering.isEmpty || !queue.followUp.isEmpty }
}

enum MessageQueueContainerPresentation {
    /// Its own Message Queue toggle over the list (the UI hang harness).
    case standalone
    /// The message-queue drawer of the extension strip, always expanded.
    case drawer
}

/// The queued steering and follow-up messages: each with its attachments and
/// a remove button, and Edit in composer for the whole queue. The messages sit
/// in a viewport capped like an extension drawer's, so a long report scrolls
/// inside it and the drawer's collapse button and Edit in composer stay on
/// screen. A double tap on a message opens it full screen, rendered.
final class MessageQueueView: UIView {
    private static let attachmentTileSize: CGFloat = 36

    /// Opens one queued message full screen. Nil leaves messages without a
    /// full-screen action.
    var onOpenMessage: ((MessageQueueItem) -> Void)?
    /// Opens the place a queued message's context card points at. Nil leaves the place
    /// lines inert.
    var onOpenContextItem: PromptContextCardView.Open?

    private let presentation: MessageQueueContainerPresentation
    private let stack = UIStackView()
    private let toggle = UIControl()
    private let toggleTitle = ExtensionChromeFont.label(.caption1, .semibold)
    private let toggleCount = ExtensionChromeFont.label(.caption2)
    private let toggleChevron = UIImageView()
    private let errorLabel = ExtensionChromeFont.label(.caption1, lines: 0)
    private let errorRow = UIStackView()
    private lazy var errorDismissButton = NoticeChrome.dismissButton(identifier: "chat.messageQueue.error.dismiss") { [weak self] in
        self?.dismissError()
    }
    private let noticeEnvironment: NoticeTimerEnvironment
    private lazy var errorTimer = NoticeDismissTimer<Int>(environment: noticeEnvironment) { [weak self] _ in
        self?.dismissError()
    }
    private var errorTouchHold: NoticeTouchHold?
    private var timedError: String?
    private let errorMessage: NoticeMessageView
    private let sections = UIStackView()
    private lazy var sectionsViewport = CappedScrollView(
        content: sections,
        maxHeight: ExtensionNativeSurfaceLayout.expandedMaxHeight
    )
    private let editButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let editRow = UIStackView()
    private var configuration: MessageQueueSurfaceConfiguration?
    private var palette = ThemeRuntimeState.currentPalette()
    private var isExpanded = false
    private var isUpdating = false
    private var errorText: String?

    init(
        presentation: MessageQueueContainerPresentation,
        noticeEnvironment: NoticeTimerEnvironment = NoticeTimerEnvironment()
    ) {
        self.presentation = presentation
        self.noticeEnvironment = noticeEnvironment
        errorMessage = NoticeChrome.cappedMessage(errorLabel)
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let padding: CGFloat = presentation == .standalone ? 12 : 0
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: padding),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
        ])

        if presentation == .standalone {
            toggle.accessibilityIdentifier = "chat.messageQueue.toggle"
            toggle.isAccessibilityElement = true
            toggle.accessibilityTraits = .button
            toggleTitle.text = "Message Queue"
            let spacer = UIView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let header = UIStackView(arrangedSubviews: [toggleTitle, spacer, toggleCount, toggleChevron])
            header.axis = .horizontal
            header.alignment = .center
            header.spacing = 8
            header.isUserInteractionEnabled = false
            header.translatesAutoresizingMaskIntoConstraints = false
            toggle.addSubview(header)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                header.centerYAnchor.constraint(equalTo: toggle.centerYAnchor),
                header.topAnchor.constraint(greaterThanOrEqualTo: toggle.topAnchor),
                toggle.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            ])
            toggle.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                // A host that sizes this view from outside (SwiftUI) measures
                // it again; otherwise the capped list absorbs the squeeze.
                self.invalidateIntrinsicContentSize()
                UIView.animate(withDuration: 0.1, delay: 0, options: .curveEaseOut) {
                    self.isExpanded.toggle()
                    self.render()
                    self.superview?.layoutIfNeeded()
                }
            }, for: .touchUpInside)
            stack.addArrangedSubview(toggle)
        }
        errorLabel.accessibilityIdentifier = "chat.messageQueue.error"
        errorRow.axis = .horizontal
        errorRow.alignment = .top
        errorRow.spacing = 8
        errorRow.addArrangedSubview(errorMessage)
        errorRow.addArrangedSubview(errorDismissButton)
        stack.addArrangedSubview(errorRow)
        errorTouchHold = NoticeTouchHold(view: errorRow) { [weak self] held in
            self?.errorTimer.setPaused(held, for: 0)
        }
        sections.axis = .vertical
        sections.alignment = .fill
        sections.spacing = 8
        sectionsViewport.scrollView.accessibilityIdentifier = "chat.messageQueue.list"
        stack.addArrangedSubview(sectionsViewport)

        editButton.accessibilityIdentifier = "chat.messageQueue.editInComposer"
        editButton.titleLabel?.font = UIFont.scaled(.caption1, .semibold)
        editButton.titleLabel?.adjustsFontForContentSizeCategory = true
        editButton.setTitle("Edit in composer", for: .normal)
        editButton.addAction(UIAction { [weak self] _ in
            guard let onEditInComposer = self?.configuration?.onEditInComposer else { return }
            self?.run { try await onEditInComposer() }
        }, for: .touchUpInside)
        spinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        spinner.hidesWhenStopped = true
        editRow.axis = .horizontal
        editRow.alignment = .center
        editRow.spacing = 8
        editRow.addArrangedSubview(editButton)
        editRow.addArrangedSubview(spinner)
        editRow.addArrangedSubview(UIView())
        stack.addArrangedSubview(editRow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Rebuilds the rows only when the queue, its error, or the theme changed;
    /// the actions always take the newest configuration.
    func apply(_ configuration: MessageQueueSurfaceConfiguration, themeID: ThemeID) {
        let shown = Shown(
            queue: configuration.queue,
            words: configuration.words,
            error: configuration.error,
            themeID: themeID,
            removes: configuration.onRemove != nil,
            editsAll: configuration.onEditInComposer != nil,
            editsItem: configuration.onEditItem != nil
        )
        self.configuration = configuration
        guard shown != self.shown else { return }
        self.shown = shown
        palette = themeID.palette
        render()
    }

    private struct Shown: Equatable {
        let queue: MessageQueueState
        let words: BusySendWords
        let error: String?
        let themeID: ThemeID
        let removes: Bool
        let editsAll: Bool
        let editsItem: Bool
    }

    private var shown: Shown?
    /// The things its messages name that were behind their locks when it was drawn.
    private var hiddenThings: Set<ThingCard> = []

    /// Follows those locks, as the things' cards do.
    override func updateProperties() {
        super.updateProperties()
        if hiddenNow() != hiddenThings { render() }
    }

    private func hiddenNow() -> Set<ThingCard> {
        guard let queue = configuration?.queue else { return [] }
        return Set((queue.steering + queue.followUp).flatMap(\.things).filter { $0.isBehindLock() })
    }

    private func render() {
        guard let configuration else { return }
        hiddenThings = hiddenNow()
        setNeedsUpdateProperties()
        if presentation == .standalone {
            let count = MessageQueueAttachmentPresentation.countSubtitle(
                steeringCount: configuration.queue.steering.count,
                followUpCount: configuration.queue.followUp.count,
                words: configuration.words
            )
            toggleTitle.textColor = palette.ui.fg
            toggleCount.text = count
            toggleCount.textColor = palette.ui.fg
            toggleChevron.image = UIImage(
                systemName: isExpanded ? "chevron.down" : "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(font: UIFont.scaled(.body))
            )
            toggleChevron.tintColor = palette.ui.fg
            toggle.accessibilityLabel = "Message Queue"
            toggle.accessibilityValue = count
        }
        let error = configuration.error ?? errorText
        errorLabel.text = error
        errorLabel.textColor = palette.ui.red
        errorDismissButton.tintColor = palette.ui.comment
        errorRow.isHidden = error == nil
        if error != timedError {
            timedError = error
            if error != nil { errorMessage.flashWhenOverflowing() }
            // Kept and announced under VoiceOver: the error used to stay until
            // the next queue action, and a timed-out error nobody heard is lost.
            if let error {
                errorTimer.start(0, message: error, keepsUntilDismissed: true, announcement: error)
            } else {
                errorTimer.cancel(0)
            }
        }

        let expanded = presentation == .drawer || isExpanded
        sectionsViewport.isHidden = !expanded
        editRow.isHidden = !expanded || configuration.onEditInComposer == nil
        for view in sections.arrangedSubviews { view.removeFromSuperview() }
        if expanded {
            addSection(configuration.words.mode(.steer), items: configuration.queue.steering)
            addSection(configuration.words.mode(.followUp), items: configuration.queue.followUp)
        }
        editButton.isEnabled = !isUpdating && configuration.hasVisibleEntry
        editButton.tintColor = palette.ui.blue
        if isUpdating { spinner.startAnimating() } else { spinner.stopAnimating() }
    }

    private func addSection(_ title: String, items: [MessageQueueItem]) {
        guard !items.isEmpty else { return }
        let header = ExtensionChromeFont.label(.caption1, .semibold)
        header.text = title
        header.textColor = palette.ui.comment
        sections.addArrangedSubview(header)
        for item in items {
            sections.addArrangedSubview(row(item))
        }
    }

    private func row(_ item: MessageQueueItem) -> UIView {
        let message = ExtensionChromeFont.label(.caption1, lines: 0)
        message.text = item.shownMessage
        message.textColor = palette.ui.fg
        // Comments sent alone have no text: their cards are the message.
        message.isHidden = item.shownMessage.isEmpty
        let body = UIStackView(arrangedSubviews: [message])
        body.axis = .vertical
        body.spacing = 6
        let chips = MessageQueueAttachmentPresentation.visibleAttachments(for: item)
        if !chips.isEmpty {
            body.addArrangedSubview(attachmentStrip(chips))
        }
        // The same cards the sent message shows.
        for (index, place) in (item.context ?? []).enumerated() {
            if let thing = place.thing {
                body.addArrangedSubview(ThingCardView(
                    card: thing, identifier: "chat.messageQueue.thing.\(item.id).\(index)", textColor: palette.ui.fg, palette: palette,
                    fetchStill: nil
                ))
                continue
            }
            body.addArrangedSubview(PromptContextCardView(
                item: place,
                identifier: "chat.messageQueue.context.\(item.id).\(place.id ?? String(index))",
                textColor: palette.ui.fg,
                palette: palette,
                onOpen: onOpenContextItem
            ))
        }
        let well = UIView()
        well.backgroundColor = palette.ui.bg.withAlphaComponent(0.30)
        well.layer.cornerRadius = 10
        if let onOpenMessage, !item.message.isEmpty {
            well.addGestureRecognizer(DoubleTapRecognizer { onOpenMessage(item) })
            message.accessibilityIdentifier = "chat.messageQueue.message.\(item.id)"
            message.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Open Full Screen") { _ in
                    onOpenMessage(item)
                    return true
                },
            ]
        }
        body.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: well.topAnchor, constant: 8),
            body.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -8),
            body.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -8),
        ])

        var row: [UIView] = [well]
        if configuration?.onEditItem != nil, item.isCarriable {
            row.append(itemButton("edit", item, icon: .icon(.actionEdit), label: "Edit queued message") { [weak self] in
                try await self?.configuration?.onEditItem?(item)
            })
        }
        if configuration?.onRemove != nil {
            row.append(itemButton("remove", item, icon: UIImage(systemName: "trash"), label: "Remove queued message") { [weak self] in
                try await self?.configuration?.onRemove?(item.id)
            })
        }
        guard row.count > 1 else { return well }
        let stack = UIStackView(arrangedSubviews: row)
        stack.axis = .horizontal
        stack.alignment = .top
        stack.spacing = 8
        return stack
    }

    private func itemButton(
        _ name: String, _ item: MessageQueueItem, icon: UIImage?, label: String,
        operation: @escaping () async throws -> Void
    ) -> UIButton {
        let button = UIButton(type: .custom)
        button.setImage(icon, for: .normal)
        button.tintColor = palette.ui.comment
        button.isEnabled = !isUpdating
        button.accessibilityLabel = label
        button.accessibilityIdentifier = "chat.messageQueue.\(name).\(item.id)"
        button.addAction(UIAction { [weak self] _ in self?.run(operation) }, for: .touchUpInside)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 45),
            button.heightAnchor.constraint(equalToConstant: 45),
        ])
        return button
    }

    private func attachmentStrip(_ chips: [MessageQueueVisibleAttachment]) -> UIView {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            scroll.heightAnchor.constraint(equalToConstant: Self.attachmentTileSize),
        ])
        for chip in chips {
            switch chip {
            case .photo(let id, let name, let image):
                row.addArrangedSubview(photoThumb(id: id, name: name, image: image))
            case .file(let id, let name):
                row.addArrangedSubview(filePill(id: id, name: name))
            }
        }
        return scroll
    }

    private func photoThumb(id: String, name: String, image: ImageAttachment?) -> UIView {
        let tile = UIImageView()
        tile.contentMode = .scaleAspectFill
        tile.clipsToBounds = true
        tile.layer.cornerRadius = 8
        tile.layer.cornerCurve = .continuous
        tile.layer.borderWidth = 1
        tile.layer.borderColor = palette.ui.comment.withAlphaComponent(0.3).cgColor
        if let image,
           let data = Data(base64Encoded: image.data, options: .ignoreUnknownCharacters),
           let decoded = UIImage(data: data) {
            tile.image = decoded
        } else {
            tile.backgroundColor = palette.ui.bg.withAlphaComponent(0.30)
            tile.contentMode = .center
            tile.image = UIImage.scaledSymbol("photo", style: .caption1, weight: .semibold, color: palette.ui.comment)
        }
        tile.isAccessibilityElement = true
        tile.accessibilityIdentifier = "chat.messageQueue.attachment.\(id)"
        tile.accessibilityLabel = "Photo \(name)"
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: Self.attachmentTileSize),
            tile.heightAnchor.constraint(equalToConstant: Self.attachmentTileSize),
        ])
        return tile
    }

    private func filePill(id: String, name: String) -> UIView {
        let icon = UIImageView(image: FileIcon.forPath(name).uiImage(pointSize: 12))
        icon.contentMode = .scaleAspectFit
        let label = UILabel()
        label.font = UIFont.scaledMonospaced(.caption2, .regular)
        label.adjustsFontForContentSizeCategory = true
        label.text = name
        label.textColor = palette.ui.fg
        let row = UIStackView(arrangedSubviews: [icon, label])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 4
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        row.backgroundColor = palette.ui.comment.withAlphaComponent(0.1)
        row.layer.cornerRadius = 10
        row.isAccessibilityElement = true
        row.accessibilityIdentifier = "chat.messageQueue.attachment.\(id)"
        row.accessibilityLabel = "Attachment \(name)"
        return row
    }

    /// A double tap that runs its closure; the row it sits on is rebuilt, not
    /// reconfigured, so the closure never goes stale.
    private final class DoubleTapRecognizer: UITapGestureRecognizer {
        private let action: () -> Void

        init(_ action: @escaping () -> Void) {
            self.action = action
            super.init(target: nil, action: nil)
            numberOfTapsRequired = 2
            addTarget(self, action: #selector(fire))
        }

        @objc private func fire() { action() }
    }

    /// The Dismiss button and the auto-dismiss timer: clear the error here
    /// and at the screen that owns it.
    private func dismissError() {
        errorText = nil
        configuration?.error = nil
        configuration?.onDismissError()
        render()
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        guard !isUpdating else { return }
        isUpdating = true
        errorText = nil
        render()
        Task { @MainActor [weak self] in
            do {
                try await operation()
            } catch {
                self?.errorText = error.localizedDescription
            }
            self?.isUpdating = false
            self?.render()
        }
    }
}

extension MessageQueueItem {
    /// Its words as the sent message shows them, where the app knows the things they name.
    @MainActor var shownMessage: String {
        ThingMentions.shown(ThingMentions.withoutNamesAfter(message, of: things), with: context ?? [])
    }
}
