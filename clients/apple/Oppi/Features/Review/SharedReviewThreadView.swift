import UIKit

/// A thread of shared comments under its line in a diff, or above the diff once its lines are gone (Outdated): who, when,
/// what, the answers, and what this person may do. A resolved one shows its first line until it is tapped.
final class SharedReviewThreadView: UIView {
    enum Action {
        case reply
        case resolve(Bool)
        case edit(SharedReviewComment)
        case remove(SharedReviewComment)
    }

    /// Its height changed (a resolved thread opened or closed).
    var onResize: (() -> Void)?
    var perform: (Action) -> Void = { _ in }
    private let thread: SharedReviewThread
    private let isOutdated: Bool
    private let palette = ThemeRuntimeState.currentPalette()
    private let stack = UIStackView()
    private var isOpen: Bool

    init(thread: SharedReviewThread, isOutdated: Bool) {
        self.thread = thread
        self.isOutdated = isOutdated
        isOpen = thread.start.state != .resolved
        super.init(frame: .zero)
        accessibilityIdentifier = "review.thread"
        let card = UIView()
        card.backgroundColor = palette.ui.bg
        card.layer.cornerRadius = 10
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.layer.borderColor = palette.ui.comment.withAlphaComponent(0.3).cgColor
        stack.axis = .vertical
        stack.spacing = 6
        for (view, parent, inset) in [(card, self, UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)), (stack, card, UIEdgeInsets(top: 8, left: 12, bottom: 4, right: 12))] {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset.top),
                view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset.bottom),
                view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset.left),
                view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset.right),
            ])
        }
        fill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func fill() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let start = thread.start
        if isOutdated, isOpen, !start.quote.isEmpty {
            stack.addArrangedSubview(label(start.quote.joined(separator: "\n"), .scaledMonospaced(.caption1), palette.ui.comment))
        }
        for comment in isOpen ? [start] + thread.replies : [start] { add(comment) }

        let actions = UIStackView()
        actions.spacing = 16
        if start.state == .resolved {
            actions.addArrangedSubview(button(isOpen ? String(localized: "Show less") : String(localized: "Show more")) { [weak self] in
                guard let self else { return }
                isOpen.toggle()
                fill()
                onResize?()
            })
        }
        actions.addArrangedSubview(button(String(localized: "Reply")) { [weak self] in self?.perform(.reply) })
        // Nobody else has seen a draft yet: there is nothing to resolve.
        if start.state != .draft {
            let resolved = start.state == .resolved
            actions.addArrangedSubview(button(resolved ? String(localized: "Reopen") : String(localized: "Resolve")) { [weak self] in
                self?.perform(.resolve(!resolved))
            })
        }
        actions.addArrangedSubview(UIView())
        stack.addArrangedSubview(actions)
    }

    private func add(_ comment: SharedReviewComment) {
        let isStart = comment.id == thread.start.id
        let state: String? = switch comment.state {
        case .draft: String(localized: "Draft")
        case .resolved where isStart: String(localized: "Resolved")
        default: isStart && isOutdated ? String(localized: "Outdated") : nil
        }
        let name = comment.mine ? String(localized: "You") : comment.author == "agent" ? String(localized: "Agent") : comment.name
        let lines = comment.endLine > comment.line ? String(localized: "lines \(comment.line)–\(comment.endLine)") : String(localized: "line \(comment.line)")
        let when = Date(timeIntervalSince1970: Double(comment.at) / 1000).relativeOrShortDateString()
        let head = label([name, isStart ? lines : nil, when, state].compactMap { $0 }.joined(separator: " · "), .scaled(.caption1, .medium), palette.ui.comment)
        let row = UIStackView(arrangedSubviews: [head])
        row.alignment = .center
        if comment.mine {
            let more = UIButton(configuration: .plain())
            more.configuration?.image = UIImage.scaledSymbol("ellipsis", style: .caption1, weight: .semibold, color: palette.ui.blue)
            more.accessibilityLabel = String(localized: "Comment Actions")
            more.showsMenuAsPrimaryAction = true
            more.menu = UIMenu(children: [
                UIAction(title: String(localized: "Edit")) { [weak self] _ in
                    self?.perform(.edit(comment))
                },
                UIAction(title: String(localized: "Remove"), attributes: .destructive) { [weak self] _ in
                    self?.perform(.remove(comment))
                },
            ])
            more.setContentHuggingPriority(.required, for: .horizontal)
            more.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(more)
        }
        stack.addArrangedSubview(row)
        let body = label("", AppFont.messageBody, palette.ui.fg)
        body.attributedText = AskContextView.inlineMarkdown(comment.body, font: AppFont.messageBody, color: palette.ui.fg)
        body.numberOfLines = isOpen ? 0 : 1
        stack.addArrangedSubview(body)
    }

    private func label(_ text: String, _ font: UIFont, _ color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font
        label.textColor = color
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        return label
    }

    private func button(_ title: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.attributedTitle = AttributedString(title, attributes: .init([.font: UIFont.scaled(.footnote, .medium), .foregroundColor: palette.ui.blue]))
        configuration.contentInsets = .init(top: 10, leading: 0, bottom: 10, trailing: 0)
        return UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
    }
}
