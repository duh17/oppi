import Foundation
import Testing
import UIKit
@testable import Oppi

/// Settings > Privacy & Security: the changes that guard themselves. Changing or
/// turning off an active App Lock, and turning Confirm New Servers off while App
/// Lock is on, ask for device authentication first; a refusal leaves the setting
/// where it was.
@Suite("Settings Privacy page", .serialized)
@MainActor
struct SettingsPrivacyPageTests {
    @MainActor
    private final class Prompts {
        var reasons: [String] = []
        var outcome: DeviceOwnerAuthentication.Outcome = .success
    }

    private struct Harness {
        let page: SettingsPrivacyViewController
        let appLock: AppLockService
        let prompts: Prompts
        let window: UIWindow
        let defaults: UserDefaults
        let originalConfirm: Bool
    }

    /// Privacy & Security in a navigation stack over the real app root, tall enough that every row is on screen,
    /// with the Phone Tools preference kept as it was before the test.
    private struct RowHarness {
        let page: SettingsPrivacyViewController
        let navigation: UINavigationController
        let window: UIWindow
        let originalPhoneTools: Any?
    }

    private func makeRowHarness() throws -> RowHarness {
        let root = makeTestAppRoot()
        let page = SettingsPrivacyViewController(root: root)
        // As `SettingsRootViewController` does for the pages it pushes.
        page.traitOverrides.appRootEnvironment = root
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 2400)
        window.traitOverrides.appRootEnvironment = root
        let navigation = UINavigationController(rootViewController: page)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        return RowHarness(
            page: page,
            navigation: navigation,
            window: window,
            originalPhoneTools: UserDefaults.standard.object(forKey: AppPreferenceStore.PhoneTools.enabledKey)
        )
    }

    private func finish(_ harness: RowHarness) {
        if let original = harness.originalPhoneTools {
            UserDefaults.standard.set(original, forKey: AppPreferenceStore.PhoneTools.enabledKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AppPreferenceStore.PhoneTools.enabledKey)
        }
        hideTestWindow(harness.window)
    }

    private func makeHarness(timeout: AppLockTimeout, available: Bool = true) throws -> Harness {
        let defaults = try #require(UserDefaults(suiteName: "SettingsPrivacyPageTests-\(UUID().uuidString)"))
        AppLockSettings.setTimeout(timeout, in: defaults)
        let prompts = Prompts()
        let appLock = AppLockService(
            defaults: defaults,
            availability: { available ? .available : .noPasscode },
            method: { .faceID },
            authenticator: { reason, _ in
                prompts.reasons.append(reason)
                return prompts.outcome
            },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        let page = SettingsPrivacyViewController(root: makeTestAppRoot(), appLock: appLock)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        window.rootViewController = page
        window.makeKeyAndVisible()
        return Harness(
            page: page,
            appLock: appLock,
            prompts: prompts,
            window: window,
            defaults: defaults,
            originalConfirm: BiometricService.shared.isEnabled
        )
    }

    private func finish(_ harness: Harness) {
        BiometricService.shared.isEnabled = harness.originalConfirm
        harness.window.isHidden = true
        harness.window.rootViewController = nil
    }

    @Test("Turning App Lock on asks nothing; changing it afterwards asks first")
    func appLockChangesAskOnceItIsOn() async throws {
        let h = try makeHarness(timeout: .off)
        defer { finish(h) }

        await h.page.changeAppLock(to: .fiveMinutes).value
        #expect(h.appLock.timeout == .fiveMinutes)
        #expect(h.prompts.reasons.isEmpty)

        await h.page.changeAppLock(to: .immediately).value
        #expect(h.appLock.timeout == .immediately)
        #expect(h.prompts.reasons == ["Change App Lock"])
    }

    @Test("A cancelled prompt keeps the App Lock timeout, so turning it off needs the person")
    func cancelledPromptKeepsAppLock() async throws {
        let h = try makeHarness(timeout: .fiveMinutes)
        defer { finish(h) }
        h.prompts.outcome = .cancelled

        await h.page.changeAppLock(to: .off).value

        #expect(h.appLock.timeout == .fiveMinutes)
        #expect(h.prompts.reasons == ["Change App Lock"])
    }

    @Test("Confirm New Servers turns off at once with App Lock off, and asks first with it on")
    func confirmNewServersAsksOnlyWhenAppLockIsOn() async throws {
        let h = try makeHarness(timeout: .off)
        defer { finish(h) }
        BiometricService.shared.isEnabled = true

        await h.page.changeConfirmNewServers(to: false).value
        #expect(!BiometricService.shared.isEnabled)
        #expect(h.prompts.reasons.isEmpty)

        // Turning it on never asks, even with App Lock on.
        h.appLock.setTimeout(.oneMinute)
        await h.page.changeConfirmNewServers(to: true).value
        #expect(BiometricService.shared.isEnabled)
        #expect(h.prompts.reasons.isEmpty)

        h.prompts.outcome = .failed
        await h.page.changeConfirmNewServers(to: false).value
        #expect(BiometricService.shared.isEnabled, "a failed prompt must keep Confirm New Servers on")
        #expect(h.prompts.reasons == ["Turn off Confirm New Servers"])

        h.prompts.outcome = .success
        await h.page.changeConfirmNewServers(to: false).value
        #expect(!BiometricService.shared.isEnabled)
    }

    @Test("Without a device passcode the App Lock row keeps its timeout, cannot open, and says why")
    func appLockIsUnavailableWithoutAPasscode() async throws {
        let h = try makeHarness(timeout: .fiveMinutes, available: false)
        defer { finish(h) }
        #expect(await waitForMainActorCondition { Self.appLockButton(in: h.page) != nil })
        let button = try #require(Self.appLockButton(in: h.page))
        #expect(button.accessibilityIdentifier == "settings.appLock")
        #expect(!button.isEnabled)
        #expect(button.accessibilityValue == AppLockTimeout.fiveMinutes.title, "App Lock is still on")
        #expect(SettingsPrivacyCopy.appLockFooter(
            timeout: .fiveMinutes, isAvailable: false, method: .faceID, deviceName: "iPhone"
        ) == "App Lock is on, but this iPhone has no passcode. Oppi stays locked until you set one in iOS Settings.")
    }

    @Test("Without a device passcode a change is refused and the stored timeout stays")
    func changingAppLockWithoutAPasscodeKeepsTheTimeout() async throws {
        let h = try makeHarness(timeout: .fiveMinutes, available: false)
        defer { finish(h) }
        h.prompts.outcome = .unavailable

        await h.page.changeAppLock(to: .off).value

        #expect(h.prompts.reasons == ["Change App Lock"], "turning App Lock off always asks")
        #expect(h.appLock.timeout == .fiveMinutes)
        #expect(AppLockSettings.timeout(in: h.defaults) == .fiveMinutes)
        #expect(h.appLock.isLocked)
    }

    @Test("Privacy & Security lists Phone Tools, whose value is the switch: On or Off")
    func phoneToolsRowShowsTheSwitch() async throws {
        let h = try makeRowHarness()
        defer { finish(h) }
        UserDefaults.standard.set(true, forKey: AppPreferenceStore.PhoneTools.enabledKey)
        h.page.setNeedsUpdateProperties()

        #expect(await RowProbe.waitForRow("settings.privacy.phoneTools", in: h.page.view), "Privacy & Security has the Phone Tools row")
        let row = try #require(RowProbe.row("settings.privacy.phoneTools", in: h.page.view) as? UIButton)
        #expect(row.accessibilityLabel == "Phone Tools")
        #expect(row.accessibilityValue == "On")
        #expect(RowProbe.texts(in: "settings.privacy.phoneTools", of: h.page.view) == ["Phone Tools", "On"])

        UserDefaults.standard.set(false, forKey: AppPreferenceStore.PhoneTools.enabledKey)
        h.page.setNeedsUpdateProperties()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (RowProbe.row("settings.privacy.phoneTools", in: h.page.view) as? UIButton)?.accessibilityValue == "Off"
        }, "the row says Off once the switch is off")
    }

    @Test("A tap on the Phone Tools row opens the Phone page")
    func phoneToolsRowOpensThePhonePage() async throws {
        let h = try makeRowHarness()
        defer { finish(h) }
        #expect(await RowProbe.waitForRow("settings.privacy.phoneTools", in: h.page.view))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            h.navigation.transitionCoordinator == nil
        }, "the page finished appearing before the tap")
        #expect(AppRootEnvironment.near(h.page) != nil, "the page finds the app root above it")
        let row = try #require(RowProbe.row("settings.privacy.phoneTools", in: h.page.view) as? UIControl)

        row.sendActions(for: .touchUpInside)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            h.navigation.topViewController is SettingsPhoneToolsViewController
        }, "the row opens the Phone page")
        #expect(h.navigation.topViewController?.title == "Phone")
    }

    private static func appLockButton(in page: SettingsPrivacyViewController) -> UIButton? {
        page.view.layoutIfNeeded()
        return page.indexPath(for: .appLock)
            .flatMap { page.collectionView.cellForItem(at: $0) }?
            .accessibilityElements?.first as? UIButton
    }
}
