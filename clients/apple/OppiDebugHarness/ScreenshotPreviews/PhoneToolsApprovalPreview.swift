#if DEBUG
import UIKit

// MARK: - Phone Tools Approval Preview

/// `SCREENSHOT_SCREEN=phone-tools-approval`: the phone tools approval sheet for a `calendar_create_event` call from
/// a paired server's session, presented through the real `ApprovalPresentation` over a blank stand-in
/// screen. `screenshot.ready` comes before the sheet, so a capture waits on `phoneTools.approval.allowOnce`
/// (`OPPI_UI_VALIDATE_READY`).
final class PhoneToolsApprovalPreviewController: PreviewRootController {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: PreviewHost.screenStack(root: root) { PhoneToolsApprovalAnchorController(root: root) }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

private final class PhoneToolsApprovalAnchorController: UIViewController {
    private let approvals = ApprovalQueue<PhoneToolsApprovalRequest>()
    private let root: AppRootEnvironment
    private lazy var presentation = ApprovalPresentation(approvals: approvals, root: root, anchor: self)

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .themeBg
        title = "Vet appointments"
        let approvals = approvals
        let request = Self.request(deadline: approvals.deadline())
        Task { _ = await approvals.ask(request) }
    }

    override func updateProperties() {
        super.updateProperties()
        presentation.update()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentation.anchorDidAppear()
    }

    private static func request(deadline: Date) -> PhoneToolsApprovalRequest {
        let tomorrow = Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
        let start = tomorrow.addingTimeInterval(9.5 * 3_600)
        let end = tomorrow.addingTimeInterval(10 * 3_600)
        func shown(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
        return PhoneToolsApprovalRequest(
            id: UUID(),
            tool: .calendarCreateEvent,
            caller: PhoneToolCaller(
                kind: .server,
                machine: "studio",
                sessionId: "preview-phone-tools",
                sessionName: "Vet appointments",
                workspaceName: "home",
                agent: "Planner",
                model: .init(provider: "anthropic", id: "claude-sonnet-5-5"),
                serverId: "preview-server"
            ),
            details: [
                .init(key: "title", label: "Title", value: "Vet checkup"),
                .init(key: "starts", label: "Starts", value: shown(start)),
                .init(key: "ends", label: "Ends", value: shown(end)),
                .init(key: "allDay", label: "All-day", value: "No"),
                .init(key: "calendar", label: "Calendar", value: "Family"),
                .init(key: "location", label: "Location", value: "Riverside Animal Clinic"),
                .init(key: "notes", label: "Notes", value: "Annual checkup and booster shots. Bring the vaccine record."),
            ],
            expiresAt: deadline
        )
    }
}
#endif
