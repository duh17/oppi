import UIKit

/// The view of a tool call whose MCP server has one (`McpAppRef`), under the call's row or the work line that folds it in.
struct TimelineMcpAppTail: Equatable {
    let ref: McpAppRef

    /// By the tool row each stands under, in the calls' order. A view the chat has twice shows once, where it came first.
    static func tails(items: [ChatItem], apps: (String) -> [McpAppRef]) -> [String: [Self]] {
        var tails: [String: [Self]] = [:]
        var seen: Set<String> = []
        for item in items {
            guard case .toolCall(let id, _, _, _, _, _, _) = item else { continue }
            let refs = apps(id).filter { seen.insert($0.id).inserted }
            if !refs.isEmpty { tails[id] = refs.map(Self.init) }
        }
        return tails
    }
}

struct McpAppTimelineRowConfiguration: UIContentConfiguration {
    let tail: TimelineMcpAppTail
    let access: McpAppAccess
    let themeID: ThemeID
    let draft: (String) -> Bool

    func makeContentView() -> any UIView & UIContentView { McpAppTimelineRowContentView(configuration: self) }
    func updated(for state: any UIConfigurationState) -> Self { self }
}

final class McpAppTimelineRowContentView: UIView, UIContentView {
    private let page = LivePageView()
    private var current: McpAppTimelineRowConfiguration

    init(configuration: McpAppTimelineRowConfiguration) {
        current = configuration
        super.init(frame: .zero)
        addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: leadingAnchor), page.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.topAnchor.constraint(equalTo: topAnchor, constant: 4), page.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        apply(configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var configuration: UIContentConfiguration {
        get { current }
        set { if let next = newValue as? McpAppTimelineRowConfiguration { apply(next) } }
    }

    private func apply(_ next: McpAppTimelineRowConfiguration) {
        current = next
        let subject = McpAppSubject(ref: next.tail.ref, access: next.access, draft: next.draft)
        page.apply(
            subject, name: subject.title, open: nil, isWriting: false, themeID: next.themeID,
            preferredDisplayWidth: bounds.width > 1 ? bounds.width : nil
        )
    }
}
