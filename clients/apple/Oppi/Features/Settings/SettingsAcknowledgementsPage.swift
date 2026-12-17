import UIKit

/// Settings > Storage & About > Acknowledgements: one row for each third-party
/// notice the app carries, opening the notice's text in the reader. Each file
/// is a resource `project.yml` names on its own; `SettingsAcknowledgementsTests`
/// reads every one from the built app and fails on a bundled notice this list
/// leaves out.
final class SettingsAcknowledgementsViewController: ListScreenController<SettingsAcknowledgementsViewController.Section, SettingsAcknowledgementsViewController.Notice> {
    enum Section: Hashable, Sendable { case notices }

    /// A notice file in the app bundle, in the order the page lists them. The
    /// raw value keys the row's identifier.
    enum Notice: String, CaseIterable, Hashable, Sendable {
        case codingAgentMarks, cohereTranscribe, fonts, ghostty, gitLogo, herdrAndRexLogos, tailscaleKit, thinkingOrbs, three, vega

        var title: String {
            switch self {
            case .codingAgentMarks: String(localized: "Coding Agent Marks")
            case .cohereTranscribe: String(localized: "Cohere Transcribe")
            case .fonts: String(localized: "Fonts")
            case .ghostty: String(localized: "Ghostty")
            case .gitLogo: String(localized: "Git Logo")
            case .herdrAndRexLogos: String(localized: "Herdr and Rex Logos")
            case .tailscaleKit: String(localized: "TailscaleKit")
            case .thinkingOrbs: String(localized: "Thinking Orbs")
            case .three: String(localized: "three.js")
            case .vega: String(localized: "Vega and Vega-Lite")
            }
        }

        /// The file's name in the app bundle.
        var fileName: String {
            switch self {
            case .codingAgentMarks: "RexHarnessMarks-NOTICE.txt"
            case .cohereTranscribe: "CohereTranscribe-NOTICE.txt"
            case .fonts: "LICENSES.md"
            case .ghostty: "GhosttyVt-LICENSE.txt"
            case .gitLogo: "GitLogo-LICENSE.txt"
            case .herdrAndRexLogos: "MultiplexerLogos-NOTICE.txt"
            case .tailscaleKit: "TailscaleKit-LICENSES.md"
            case .thinkingOrbs: "LICENSE"
            case .three: "Three-LICENSES.md"
            case .vega: "VegaEngine-LICENSES.md"
            }
        }

        /// The notice as `bundle` carries it; nil when the file is not there.
        func text(in bundle: Bundle = .main) -> String? {
            bundle.url(forResource: fileName, withExtension: nil)
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
    }

    private let root: AppRootEnvironment

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(title: String(localized: "Acknowledgements"), listIdentifier: "settings.acknowledgements.list", footers: true)
    }

    override func sections() -> [ListSection<Section, Notice>] {
        [
            ListSection(
                .notices,
                footer: String(localized: "The third-party notices included in Oppi."),
                items: Notice.allCases
            ),
        ]
    }

    /// The rows never change.
    override func inputs(of item: Notice) -> AnyHashable { AnyHashable(0) }

    private lazy var row = UICollectionView.CellRegistration<SettingsIndexRowCell, Notice> { [weak self] cell, _, notice in
        cell.configure(
            title: notice.title,
            image: nil,
            value: nil,
            identifier: "settings.acknowledgements.\(notice.rawValue)"
        ) { [weak self] in self?.open(notice) }
    }

    override func prepareRegistrations() {
        _ = row
    }

    override func dequeue(_ item: Notice, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
    }

    /// The notice in the reader's Markdown body, `.txt` files too: they are
    /// written with the same `#` headings and lists, and the plain-text body
    /// starts its first lines under the reader's floating bar. A notice missing
    /// from the bundle is a broken build (`SettingsAcknowledgementsTests`).
    private func open(_ notice: Notice) {
        guard let text = notice.text() else {
            preconditionFailure("\(notice.fileName) is not in the app bundle")
        }
        Router.push(
            ServerExtensionReaderViewController(
                title: notice.title,
                content: .markdown(content: text, filePath: notice.fileName),
                root: root
            ),
            from: self
        )
    }
}
