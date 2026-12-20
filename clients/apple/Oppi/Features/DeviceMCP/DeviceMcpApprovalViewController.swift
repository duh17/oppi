import UIKit

/// The sheet that asks the owner about one call of an MCP server's tool that is not read-only, at full height: the
/// call as its title ("Run create_issue on linear?"); a header with who asks (the session, then its model on which
/// machine) and the countdown; where it goes (the server and its host), the tool and its arguments in full; who
/// asks, row by row; and Allow Once, Always Allow (this tool on this server) and Deny pinned under the list
/// (`ApprovalActionBar`).
///
/// It mirrors `ApprovalQueues.deviceMcp.presented`; every answer names the request it shows, and it cannot be swiped
/// away.
@MainActor
final class DeviceMcpApprovalViewController: ApprovalSheetController<DeviceMcpApprovalViewController.Section, DeviceMcpApprovalViewController.Item> {
    enum Section: Hashable, Sendable { case header, call, caller }
    enum Item: Hashable, Sendable {
        case header
        case server, host, tool, arguments
        case machine, session, model
    }

    let request: DeviceMcpApprovalRequest

    init(request: DeviceMcpApprovalRequest, approvals: ApprovalQueue<DeviceMcpApprovalRequest>) {
        self.request = request
        let actionBar = ApprovalActionBar(
            primaryIsAlways: false,
            alwaysTitle: String(localized: "Always Allow \(request.tool)"),
            note: String(localized: "Always Allow runs \(request.tool) on \(request.server.name) without asking from any \(request.machine) chat.")
                + "\n" + String(localized: "Leaving Oppi denies this request."),
            identifiers: "deviceMcp.approval"
        )
        let id = request.id
        super.init(title: request.title, listIdentifier: "deviceMcp.approval.list", actionBar: actionBar) { answer in
            approvals.answer(id, answer)
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var caller: [Item] = [.machine]
        if request.sessionName != nil { caller.append(.session) }
        if request.model != nil { caller.append(.model) }
        return [
            ListSection(.header, items: [.header]),
            ListSection(.call, header: String(localized: "Will Send"), items: [.server, .host, .tool, .arguments]),
            ListSection(.caller, header: String(localized: "Asked By"), items: caller),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        item == .header ? AnyHashable(tick) : AnyHashable(0)
    }

    private lazy var headerRow = UICollectionView.CellRegistration<ApprovalHeaderCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            icon: .entityMcpServer,
            title: request.sessionName ?? request.machine,
            caller: request.model.map { String(localized: "\($0) on \(request.machine)") } ?? request.machine,
            expiresAt: request.expiresAt,
            now: Date(),
            identifiers: "deviceMcp.approval"
        )
    }

    override func prepareRegistrations() {
        _ = headerRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .header
            ? collectionView.dequeueConfiguredReusableCell(using: headerRow, for: indexPath, item: item)
            : super.dequeue(item, at: indexPath)
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        switch item {
        case .header:
            return
        case .server:
            content.text = String(localized: "Server")
            content.secondaryText = request.server.name
        case .host:
            content.text = String(localized: "To")
            content.secondaryText = request.host
        case .tool:
            content.text = String(localized: "Tool")
            content.secondaryText = request.tool
        case .arguments:
            content.text = String(localized: "Arguments")
            content.secondaryText = request.arguments
            content.secondaryTextProperties.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
            content.secondaryTextProperties.numberOfLines = 0
        case .machine:
            content.text = String(localized: "Machine")
            content.secondaryText = request.machine
        case .session:
            content.text = String(localized: "Session")
            content.secondaryText = request.sessionName
        case .model:
            content.text = String(localized: "Model")
            content.secondaryText = request.model
        }
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "deviceMcp.approval.\(item)"
    }
}

extension ApprovalPresentation where Request == DeviceMcpApprovalRequest {
    convenience init(approvals: ApprovalQueue<DeviceMcpApprovalRequest>, root: AppRootEnvironment, anchor: UIViewController) {
        self.init(approvals: approvals, root: root, anchor: anchor) { request, approvals in
            DeviceMcpApprovalViewController(request: request, approvals: approvals)
        }
    }
}
