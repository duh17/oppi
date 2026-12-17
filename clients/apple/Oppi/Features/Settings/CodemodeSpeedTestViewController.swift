import PiDeviceKit
import UIKit

/// Settings > Experiments > Code Mode Speed Test (while This iPhone is on): measures This
/// iPhone's codemode sandbox on this device with `CodemodeSpeedTest`, the same QuickJS worker
/// codemode scripts run in. It shows each number with the design's gate (compile under 100 ms,
/// a spinning script stops under 100 ms, a full heap returns cleanly) and copies the report as
/// plain text to paste into a chat. It runs nothing over the network and touches no session.
final class CodemodeSpeedTestViewController: ListScreenController<CodemodeSpeedTestViewController.Section, CodemodeSpeedTestViewController.Item> {
    enum Section: Hashable, Sendable { case actions, results }
    enum Item: Hashable, Sendable {
        case run, copy
        /// One measured line, by its position in the report.
        case line(Int)
    }

    private(set) var report: CodemodeSpeedTest.Report?
    private var isRunning = false

    init() {
        super.init(
            title: String(localized: "Code Mode Speed Test"),
            listIdentifier: "settings.experiments.codemodeSpeedTest.list",
            footers: true
        )
    }

    override func sections() -> [ListSection<Section, Item>] {
        let actions = ListSection<Section, Item>(
            .actions,
            footer: String(localized: "Runs scripts in the code mode sandbox on this device: how fast it starts, a fixed CPU benchmark, how fast a runaway script stops, and what a script that fills its memory gets. Takes a few seconds; nothing leaves the device."),
            items: report == nil ? [.run] : [.run, .copy]
        )
        guard let report else { return [actions] }
        return [
            actions,
            ListSection(
                .results,
                footer: report.passed
                    ? String(localized: "Every gate passed.")
                    : String(localized: "A gate failed. Copy the report and send it along."),
                items: report.lines.indices.map(Item.line)
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .run: AnyHashable(isRunning)
        case .copy: AnyHashable(report?.text)
        case .line(let index): AnyHashable(report?.lines[safe: index]?.value)
        }
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .run:
            cell.configure(
                title: report == nil ? String(localized: "Run Speed Test") : String(localized: "Run Again"),
                systemImage: "gauge.with.dots.needle.67percent",
                identifier: "settings.experiments.codemodeSpeedTest.run",
                isEnabled: !isRunning,
                isBusy: isRunning
            ) { [weak self] in self?.run() }
        case .copy:
            cell.configure(
                title: String(localized: "Copy Report"),
                systemImage: "doc.on.doc",
                identifier: "settings.experiments.codemodeSpeedTest.copy"
            ) { [weak self] in
                UIPasteboard.general.string = self?.report?.text
            }
        case .line:
            break
        }
    }

    override func prepareRegistrations() {
        _ = actionRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .run, .copy: collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .line: super.dequeue(item, at: indexPath)
        }
    }

    /// A measured line: its name, and its value with the gate's verdict under it.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard case .line(let index) = item, let line = report?.lines[safe: index] else { return }
        var content = content(.subtitle)
        content.text = line.name
        var detail = line.value
        if let gate = line.gate, let passed = line.passed,
           line.value.caseInsensitiveCompare(gate) != .orderedSame {
            detail += "\n" + (passed
                ? String(localized: "Pass (\(gate))")
                : String(localized: "Fail (\(gate))"))
        }
        content.secondaryText = detail
        cell.contentConfiguration = content
        cell.accessories = line.passed.map { passed in
            [.customView(configuration: .init(customView: Self.mark(passed), placement: .trailing()))]
        } ?? []
        cell.accessibilityIdentifier = "settings.experiments.codemodeSpeedTest.line.\(index)"
    }

    override func copyText(of item: Item) -> String? {
        guard case .line(let index) = item, let line = report?.lines[safe: index] else { return nil }
        return "\(line.name): \(line.value)"
    }

    private static func mark(_ passed: Bool) -> UIImageView {
        let view = UIImageView(image: UIImage(systemName: passed ? "checkmark.circle.fill" : "xmark.octagon.fill"))
        view.tintColor = passed ? .systemGreen : .systemRed
        view.accessibilityLabel = passed ? String(localized: "Pass") : String(localized: "Fail")
        return view
    }

    func run() {
        guard !isRunning else { return }
        isRunning = true
        setNeedsUpdateProperties()
        let limits = DeviceCodemodeLifecycle.limits
        let deviceName = "\(UIDevice.current.model), iOS \(UIDevice.current.systemVersion)"
        Task { [weak self] in
            let report = await CodemodeSpeedTest.run(memoryLimitBytes: limits.memoryLimitBytes, deviceName: deviceName)
            guard let self else { return }
            self.report = report
            isRunning = false
            setNeedsUpdateProperties()
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
