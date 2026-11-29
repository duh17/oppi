import UIKit

/// A live document's controls as one bar: a pop-up button per control, in the
/// document's order, each a menu of its choices. Before the document's live
/// data is loaded the bar leads with "Load live data".
///
/// Drawn from the three control kinds alone: a label is the control's own
/// name as words and a choice its own text, set as plain text, so nothing a
/// document or a source says is ever read as markup, and no control is known
/// by its name. Each button is `document.control.<name>`, with the control's
/// label and its current choice as accessibility label and value.
@MainActor
final class LiveDocumentControlBar: UIView {
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let problemLabel = UILabel()
    private var buttons: [String: UIButton] = [:]
    private var loadButton: UIButton?
    private weak var model: LiveDocumentModel?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "document.controls"
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        problemLabel.font = AppFont.systemSmall
        problemLabel.numberOfLines = 0
        problemLabel.adjustsFontForContentSizeCategory = true
        problemLabel.accessibilityIdentifier = "document.controls.problem"
        let column = UIStackView(arrangedSubviews: [scrollView, problemLabel])
        column.axis = .vertical
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            // The row is as tall as its buttons, and scrolls sideways past the bar's width.
            scrollView.frameLayoutGuide.heightAnchor.constraint(equalTo: stack.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Whether `model` gives the bar anything to draw: a control, a problem
    /// with one, or live data still to load beside controls.
    static func isNeeded(for model: LiveDocumentModel?) -> Bool {
        guard let frontMatter = model?.frontMatter else { return false }
        return !frontMatter.controls.isEmpty || !frontMatter.problems.isEmpty
    }

    /// Draws `model`'s controls at their current values.
    func apply(model: LiveDocumentModel, palette: ThemePalette) {
        self.model = model
        if !model.isLoaded {
            let button = loadButton ?? makeLoadButton()
            if button.superview == nil { stack.insertArrangedSubview(button, at: 0) }
            button.configuration?.baseBackgroundColor = palette.ui.blue
            button.configuration?.baseForegroundColor = palette.ui.bg
        } else {
            loadButton?.removeFromSuperview()
            loadButton = nil
        }
        let names = Set(model.controls.map(\.name))
        for (name, button) in buttons where !names.contains(name) {
            button.removeFromSuperview()
            buttons[name] = nil
        }
        for control in model.controls {
            let button = buttons[control.name] ?? makeButton(control)
            if button.superview == nil { stack.addArrangedSubview(button) }
            let choices = model.choices(of: control)
            let value = model.value(of: control)
            let shown = choices.first { $0.value == value }?.title ?? value ?? "—"
            var title = AttributedString(control.title + "  ")
            title.foregroundColor = palette.ui.comment
            var choice = AttributedString(shown)
            choice.foregroundColor = palette.ui.fg
            button.configuration?.attributedTitle = title + choice
            button.configuration?.baseBackgroundColor = palette.ui.bgHighlight
            button.configuration?.baseForegroundColor = palette.ui.comment
            button.accessibilityLabel = control.title
            button.accessibilityValue = shown
            // Choices are a document's or a source's words: titles are plain text.
            button.menu = UIMenu(children: choices.map { option in
                UIAction(title: option.title, state: option.value == value ? .on : .off) { [weak model] _ in
                    model?.select(option.value, for: control)
                }
            })
        }
        let problems = model.frontMatter?.problems ?? []
        problemLabel.isHidden = problems.isEmpty
        problemLabel.text = problems.joined(separator: "\n")
        problemLabel.textColor = palette.ui.orange
    }

    private func makeButton(_ control: LiveDocumentControl) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.buttonSize = .small
        configuration.image = UIImage.scaledSymbol("chevron.up.chevron.down", style: .caption2)
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 4
        configuration.titleLineBreakMode = .byTruncatingTail
        let button = UIButton(configuration: configuration)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityIdentifier = "document.control.\(control.name)"
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        buttons[control.name] = button
        return button
    }

    private func makeLoadButton() -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.buttonSize = .small
        configuration.title = String(localized: "Load live data")
        configuration.image = UIImage.scaledSymbol("arrow.down.circle", style: .footnote)
        configuration.imagePadding = 4
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.model?.loadLiveData()
        })
        button.accessibilityIdentifier = "document.loadLiveData"
        button.accessibilityHint = String(localized: "Reads this document's data sources from the server")
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        loadButton = button
        return button
    }
}
