import Foundation
import Testing
import UIKit
@testable import Oppi

/// Settings > Voice & Dictation > Dictation Server over the real page, and the notice that leads
/// to it.
@Suite("Dictation Server page", .serialized)
@MainActor
struct DictationServerPageTests {
    private typealias Item = DictationServerViewController.Item

    private func show(_ store: DictationServerStore) throws -> (page: DictationServerViewController, window: UIWindow) {
        let page = DictationServerViewController(store: store, canScan: true)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        return (page, window)
    }

    private func cell(_ item: Item, _ page: DictationServerViewController) -> UICollectionViewCell? {
        page.view.layoutIfNeeded()
        return page.indexPath(for: item).flatMap { page.collectionView.cellForItem(at: $0) }
    }

    private func field(_ item: Item, _ page: DictationServerViewController) -> UITextField? {
        (cell(item, page) as? SSHTerminalTextFieldCell)?.textField
    }

    private func status(_ page: DictationServerViewController) -> String? {
        ((cell(.status, page) as? UICollectionViewListCell)?.contentConfiguration as? UIListContentConfiguration)?.secondaryText
    }

    @Test func aScannedCodeFillsTheFieldsAndSaveChecksIt() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        let (page, window) = try show(store)
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition { field(.address, page) != nil })
        #expect(page.indexPath(for: .status) == nil)
        #expect(page.indexPath(for: .model) != nil, "the models are offered before a server is saved")

        let scanner = page.makeScanner(availabilityOverride: .unsupported)
        guard case .reject = scanner.handleScannedPayload("https://example.com/menu") else {
            Issue.record("a web address is no server's code")
            return
        }
        let code = #"{"base_url":"\#(standIn.url.absoluteString)","api_key":"\#(DictationServerStandIn.key)","model":"ignored"}"#
        #expect(scanner.handleScannedPayload(code) == .accept)
        #expect(await waitForMainActorCondition { field(.address, page)?.text == standIn.url.absoluteString })
        #expect(field(.key, page)?.text == DictationServerStandIn.key)
        #expect(field(.key, page)?.isSecureTextEntry == true)
        #expect(store.server == nil, "nothing is kept before Save")
        #expect(standIn.requests.isEmpty, "and nothing is sent")

        page.save()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { status(page) == "Works" })
        #expect(store.server?.model == nil)
        #expect(field(.key, page)?.text?.isEmpty == true, "the saved key is not shown")
        let row = try #require(cell(.model, page)?.accessibilityElements?.first as? UIButton)
        #expect(row.accessibilityValue == "Server\u{2019}s Choice")
        #expect(KitMenuRow.actions(of: row).map(\.title) == ["Server\u{2019}s Choice", "made-up-live", "made-up-whole"])
        try KitMenuRow.choose("made-up-live", in: row)
        #expect(store.server?.model == "made-up-live")
        #expect(store.server?.recordingModel == nil)
    }

    @Test func withoutAListTheModelIsTyped() async throws {
        let standIn = try await DictationServerStandIn.start(.init(models: nil, needsModel: true))
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        try store.save(standIn.entry)
        let (page, window) = try show(store)
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { status(page) == "Needs a Model" })
        let model = try #require(field(.model, page))
        model.text = "made-up-live"
        model.sendActions(for: .editingChanged)
        #expect(store.server?.model == nil, "not while it is typed")
        page.textFieldDidEndEditing(model)
        #expect(store.server?.model == "made-up-live")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { status(page) == "Works" })
    }

    @Test func anotherAddressAsksBeforeItReplacesTheServer() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        try store.save(standIn.entry)
        let (page, window) = try show(store)
        defer { hideTestWindow(window) }
        page.paste("not an address")
        #expect(await waitForMainActorCondition { page.indexPath(for: .problem) != nil })
        page.paste("https://speech.example.com")
        #expect(await waitForMainActorCondition { page.indexPath(for: .problem) == nil })
        page.save()
        #expect(await waitForMainActorCondition { page.presentedViewController is UIAlertController })
        #expect(page.presentedViewController?.title == "Replace 127.0.0.1?")
        #expect(store.server?.url == standIn.url)
        page.dismiss(animated: false)
    }

    @Test func theNoticeForAServerOffersItsPageInsteadOfRetry() throws {
        let notice = ComposerDictationFailureView()
        var opened = 0
        var retried = 0
        notice.onOpenServer = { opened += 1 }
        notice.onRetry = { retried += 1 }
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let take = VoiceCaptureTakeIdentity(requestID: 1, composerGeneration: 1)
        func action() throws -> UIButton {
            try #require(Self.descendants(of: notice).compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier?.hasPrefix("composer.dictationFailure.") == true
                    && $0.accessibilityIdentifier != "composer.dictationFailure.dismiss"
            })
        }
        notice.apply(VoiceCaptureFailure(take: take, source: "inline", message: "Needs a model.", kind: .dictationServer), colors: colors)
        #expect(try action().accessibilityLabel == "Open Dictation Server")
        try action().sendActions(for: .touchUpInside)
        #expect((opened, retried) == (1, 0))
        notice.apply(VoiceCaptureFailure(take: take, source: "inline", message: "Stopped."), colors: colors)
        #expect(try action().accessibilityIdentifier == "composer.dictationFailure.retry")
        try action().sendActions(for: .touchUpInside)
        #expect((opened, retried) == (1, 1))
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
