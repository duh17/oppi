import UIKit

/// Native overview of a multiplexer the terminal's host runs: Herdr's machines,
/// workspaces, and agents, or Rex's sessions and panes, each with its live
/// program status. The content decides the rows (`SSHTerminalOverviewContent`);
/// this list draws them the same way for every multiplexer. Selecting a row
/// acts on it: Herdr focuses it on the host, Rex opens the pane on this device.
/// It is the terminal's sheet, or the body of a Rex host's sessions screen.
///
/// A row that offers more than a tap (`SSHTerminalOverviewRow.actions`) gets it
/// as a trailing swipe, a long press menu, and accessibility custom actions,
/// all running the content's `perform`: one owner for every way to ask.
final class SSHTerminalOverviewViewController: UIViewController, UICollectionViewDelegate {
    private let source: any SSHTerminalOverviewContent
    /// A sheet has Done and closes once a tap has acted.
    private let isSheet: Bool
    private let reload: () async -> Void
    /// True when the tap acted; false leaves the list up with `focusFailure`.
    private let activate: (SSHTerminalOverviewFocus) async -> Bool
    /// The rows' list: a row that offers actions swipes to them (the provider
    /// reads the row from the snapshot), so it is made after `super.init`.
    private lazy var collectionView: UICollectionView = {
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.headerMode = .none
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            guard let row = self?.dataSource?.itemIdentifier(for: indexPath) else { return nil }
            return self?.swipeConfiguration(for: row)
        }
        return UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
    }()
    private var dataSource: UICollectionViewDiffableDataSource<String, SSHTerminalOverviewRow>?
    private var isVisible = false
    private var themeID: ThemeID { AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID() }

    init(
        content: any SSHTerminalOverviewContent,
        isSheet: Bool,
        refresh: @escaping () async -> Void,
        activate: @escaping (SSHTerminalOverviewFocus) async -> Bool
    ) {
        self.source = content
        self.isSheet = isSheet
        self.reload = refresh
        self.activate = activate
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = source.title
        navigationItem.largeTitleDisplayMode = .inline
        overrideUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        view.backgroundColor = themeID.palette.ui.bg
        if isSheet {
            navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
        }

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.delegate = self
        collectionView.backgroundColor = themeID.palette.ui.bg
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in
            Task { await self?.refresh() }
        }, for: .valueChanged)
        collectionView.refreshControl = refresh
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let cell = UICollectionView.CellRegistration<SSHTerminalOverviewCell, SSHTerminalOverviewRow> { [weak self] cell, _, row in
            self?.configure(cell, row: row)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, row in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: row)
        }
        applySnapshot()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        source.watching = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A sheet stops watching once it goes; a screen also while covered
        // (by the pane it opened).
        if !isSheet || isMovingFromParent || isBeingDismissed {
            isVisible = false
            source.watching = false
        }
    }

    override func updateProperties() {
        super.updateProperties()
        applySnapshot()
        view.backgroundColor = themeID.palette.ui.bg
        collectionView.backgroundColor = themeID.palette.ui.bg
    }

    @objc private func close() {
        Router.finish(self)
    }

    private func refresh() async {
        await reload()
        collectionView.refreshControl?.endRefreshing()
        applySnapshot()
    }

    private func configure(_ cell: SSHTerminalOverviewCell, row: SSHTerminalOverviewRow) {
        let palette = themeID.palette
        let prefix = source.identifierPrefix
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        cell.accessories = []
        cell.accessibilityIdentifier = nil
        cell.accessibilityLabel = nil
        cell.accessibilityValue = nil
        cell.accessibilityTraits = []
        cell.indentationLevel = 0
        switch row.kind {
        case .header(let note, let failed):
            content.image = UIImage(systemName: "desktopcomputer")
            content.imageProperties.tintColor = palette.ui.comment
            content.textProperties.color = palette.ui.fg
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryText = note
            content.secondaryTextProperties.color = failed ? palette.red : palette.comment
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            cell.accessibilityIdentifier = "\(prefix).header"
            cell.accessibilityTraits = .header
        case .failure:
            content.textProperties.color = palette.ui.red
            content.textProperties.font = .preferredFont(forTextStyle: .footnote)
            cell.accessibilityIdentifier = "\(prefix).failure"
        case .placeholder:
            content.textProperties.color = palette.ui.comment
        case .group(let focused):
            content.image = UIImage(systemName: "square.stack")
            content.imageProperties.tintColor = palette.ui.comment
            content.textProperties.color = palette.ui.fg
            content.textProperties.font = Self.font(focused: focused)
            cell.accessibilityIdentifier = "\(prefix).group"
            cell.accessibilityValue = focused ? "Focused" : ""
            cell.accessibilityTraits = row.focus == nil ? .header : .button
        case .item(let subtitle, let focused, let status):
            content.secondaryText = subtitle?.isEmpty == false ? subtitle : nil
            content.textProperties.color = palette.ui.fg
            content.textProperties.font = Self.font(focused: focused)
            content.secondaryTextProperties.color = palette.ui.comment
            cell.accessories = cell.statusAccessories(for: status, themeID: themeID)
            // The pane this device shows: a check after the status, so two panes
            // of the same name are told apart by more than weight.
            if row.isCurrent { cell.accessories.append(.checkmark(displayed: .always)) }
            cell.accessibilityIdentifier = row.accessibilityID ?? "\(prefix).item"
            // What a row says besides its name (its program, where it works, its
            // place) is read after the name, where the subtitle draws.
            cell.accessibilityLabel = subtitle?.isEmpty == false ? "\(row.title), \(subtitle ?? "")" : row.title
            cell.accessibilityTraits = row.focus == nil ? [] : .button
            cell.accessibilityValue = [status.label, focused ? "Focused" : nil, row.isCurrent ? "Current" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            cell.indentationLevel = 1
        case .section(let symbol):
            content.image = UIImage(systemName: symbol)
            content.imageProperties.tintColor = palette.ui.comment
            content.textProperties.color = palette.ui.comment
            content.textProperties.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
            content.textProperties.transform = .uppercase
            cell.accessibilityIdentifier = row.accessibilityID ?? "\(prefix).section"
            cell.accessibilityTraits = .header
        case .action(let symbol):
            content.image = UIImage(systemName: symbol)
            content.imageProperties.tintColor = palette.ui.blue
            content.textProperties.color = palette.ui.blue
            cell.accessibilityIdentifier = row.accessibilityID ?? "\(prefix).action"
            cell.accessibilityTraits = .button
            cell.indentationLevel = 1
        }
        cell.contentConfiguration = content
        cell.accessibilityCustomActions = row.actions.map { action in
            UIAccessibilityCustomAction(name: action.title) { [weak self] _ in
                self?.run(action, on: row)
                return true
            }
        }
    }

    /// The multiplexer's focused workspace and pane read bold: focus is where
    /// an attached client looks, not a status.
    private static func font(focused: Bool) -> UIFont {
        let body = UIFont.preferredFont(forTextStyle: .body)
        guard focused, let bold = body.fontDescriptor.withSymbolicTraits(.traitBold) else { return body }
        return UIFont(descriptor: bold, size: 0)
    }

    private func applySnapshot() {
        guard dataSource != nil else { return }
        var snapshot = NSDiffableDataSourceSnapshot<String, SSHTerminalOverviewRow>()
        if let failure = source.focusFailure {
            snapshot.appendSections(["focus-failure"])
            snapshot.appendItems([.init(id: "focus-failure", title: failure, kind: .failure, focus: nil)], toSection: "focus-failure")
        }
        for section in source.sections {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.rows, toSection: section.id)
        }
        dataSource?.apply(snapshot, animatingDifferences: false)
    }

    /// Only rows with something to focus react to a tap.
    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        dataSource?.itemIdentifier(for: indexPath)?.focus != nil
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let focus = dataSource?.itemIdentifier(for: indexPath)?.focus else { return }
        Task {
            let focused = await activate(focus)
            if focused, isSheet, isVisible { Router.finish(self) } else { applySnapshot() }
        }
    }

    // MARK: - A row's own actions

    /// The trailing swipe a row offers: its actions that say so, the first of
    /// which a long swipe runs (through `run`, so an action that asks first
    /// still asks). A row with none of them swipes to nothing.
    private func swipeConfiguration(for row: SSHTerminalOverviewRow) -> UISwipeActionsConfiguration? {
        let swipe = row.actions.filter(\.inSwipe)
        guard !swipe.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: swipe.map { action in
            let contextual = UIContextualAction(
                style: action.isDestructive ? .destructive : .normal,
                title: action.title
            ) { [weak self] _, _, completion in
                // UIKit calls this on the main thread. The row stays where Rex
                // has it: a close that worked redraws the row from Rex's own
                // state, never from the tap.
                nonisolated(unsafe) let completion = completion
                MainActor.assumeIsolated {
                    self?.run(action, on: row)
                    completion(false)
                }
            }
            contextual.image = UIImage(systemName: action.symbol)
            contextual.accessibilityLabel = action.title
            return contextual
        })
        configuration.performsFirstActionWithFullSwipe = swipe[0].runsOnFullSwipe
        return configuration
    }

    /// The long press: every action the row offers, in the order it offers them.
    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let row = dataSource?.itemIdentifier(for: indexPath), !row.actions.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: row.actions.map { action in
                UIAction(
                    title: action.title,
                    image: UIImage(systemName: action.symbol),
                    attributes: action.isDestructive ? .destructive : []
                ) { _ in self?.run(action, on: row) }
            })
        })
    }

    /// Runs one action, from the swipe, the menu, or VoiceOver: one owner for
    /// all three. A change Rex reports itself keeps the list up; an action whose
    /// work is done closes a sheet, as a tap does.
    private func run(_ action: SSHTerminalOverviewRowAction, on row: SSHTerminalOverviewRow) {
        Task {
            let done = await source.perform(action, on: row)
            if done, isSheet, isVisible { Router.finish(self) } else { applySnapshot() }
        }
    }
}

extension SSHTerminalOverviewRow.Status {
    /// What the row's trailing label and VoiceOver say; nil says nothing.
    var label: String? {
        switch self {
        case .none: nil
        case .unknown: "Unknown"
        case .known(let kind): kind.label
        }
    }
}

/// An overview row that keeps its own status mark, so a working agent's
/// animation survives reconfiguration instead of restarting on a new view.
class SSHTerminalOverviewCell: UICollectionViewListCell {
    let mark = SSHTerminalStatusMarkView(style: .row)

    /// The same mark and label as the status glyph and session rows. A row the
    /// multiplexer has no reading for draws neither, but keeps the mark's slot
    /// so its name lines up with its siblings'; one it reads in a way Oppi
    /// does not know says Unknown.
    /// `suffix` rides in the same trailing label as the status ("Needs approval ·
    /// 2m ago"): a list cell draws one label accessory, and two assert.
    func statusAccessories(
        for status: SSHTerminalOverviewRow.Status, themeID: ThemeID, suffix: String? = nil
    ) -> [UICellAccessory] {
        let kind: SessionStatusKind? = if case .known(let known) = status { known } else { nil }
        mark.isHidden = kind == nil
        if let kind {
            mark.apply(status: kind, themeID: themeID, reduceMotion: UIAccessibility.isReduceMotionEnabled)
        }
        let slot = UICellAccessory.customView(configuration: .init(
            customView: mark, placement: .leading(), reservedLayoutWidth: .custom(20)
        ))
        let text = [status.label, suffix].compactMap { $0 }.joined(separator: " \u{00B7} ")
        guard !text.isEmpty else { return [slot] }
        return [
            slot,
            .label(text: text, options: .init(
                tintColor: kind?.tint(themeID.appTheme) ?? themeID.palette.ui.comment,
                font: .preferredFont(forTextStyle: .caption1)
            )),
        ]
    }
}
