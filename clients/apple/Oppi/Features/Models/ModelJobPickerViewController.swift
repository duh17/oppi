import UIKit

/// One model job's options, under the host's headings (`ModelJobOption.group`), each with the
/// host's subtitle and destination. A `single` job is a list of one choice: a tap saves it and
/// returns. A `multi` job is a checklist that saves each change, under a first "All models" row
/// for its empty list, which the protocol reads as every option. An `info` job, and one the host
/// does not let the app write, only lists what is available. A save shows the bar's spinner until
/// the host answers; a refusal keeps the job's value and shows the host's reason, here while the
/// picker is open and under the job's row on the Models page either way.
@MainActor
final class ModelJobPickerViewController: ListScreenController<Int, ModelJobPickerViewController.Item> {
    enum Item: Hashable, Sendable {
        /// A `multi` job's empty list: every option.
        case all
        /// An option, by its value.
        case option(String)
    }

    /// The section of the "All models" row, before the option groups.
    private static let allSection = -1

    let jobId: String
    private let store: ModelJobsStore
    private let save: (ModelJobValue) async throws -> Void
    private let spinner = UIActivityIndicatorView(style: .medium)

    init(jobId: String, store: ModelJobsStore, save: @escaping (ModelJobValue) async throws -> Void) {
        self.jobId = jobId
        self.store = store
        self.save = save
        super.init(
            title: store.job(jobId)?.title ?? "",
            listIdentifier: "server.models.picker.list",
            headers: true,
            footers: true
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var job: ModelJob? { store.job(jobId) }

    /// Whether a tap changes the job: a job of choices the host lets the app write.
    private var isEditable: Bool {
        guard let job else { return false }
        return job.writable && job.kind != .info
    }

    /// The value shown now: the pending save's while it runs, else the job's.
    private var shownValue: ModelJobValue {
        store.pending[jobId] ?? job?.value ?? .none
    }

    /// Whether this picker is still on its navigation stack, where it can close itself and
    /// present an alert.
    var isOnStack: Bool {
        navigationController?.viewControllers.contains(self) == true
    }

    override func updateProperties() {
        let saving = store.pending[jobId] != nil
        if saving { spinner.startAnimating() } else { spinner.stopAnimating() }
        let items = saving ? [UIBarButtonItem(customView: spinner)] : []
        ListScreen.setBarItems(trailing: items, leading: [], on: navigationItem)
        super.updateProperties()
    }

    // MARK: - Sections

    override func sections() -> [ListSection<Int, Item>] {
        guard let job else { return [] }
        let groups = ModelJobOptionGroup.groups(job.options)
        let footer = [job.detail, job.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        let footerText = footer.isEmpty ? nil : footer
        guard !groups.isEmpty else {
            return [ListSection(0, footer: footerText, items: [], state: ListStateRow(
                state: .empty(title: job.valueLabel, systemImage: HostSwitcherDestination.models.systemImage),
                identifier: "server.models.picker.empty"
            ))]
        }
        let all = job.kind == .multi ? [ListSection<Int, Item>(Self.allSection, items: [.all])] : []
        return all + groups.enumerated().map { index, group in
            ListSection(
                index,
                header: group.title,
                footer: index == groups.count - 1 ? footerText : nil,
                items: group.options.map { .option($0.value) }
            )
        }
    }

    // MARK: - Rows

    private func option(_ value: String) -> ModelJobOption? {
        job?.options.first { $0.value == value }
    }

    /// An option's subtitle and destination, on one line; a destination its heading or its own
    /// title already names is left out.
    static func subtitle(of option: ModelJobOption) -> String? {
        let destination = [option.group, option.title].contains(option.destination) ? nil : option.destination
        let parts = [option.subtitle, destination].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func title(of item: Item) -> String? {
        switch item {
        case .all: String(localized: "All models")
        case .option(let value): option(value)?.title
        }
    }

    private func subtitle(of item: Item) -> String? {
        switch item {
        case .all: nil
        case .option(let value): option(value).flatMap(Self.subtitle(of:))
        }
    }

    private func isChosen(_ item: Item) -> Bool {
        switch item {
        case .all: shownValue == .many([])
        case .option(let value): shownValue.chosen.contains(value)
        }
    }

    private func identifier(of item: Item) -> String {
        switch item {
        case .all: "server.models.\(jobId).all"
        case .option(let value): "server.models.\(jobId).option.\(value)"
        }
    }

    private lazy var choiceRow = UICollectionView.CellRegistration<SettingsSelectionRowCell, Item> { [weak self] cell, _, item in
        guard let self, let job, let title = title(of: item) else { return }
        cell.configure(
            title: title,
            subtitle: subtitle(of: item),
            mark: job.kind == .multi ? .circle : .trailingCheck,
            isChosen: isChosen(item),
            identifier: identifier(of: item)
        ) { [weak self] in self?.choose(item) }
    }

    override func prepareRegistrations() {
        _ = choiceRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        isEditable
            ? collectionView.dequeueConfiguredReusableCell(using: choiceRow, for: indexPath, item: item)
            : super.dequeue(item, at: indexPath)
    }

    /// A list the app cannot change: each option as a fact, the chosen one checked.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard let title = title(of: item) else { return }
        var content = content(.subtitle)
        content.text = title
        content.secondaryText = subtitle(of: item)
        cell.contentConfiguration = content
        cell.accessories = isChosen(item) ? [.checkmark()] : []
        cell.accessibilityIdentifier = identifier(of: item)
    }

    override func cellKind(of item: Item) -> AnyHashable { AnyHashable(isEditable) }

    override func inputs(of item: Item) -> AnyHashable {
        let option: ModelJobOption? = if case .option(let value) = item { self.option(value) } else { nil }
        return AnyHashable([AnyHashable(option), AnyHashable(isChosen(item)), AnyHashable(job?.kind)])
    }

    // MARK: - Choosing

    /// A tap on `item`. A `single` job saves the option and returns once the host takes it; a
    /// second tap while that save runs does nothing. A `multi` job saves the list with the option
    /// added or taken out (or the empty list, for "All models"); taps while a save runs build on
    /// the list asked for last, which goes when the host answers. Returns the save, if one began.
    @discardableResult
    func choose(_ item: Item) -> Task<Void, Never>? {
        guard let job, isEditable else { return nil }
        let next: ModelJobValue
        switch (job.kind, item) {
        case (.single, .option(let value)):
            guard store.pending[jobId] == nil else { return nil }
            guard job.value != .one(value) else {
                Router.finish(self)
                return nil
            }
            next = .one(value)
        case (.multi, .option(let value)):
            next = shownValue.toggling(value)
        case (.multi, .all):
            next = shownValue.toggling(nil)
        case (.single, .all), (.info, _):
            return nil
        }
        guard next != shownValue else { return nil }
        return Task { [weak self] in
            guard let self else { return }
            do {
                try await save(next)
                if job.kind == .single, isOnStack { Router.finish(self) }
            } catch {
                // Off the stack, the Models page shows the reason under the job's row.
                guard isOnStack else { return }
                errorAlerts.show(
                    title: String(localized: "Couldn\u{2019}t Save \(job.title)"),
                    message: error.localizedDescription
                )
            }
        }
    }
}
