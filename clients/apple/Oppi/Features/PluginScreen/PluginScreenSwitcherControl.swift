import UIKit

/// A page's switcher (`PluginScreenPage.Switcher`): a segmented control for up to five options,
/// a pull-down button naming the chosen option past five (HIG: Segmented controls). The page
/// puts it under its bar, or in the toolbar on a Mac.
final class PluginScreenSwitcherControl: UIView {
    /// The most options a segmented control shows before the pull-down takes over.
    static let maxSegments = 5

    private let segments = UISegmentedControl()
    private let pullDown = UIButton(configuration: .gray())
    private var options: [PluginScreenPage.Switcher.Option] = []
    private var choose: ((PluginScreenPage.Switcher.Option) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        segments.addAction(UIAction { [weak self] _ in
            guard let self, options.indices.contains(segments.selectedSegmentIndex) else { return }
            choose?(options[segments.selectedSegmentIndex])
        }, for: .valueChanged)
        pullDown.showsMenuAsPrimaryAction = true
        pullDown.configuration?.indicator = .popup
        pullDown.configuration?.cornerStyle = .capsule
        for view in [segments, pullDown] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
                view.centerXAnchor.constraint(equalTo: centerXAnchor),
                view.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
                view.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The shown control's own size: a toolbar sizes its title view by it.
    override var intrinsicContentSize: CGSize {
        (segments.isHidden ? pullDown : segments).intrinsicContentSize
    }

    /// Shows `switcher` with `selected` chosen (the person's pick while its page loads);
    /// `choose` runs for another option. `identifier` is `app.segmentedControls[identifier]`, or
    /// the pull-down button's.
    func show(
        _ switcher: PluginScreenPage.Switcher, selected: String, identifier: String,
        choose: @escaping (PluginScreenPage.Switcher.Option) -> Void
    ) {
        self.choose = choose
        let segmented = switcher.options.count <= Self.maxSegments
        segments.isHidden = !segmented
        pullDown.isHidden = segmented
        if switcher.options.map(\.title) != options.map(\.title) {
            segments.removeAllSegments()
            for (index, option) in switcher.options.enumerated() {
                segments.insertSegment(withTitle: option.title, at: index, animated: false)
            }
        }
        options = switcher.options
        let index = switcher.options.firstIndex { $0.id == selected }
        segments.selectedSegmentIndex = index ?? UISegmentedControl.noSegment
        segments.accessibilityIdentifier = identifier
        pullDown.accessibilityIdentifier = identifier
        pullDown.configuration?.title = index.map { switcher.options[$0].title }
        invalidateIntrinsicContentSize()
        pullDown.menu = UIMenu(children: switcher.options.map { option in
            UIAction(title: option.title, state: option.id == selected ? .on : .off) { [weak self] _ in self?.choose?(option) }
        })
    }
}
