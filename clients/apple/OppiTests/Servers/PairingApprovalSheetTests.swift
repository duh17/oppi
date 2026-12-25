import Foundation
import Testing
import UIKit
@testable import Oppi

/// The pairing approval sheet and the controller behind it: Approve and Deny reach exactly the
/// request the sheet shows, on its own server; nothing is signed for an expired request or
/// without the owner's authentication; the sheet mirrors the controller's state in place.
@Suite("Pairing approval sheet", .serialized)
@MainActor
struct PairingApprovalSheetTests {
    private func approval(_ id: String, requestedAt: Int64 = 1, expiresAt: Int64 = 9_999_999_999_999) -> PendingPairingApproval {
        PendingPairingApproval(
            id: id, deviceName: "Alex's iPad", method: "invite", source: "100.64.0.7",
            requestedAt: requestedAt, expiresAt: expiresAt, keyThumbprint: "thumb"
        )
    }

    private func present(
        _ approvals: [PendingPairingApproval],
        on serverId: String = "sha256:s",
        now: Date = Date()
    ) -> PairingApprovalController {
        let controller = PairingApprovalController()
        controller.apply(
            pending: approvals.map { (serverId: serverId, serverName: "Mac", approval: $0) },
            now: now
        )
        return controller
    }

    // MARK: - Formatting

    @Test("A request whose time is up reads Expired, not In 0s")
    func expiryWords() {
        let now = Date(timeIntervalSince1970: 1_000)
        func ms(_ seconds: TimeInterval) -> Int64 { Int64(seconds * 1_000) }
        #expect(PairingApprovalPromptFormatting.expiry(ms(1_090), now: now) == "In 1:30")
        #expect(PairingApprovalPromptFormatting.expiry(ms(1_042), now: now) == "In 42s")
        #expect(PairingApprovalPromptFormatting.expiry(ms(1_000), now: now) == "Expired")
        #expect(PairingApprovalPromptFormatting.expiry(ms(900), now: now) == "Expired")
    }

    // MARK: - Approve

    @Test("A tap for a request the sheet is no longer showing approves nothing and asks for nothing")
    func staleTapIsIgnored() async {
        let controller = present([approval("pa_1", requestedAt: 1), approval("pa_2", requestedAt: 2)])
        #expect(controller.presented?.approval.id == "pa_1")
        var authentications = 0

        await controller.approve(
            presentedId: "sha256:s|pa_2", coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            authenticate: { _ in authentications += 1; return true }
        )

        #expect(authentications == 0)
        #expect(controller.presented?.approval.id == "pa_1")
        #expect(controller.presented?.isBusy == false)
    }

    @Test("An expired request is never signed: no authentication is asked, and the sheet says why")
    func expiredIsNeverApproved() async {
        let now = Date()
        let expires = Int64(now.addingTimeInterval(30).timeIntervalSince1970 * 1_000)
        let controller = present([approval("pa_1", expiresAt: expires)], now: now)
        var authentications = 0

        await controller.approve(
            presentedId: "sha256:s|pa_1",
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            now: { now.addingTimeInterval(31) },
            authenticate: { _ in authentications += 1; return true }
        )

        #expect(authentications == 0)
        #expect(controller.presented?.isBusy == false)
        #expect(controller.presented?.errorMessage == "This request expired. Ask the device to try again.")
    }

    @Test("A request that expires while the owner is authenticating is not signed")
    func expiresDuringAuthentication() async {
        let start = Date()
        let expires = Int64(start.addingTimeInterval(30).timeIntervalSince1970 * 1_000)
        let controller = present([approval("pa_1", expiresAt: expires)], now: start)
        var clock = start

        await controller.approve(
            presentedId: "sha256:s|pa_1",
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            now: { clock },
            authenticate: { _ in
                clock = start.addingTimeInterval(45)
                return true
            }
        )

        #expect(controller.presented?.errorMessage == "This request expired. Ask the device to try again.")
        #expect(controller.presented?.isBusy == false)
    }

    @Test("Without the owner's authentication nothing is approved and the sheet is free again")
    func authenticationIsRequired() async {
        let controller = present([approval("pa_1")])

        await controller.approve(
            presentedId: "sha256:s|pa_1", coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            authenticate: { _ in false }
        )

        #expect(controller.presented?.approval.id == "pa_1")
        #expect(controller.presented?.isBusy == false)
        #expect(controller.presented?.errorMessage == nil)
    }

    @Test("While the owner authenticates, the sheet reads busy")
    func busyWhileAuthenticating() async {
        let controller = present([approval("pa_1")])
        var busyDuring: Bool?

        await controller.approve(
            presentedId: "sha256:s|pa_1", coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            authenticate: { _ in
                busyDuring = controller.presented?.isBusy
                return false
            }
        )

        #expect(busyDuring == true)
    }

    @Test("A request that leaves while the owner authenticates is not signed and leaves no stale sheet")
    func requestLeavingDuringAuthenticationWritesNothingBack() async {
        let controller = present([approval("pa_1")])

        await controller.approve(
            presentedId: "sha256:s|pa_1",
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            authenticate: { _ in
                // Denied from another device while Face ID is up.
                controller.apply(pending: [])
                return true
            }
        )

        // Signing would have failed here ("That server is not connected.") and written the
        // old request back into the sheet.
        #expect(controller.presented == nil)
    }

    @Test("When another request takes the sheet during authentication, the owner's yes is not applied to it")
    func anotherRequestTakingTheSheetIsLeftAlone() async {
        let controller = present([approval("pa_1", requestedAt: 1)])

        await controller.approve(
            presentedId: "sha256:s|pa_1",
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            authenticate: { _ in
                controller.apply(pending: [(serverId: "sha256:s", serverName: "Mac", approval: self.approval("pa_2", requestedAt: 2))])
                return true
            }
        )

        #expect(controller.presented?.approval.id == "pa_2")
        #expect(controller.presented?.isBusy == false)
        #expect(controller.presented?.errorMessage == nil)
    }

    @Test("A second Approve tap while the first is authenticating asks for nothing more")
    func doubleTapAuthenticatesOnce() async {
        let controller = present([approval("pa_1")])
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        var authentications = 0
        var release: CheckedContinuation<Bool, Never>?
        let first = Task {
            await controller.approve(presentedId: "sha256:s|pa_1", coordinator: coordinator, authenticate: { _ in
                authentications += 1
                return await withCheckedContinuation { release = $0 }
            })
        }
        #expect(await waitForMainActorCondition { release != nil })

        await controller.approve(presentedId: "sha256:s|pa_1", coordinator: coordinator, authenticate: { _ in
            authentications += 1
            return true
        })

        #expect(authentications == 1)
        #expect(controller.presented?.isBusy == true)
        release?.resume(returning: false)
        await first.value
        #expect(controller.presented?.isBusy == false)
    }

    // MARK: - Deny

    @Test("Deny queues exactly the presented request on its own server, not the same id on another")
    func denyTargetsThePresentedServer() async {
        // The same approval id on two servers; server A's is older, so it is the one shown.
        let controller = PairingApprovalController()
        controller.apply(pending: [
            (serverId: "server-b", serverName: "B", approval: approval("pa_1", requestedAt: 2)),
            (serverId: "server-a", serverName: "A", approval: approval("pa_1", requestedAt: 1)),
        ])
        #expect(controller.presented?.id == "server-a|pa_1")

        // No connection to send it through, so the deny stays queued where it was aimed.
        await controller.deny(presentedId: "server-a|pa_1", coordinator: ConnectionCoordinator(serverStore: ServerStore()))

        #expect(controller.hasQueuedDeny(serverId: "server-a", approvalId: "pa_1"))
        #expect(!controller.hasQueuedDeny(serverId: "server-b", approvalId: "pa_1"))
    }

    @Test("Closing a sheet snoozes the request it showed, not the one that came up meanwhile")
    func closingSnoozesTheRequestShown() {
        let first = approval("pa_1", requestedAt: 1), second = approval("pa_2", requestedAt: 2)
        let controller = present([first, second])
        // The first one's sheet is closing as its request leaves and the second comes up.
        controller.apply(pending: [(serverId: "sha256:s", serverName: "Mac", approval: second)])
        controller.dismiss(presentedId: "sha256:s|pa_1")
        #expect(controller.presented?.approval.id == "pa_2")

        controller.dismiss(presentedId: "sha256:s|pa_2")
        #expect(controller.presented == nil)
        // Neither comes back by itself.
        controller.apply(pending: [first, second].map { (serverId: "sha256:s", serverName: "Mac", approval: $0) })
        #expect(controller.presented == nil)
    }

    @Test("A Deny tap for a request the sheet moved past does nothing")
    func staleDenyIsIgnored() async {
        let controller = present([approval("pa_1", requestedAt: 1), approval("pa_2", requestedAt: 2)])

        await controller.deny(presentedId: "sha256:s|pa_2", coordinator: ConnectionCoordinator(serverStore: ServerStore()))

        #expect(controller.presented?.id == "sha256:s|pa_1")
        #expect(!controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_2"))
    }

    // MARK: - The sheet

    private func presentSheet(_ controller: PairingApprovalController) async throws -> (anchor: UIViewController, window: UIWindow, presentation: PairingApprovalPresentation) {
        let root = makeTestAppRoot()
        let anchor = UIViewController()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = anchor
        window.makeKeyAndVisible()
        let presentation = PairingApprovalPresentation(controller: controller, root: root, anchor: anchor)
        presentation.update()
        presentation.anchorDidAppear()
        return (anchor, window, presentation)
    }

    private func sheet(on anchor: UIViewController) -> PairingApprovalViewController? {
        (anchor.presentedViewController as? UINavigationController)?.viewControllers.first as? PairingApprovalViewController
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }

    private static func label(_ identifier: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.accessibilityIdentifier == identifier { return label }
        for subview in view.subviews {
            if let found = label(identifier, in: subview) { return found }
        }
        return nil
    }

    @Test("The sheet presents for the pending request, mirrors busy and errors in place, and goes when the request does")
    func sheetMirrorsTheController() async throws {
        let controller = present([approval("pa_1")])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet(on: anchor) != nil })
        let shown = try #require(sheet(on: anchor))
        shown.loadViewIfNeeded()
        let approve = try #require(Self.button("pairing.approval.approve", in: shown.view))
        #expect(approve.isEnabled)
        #expect(!shown.isModalInPresentation)

        // Busy: the owner is authenticating. The same sheet, now held, with Approve off.
        var release: CheckedContinuation<Bool, Never>?
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        let approving = Task {
            await controller.approve(presentedId: "sha256:s|pa_1", coordinator: coordinator, authenticate: { _ in
                await withCheckedContinuation { release = $0 }
            })
        }
        #expect(await waitForMainActorCondition { release != nil })
        presentation.update()
        shown.view.layoutIfNeeded()
        #expect(sheet(on: anchor) === shown)
        #expect(shown.isModalInPresentation)
        #expect(shown.navigationController?.isModalInPresentation == true)
        #expect(!approve.isEnabled)
        release?.resume(returning: false)
        await approving.value

        // A failure: still the same sheet, with the reason and the buttons back.
        await controller.approve(
            presentedId: "sha256:s|pa_1", coordinator: coordinator,
            now: { Date(timeIntervalSince1970: 10_000_000_000) },
            authenticate: { _ in true }
        )
        presentation.update()
        shown.view.layoutIfNeeded()
        #expect(sheet(on: anchor) === shown)
        #expect(!shown.isModalInPresentation)
        #expect(approve.isEnabled)
        #expect(shown.presented.errorMessage == "This request expired. Ask the device to try again.")
        let error = try #require(Self.label("pairing.approval.error", in: shown.view))
        #expect(error.text == "This request expired. Ask the device to try again.")

        // The request is gone (denied elsewhere, expired): the sheet goes.
        controller.apply(pending: [])
        presentation.update()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { anchor.presentedViewController == nil })
    }

    @Test("The sheet opens with where the request comes from and how long is left in sight")
    func theDecidingFactsNeedNoScrolling() async throws {
        let controller = present([approval("pa_1")])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet(on: anchor)?.viewIfLoaded?.window != nil })
        let shown = try #require(sheet(on: anchor))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            shown.view.layoutIfNeeded()
            return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.expiry" }
        })
        let buttons = ["approve", "deny"].compactMap { Self.button("pairing.approval.\($0)", in: shown.view) }
        let bar = try #require(buttons.map { $0.convert($0.bounds, to: nil).minY }.min())
        // Deny under Approve across the sheet, where a thumb knows it.
        #expect(buttons[0].convert(buttons[0].bounds, to: nil).maxY < buttons[1].convert(buttons[1].bounds, to: nil).minY)
        for id in ["pairing.approval.source", "pairing.approval.expiry"] {
            let cell = try #require(shown.collectionView.visibleCells.first { $0.accessibilityIdentifier == id })
            #expect(cell.convert(cell.bounds, to: nil).maxY <= bar, "\(id)")
        }
        _ = presentation
    }

    @Test("The sheet says when to approve, by whether the new device shows the code itself", arguments: [
        (true, "Approve only if your new device shows this code."),
        (false, "Your new device shows no code. Approve only if it says it is waiting for approval."),
        (nil, nil),
    ] as [(Bool?, String?)])
    func saysWhenToApprove(showsCode: Bool?, words: String?) async throws {
        var asked = approval("pa_1")
        asked.showsCode = showsCode
        let controller = present([asked])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            guard let shown = sheet(on: anchor), shown.takesTaps else { return false }
            shown.view.layoutIfNeeded()
            return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.expiry" }
        })
        let shown = try #require(sheet(on: anchor))
        let cell = shown.collectionView.visibleCells
            .compactMap { $0 as? UICollectionViewListCell }
            .first { $0.accessibilityIdentifier == "pairing.approval.compare" }
        #expect((cell?.contentConfiguration as? UIListContentConfiguration)?.text == words)
        if let cell {
            let approve = try #require(Self.button("pairing.approval.approve", in: shown.view))
            let barTop = approve.convert(approve.bounds, to: nil).minY
            #expect(cell.convert(cell.bounds, to: nil).maxY <= barTop, "it needs no scrolling")
        }
        _ = presentation
    }

    @Test("A tap meant for what was there before the sheet decides nothing")
    func theFirstTapsDoNotCount() async throws {
        let controller = present([approval("pa_1")])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet(on: anchor)?.viewIfLoaded?.window != nil })
        let shown = try #require(sheet(on: anchor))
        let deny = try #require(Self.button("pairing.approval.deny", in: shown.view))
        deny.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))
        // It came while the app was away: the person sees it only as the app comes back.
        try await Task.sleep(for: .milliseconds(600))
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: window.windowScene)
        deny.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.presented != nil && !controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            deny.sendActions(for: .touchUpInside)
            return controller.presented == nil || controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1")
        }, "once it stands, a tap counts")
        _ = presentation
    }

    @Test("Activating a different scene does not reset the pairing sheet's tap guard")
    func activatingAnotherSceneDoesNotResetTapGuard() async throws {
        let controller = present([approval("pa_1")])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet(on: anchor)?.takesTaps == true })
        let shown = try #require(sheet(on: anchor))
        let deny = try #require(Self.button("pairing.approval.deny", in: shown.view))
        shown.sceneActivated(Notification(name: UIScene.didActivateNotification, object: NSObject()))
        #expect(shown.takesTaps, "another scene's activation must not restart the 500ms tap guard")
        deny.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            controller.presented == nil || controller.hasQueuedDeny(serverId: "sha256:s", approvalId: "pa_1")
        })
        _ = presentation
    }

    @Test("A sheet for a request that is already expired cannot approve")
    func expiredSheetDisablesApprove() async throws {
        let now = Date()
        let controller = present([approval("pa_1", expiresAt: Int64(now.addingTimeInterval(60).timeIntervalSince1970 * 1_000))], now: now)
        let presented = try #require(controller.presented)
        let root = makeTestAppRoot()
        // The same request, as the sheet sees it after its time has passed.
        let late = PairingApprovalController.Presented(
            serverId: presented.serverId, serverName: presented.serverName,
            approval: approval("pa_1", expiresAt: Int64(now.addingTimeInterval(-5).timeIntervalSince1970 * 1_000)),
            errorMessage: nil, isBusy: false
        )
        let sheet = PairingApprovalViewController(presented: late, controller: controller, root: root)
        sheet.loadViewIfNeeded()
        sheet.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        sheet.view.layoutIfNeeded()
        sheet.updateProperties()

        #expect(Self.button("pairing.approval.approve", in: sheet.view)?.isEnabled == false)
        #expect(Self.button("pairing.approval.deny", in: sheet.view)?.isEnabled == true)
    }

    @Test("A newer state of a different request is not the sheet's to show")
    func sheetIgnoresAnotherRequest() throws {
        let controller = present([approval("pa_1")])
        let sheet = PairingApprovalViewController(
            presented: try #require(controller.presented), controller: controller, root: makeTestAppRoot()
        )
        var other = try #require(controller.presented)
        other = PairingApprovalController.Presented(
            serverId: other.serverId, serverName: other.serverName, approval: approval("pa_9"), errorMessage: "x", isBusy: true
        )

        sheet.apply(other)

        #expect(sheet.presented.approval.id == "pa_1")
        #expect(!sheet.presented.isBusy)
    }

    @Test("At largest accessibility text (AX5), code and expiry fit without scrolling on 16 Pro and SE, with full-width Approve over Deny")
    func accessibilityExtraLargeShowsCodeAndExpiryWithoutScrolling() async throws {
        let sizes: [(name: String, size: CGSize)] = [
            ("iPhone 16 Pro", CGSize(width: 402, height: 874)),
            ("iPhone SE", CGSize(width: 375, height: 667)),
        ]
        for device in sizes {
            let req = PendingPairingApproval(
                id: "pa_ax5",
                deviceName: "Guest iPad",
                method: "invite",
                source: "127.0.0.1 · Code 406038",
                requestedAt: 1,
                expiresAt: Int64(Date().addingTimeInterval(110).timeIntervalSince1970 * 1_000),
                keyThumbprint: "thumb"
            )
            let controller = present([req])
            let root = makeTestAppRoot()
            let anchor = UIViewController()
            anchor.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: device.size)
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            window.rootViewController = anchor
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }

            let presentation = PairingApprovalPresentation(controller: controller, root: root, anchor: anchor)
            presentation.update()
            presentation.anchorDidAppear()

            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                sheet(on: anchor)?.viewIfLoaded?.window != nil
            }, "\(device.name): sheet presented")
            let shown = try #require(sheet(on: anchor))
            shown.navigationController?.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.setNeedsUpdateProperties()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                shown.view.layoutIfNeeded()
                return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.expiry" }
            }, "\(device.name): expiry cell laid out")

            let approve = try #require(Self.button("pairing.approval.approve", in: shown.view))
            let deny = try #require(Self.button("pairing.approval.deny", in: shown.view))
            let approveRect = approve.convert(approve.bounds, to: nil)
            let denyRect = deny.convert(deny.bounds, to: nil)
            let sheetWidth = shown.view.bounds.width
            #expect(approveRect.maxY < denyRect.minY, "\(device.name): Approve sits above Deny")
            #expect(approveRect.width >= sheetWidth - 40, "\(device.name): Approve is full width")
            #expect(denyRect.width >= sheetWidth - 40, "\(device.name): Deny is full width")

            let barTop = approveRect.minY
            for id in ["pairing.approval.source", "pairing.approval.expiry"] {
                let cell = try #require(shown.collectionView.visibleCells.first { $0.accessibilityIdentifier == id })
                let rect = cell.convert(cell.bounds, to: nil)
                #expect(rect.maxY <= barTop, "\(device.name): \(id) (maxY=\(rect.maxY)) must fit above action bar (minY=\(barTop)) without scrolling")
            }
            _ = presentation
        }
    }

    @Test("At normal text, no fact row is cut in half at the action bar edge")
    func normalTextDoesNotClipAnyFactRowInHalf() async throws {
        let req = PendingPairingApproval(
            id: "pa_norm",
            deviceName: "RoamWalk-SE",
            method: "invite",
            source: "127.0.0.1 · Code 049441",
            requestedAt: 1,
            expiresAt: Int64(Date().addingTimeInterval(116).timeIntervalSince1970 * 1_000),
            keyThumbprint: "thumb"
        )
        let controller = present([req])
        let (anchor, window, presentation) = try await presentSheet(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sheet(on: anchor)?.viewIfLoaded?.window != nil
        })
        let shown = try #require(sheet(on: anchor))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            shown.view.layoutIfNeeded()
            return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.method" }
        })
        let approve = try #require(Self.button("pairing.approval.approve", in: shown.view))
        let barTop = approve.convert(approve.bounds, to: nil).minY - 10
        for id in ["pairing.approval.source", "pairing.approval.expiry", "pairing.approval.method", "pairing.approval.requested"] {
            guard let cell = shown.collectionView.visibleCells.first(where: { $0.accessibilityIdentifier == id }) else { continue }
            let rect = cell.convert(cell.bounds, to: nil)
            let isStraddling = rect.minY < barTop && rect.maxY > barTop + 1
            #expect(!isStraddling, "\(id) (minY=\(rect.minY), maxY=\(rect.maxY)) must not be cut in half at barTop=\(barTop)")
        }
        _ = presentation
    }

    @Test("A 64-character device name at AX5 on iPhone SE and live Dynamic Type changes keep code, expiry, and Approve above Deny visible without scrolling")
    func sixtyFourCharNameAtAX5OnSEAndLiveTextSizeChangeStayVisible() async throws {
        let deviceName = "Northstar Fieldwork Engineering Tablet Pro Thirteen Inch GenFour"
        #expect(deviceName.count == 64)
        let req = PendingPairingApproval(
            id: "pa_se_64",
            deviceName: deviceName,
            method: "invite",
            source: "127.0.0.1 · Code 406038",
            requestedAt: 1,
            expiresAt: Int64(Date().addingTimeInterval(110).timeIntervalSince1970 * 1_000),
            keyThumbprint: "thumb"
        )
        let seSize = CGSize(width: 375, height: 667)

        func verifyVisible(_ shown: PairingApprovalViewController, in window: UIWindow, label: String) throws {
            shown.view.layoutIfNeeded()
            shown.collectionView.layoutIfNeeded()
            let approve = try #require(Self.button("pairing.approval.approve", in: shown.view))
            let deny = try #require(Self.button("pairing.approval.deny", in: shown.view))
            let approveRect = approve.convert(approve.bounds, to: window)
            let denyRect = deny.convert(deny.bounds, to: window)
            #expect(approveRect.maxY < denyRect.minY, "\(label): Approve must sit above Deny")
            #expect(denyRect.maxY <= window.bounds.maxY + 1, "\(label): Deny must stay on screen")
            let barTop = approveRect.minY - 10
            let visibleTop = shown.collectionView.convert(
                CGRect(x: 0, y: shown.collectionView.adjustedContentInset.top, width: 1, height: 1),
                to: window
            ).minY
            for id in ["pairing.approval.source", "pairing.approval.expiry"] {
                let cell = try #require(
                    shown.collectionView.visibleCells.first { $0.accessibilityIdentifier == id },
                    "\(label): \(id) must be visible without scrolling"
                )
                let rect = cell.convert(cell.bounds, to: window)
                #expect(rect.minY >= visibleTop - 1, "\(label): \(id) top (\(rect.minY)) clipped above \(visibleTop)")
                #expect(rect.maxY <= barTop + 1, "\(label): \(id) bottom (\(rect.maxY)) pushed under barTop (\(barTop))")
            }
        }

        // Part 1: Opens directly at AX5 on iPhone SE with a 64-character device name.
        do {
            let controller = present([req])
            let root = makeTestAppRoot()
            let anchor = UIViewController()
            anchor.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: seSize)
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            window.rootViewController = anchor
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }

            let presentation = PairingApprovalPresentation(controller: controller, root: root, anchor: anchor)
            presentation.update()
            presentation.anchorDidAppear()

            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                sheet(on: anchor)?.viewIfLoaded?.window != nil
            })
            let shown = try #require(sheet(on: anchor))
            shown.navigationController?.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.setNeedsUpdateProperties()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                shown.view.layoutIfNeeded()
                return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.expiry" }
            })
            try verifyVisible(shown, in: window, label: "SE AX5 open")
            _ = presentation
        }

        // Part 2: Opens at normal (.large) on iPhone SE, then Dynamic Type changes live to AX5 while open.
        do {
            let controller = present([req])
            let root = makeTestAppRoot()
            let anchor = UIViewController()
            anchor.traitOverrides.preferredContentSizeCategory = .large
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: seSize)
            window.traitOverrides.preferredContentSizeCategory = .large
            window.rootViewController = anchor
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }

            let presentation = PairingApprovalPresentation(controller: controller, root: root, anchor: anchor)
            presentation.update()
            presentation.anchorDidAppear()

            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                sheet(on: anchor)?.viewIfLoaded?.window != nil
            })
            let shown = try #require(sheet(on: anchor))
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                shown.view.layoutIfNeeded()
                return shown.collectionView.visibleCells.contains { $0.accessibilityIdentifier == "pairing.approval.expiry" }
            })
            try verifyVisible(shown, in: window, label: "SE normal before live change")

            // Change Dynamic Type live to AX5 while the sheet stays open.
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            anchor.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.navigationController?.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            window.layoutIfNeeded()
            shown.updatePropertiesIfNeeded()
            shown.view.layoutIfNeeded()

            try verifyVisible(shown, in: window, label: "SE after live change to AX5")

            // Change Dynamic Type back to normal (.large) while the sheet stays open.
            window.traitOverrides.preferredContentSizeCategory = .large
            anchor.traitOverrides.preferredContentSizeCategory = .large
            shown.navigationController?.traitOverrides.preferredContentSizeCategory = .large
            shown.traitOverrides.preferredContentSizeCategory = .large
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            window.layoutIfNeeded()
            shown.updatePropertiesIfNeeded()
            shown.view.layoutIfNeeded()

            try verifyVisible(shown, in: window, label: "SE after live change back to normal")
            _ = presentation
        }
    }
}
