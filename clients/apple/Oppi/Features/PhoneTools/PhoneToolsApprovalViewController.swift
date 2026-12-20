import UIKit

/// The sheet that asks the owner about one phone tool call, at full height so nothing that matters needs a scroll:
/// the verb as its title ("Add an event to your calendar?"); a header with who asks (the session, then its Agent and
/// model on which machine; or a local MCP client, by the label it gave, on which machine) and the countdown; exactly what will be read or added; the caller again row by row; and
/// Allow Once, Always Allow (naming the kind of caller it covers), and Deny pinned under the list with what Always
/// Allow and leaving Oppi do. A read's primary answer is Always Allow (ask once, then remember); a write's is Allow
/// Once.
///
/// It mirrors `ApprovalQueues.phoneTools.presented`: `ApprovalPresentation` shows it once per request. Every
/// answer names the request it shows, so a tap can only answer that one. It cannot be swiped away: a sheet that
/// left without an answer would leave the caller waiting for nothing.
@MainActor
final class PhoneToolsApprovalViewController: ApprovalSheetController<PhoneToolsApprovalViewController.Section, PhoneToolsApprovalViewController.Item> {
    enum Section: Hashable, Sendable { case header, caller, details }
    enum Item: Hashable, Sendable {
        case header
        case machine, client, session, agent, model
        case detail(String)
    }

    let request: PhoneToolsApprovalRequest

    init(request: PhoneToolsApprovalRequest, approvals: ApprovalQueue<PhoneToolsApprovalRequest>) {
        self.request = request
        let id = request.id
        super.init(title: request.title, listIdentifier: "phoneTools.approval.list", actionBar: ApprovalActionBar(request: request)) { answer in
            approvals.answer(id, answer)
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var caller: [Item] = [.machine]
        if request.caller.kind == .localClient { caller.append(.client) }
        if request.caller.sessionName != nil { caller.append(.session) }
        if request.caller.agent != nil { caller.append(.agent) }
        if request.caller.model != nil { caller.append(.model) }
        let detailsHeader = request.tool.isWrite ? String(localized: "Will Add") : String(localized: "Will Read")
        // Who asks and what the call does come first; the caller's rows, with the full names, follow.
        return [
            ListSection(.header, items: [.header]),
            ListSection(.details, header: detailsHeader, items: request.details.map { .detail($0.key) }),
            ListSection(.caller, header: String(localized: "Asked By"), items: caller),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        item == .header ? AnyHashable(tick) : AnyHashable(0)
    }

    private lazy var headerRow = UICollectionView.CellRegistration<ApprovalHeaderCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            icon: request.tool.icon,
            title: Self.callerTitle(request.caller),
            caller: Self.callerLine(request.caller),
            expiresAt: request.expiresAt,
            now: Date(),
            identifiers: "phoneTools.approval"
        )
    }

    override func prepareRegistrations() {
        _ = headerRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .header: collectionView.dequeueConfiguredReusableCell(using: headerRow, for: indexPath, item: item)
        case .machine, .client, .session, .agent, .model, .detail: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        let caller = request.caller
        switch item {
        case .machine:
            content.text = String(localized: "Machine")
            content.secondaryText = caller.machine
        case .client:
            content.text = String(localized: "Local MCP Client")
            content.secondaryText = caller.client ?? String(localized: "Unnamed")
        case .session:
            content.text = String(localized: "Session")
            content.secondaryText = caller.sessionName
        case .agent:
            content.text = String(localized: "Agent")
            content.secondaryText = caller.agent
        case .model:
            content.text = String(localized: "Model")
            content.secondaryText = caller.model.map { "\($0.provider)/\($0.id)" }
        case .header:
            break
        case .detail(let key):
            let detail = request.details.first { $0.key == key }
            content.text = detail?.label
            content.secondaryText = detail?.value
            content.secondaryTextProperties.numberOfLines = 0
        }
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = switch item {
        case .detail(let key): "phoneTools.approval.detail.\(key)"
        case .machine: "phoneTools.approval.caller.machine"
        case .client: "phoneTools.approval.caller.client"
        case .session: "phoneTools.approval.caller.session"
        case .agent: "phoneTools.approval.caller.agent"
        case .model: "phoneTools.approval.caller.model"
        case .header: nil
        }
    }

    /// The header's name for the caller: the session, a local client's label, or the machine.
    static func callerTitle(_ caller: PhoneToolCaller) -> String {
        switch caller.kind {
        case .localClient: caller.client ?? String(localized: "Local MCP Client")
        case .server, .thisIPhone: caller.sessionName ?? caller.machine
        }
    }

    /// "Planner · anthropic/claude-sonnet-5-5 on studio": the Agent and model when known, and the machine. A local
    /// client's is "Local MCP client on studio": never a session's words, since it is none.
    static func callerLine(_ caller: PhoneToolCaller) -> String {
        if caller.kind == .localClient { return String(localized: "Local MCP client on \(caller.machine)") }
        let who = [caller.agent, caller.model.map { "\($0.provider)/\($0.id)" }].compactMap(\.self).joined(separator: " · ")
        return who.isEmpty ? caller.machine : String(localized: "\(who) on \(caller.machine)")
    }
}

extension ApprovalActionBar {
    /// A read's primary answer is Always Allow, a write's Allow Once; Always Allow names the kind of caller it covers.
    convenience init(request: PhoneToolsApprovalRequest) {
        let leaving = String(localized: "Leaving Oppi denies this request.")
        let alwaysTitle = switch request.caller.kind {
        case .server: String(localized: "Always Allow from Servers")
        case .thisIPhone: String(localized: "Always Allow on \(request.caller.machine)")
        case .localClient: String(localized: "Always Allow from Local Clients")
        }
        let note = switch (request.tool.isWrite, request.caller.kind) {
        case (true, .server): String(localized: "Always Allow adds without asking from any server session.") + "\n" + leaving
        case (true, .localClient): String(localized: "Always Allow adds without asking from any local MCP client on a paired server.") + "\n" + leaving
        case (true, .thisIPhone): String(localized: "Always Allow adds without asking from any \(request.caller.machine) chat.") + "\n" + leaving
        case (false, _): leaving
        }
        self.init(primaryIsAlways: !request.tool.isWrite, alwaysTitle: alwaysTitle, note: note, identifiers: "phoneTools.approval")
    }
}

extension ApprovalPresentation where Request == PhoneToolsApprovalRequest {
    convenience init(approvals: ApprovalQueue<PhoneToolsApprovalRequest>, root: AppRootEnvironment, anchor: UIViewController) {
        self.init(approvals: approvals, root: root, anchor: anchor) { request, approvals in
            PhoneToolsApprovalViewController(request: request, approvals: approvals)
        }
    }
}
