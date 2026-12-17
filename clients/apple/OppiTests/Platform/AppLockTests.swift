import Foundation
import LocalAuthentication
import Synchronization
import Testing
import UserNotifications
@testable import Oppi

// MARK: - State machine

/// Times are seconds on the monotonic clock (`AppLockClock`).
@Suite("AppLockMachine")
struct AppLockMachineTests {
    private let t0: TimeInterval = 10_000

    @Test func coldLaunchLocksWheneverAppLockIsConfiguredOn() {
        #expect(AppLockMachine(timeout: .fiveMinutes, isAvailable: true).isLocked)
        #expect(AppLockMachine(timeout: .immediately, isAvailable: true).isLocked)
        #expect(!AppLockMachine(timeout: .off, isAvailable: true).isLocked)
        // No device passcode: App Lock is still on, so the app is still locked
        // and the cover asks for a passcode to be set.
        var noPasscode = AppLockMachine(timeout: .fiveMinutes, isAvailable: false)
        #expect(noPasscode.isEnabled)
        #expect(noPasscode.isLocked)
        #expect(noPasscode.requiresUnlock(at: t0))
        let prompt = noPasscode.takeAutoPrompt()
        #expect(!prompt, "nothing can authenticate, so no Face ID prompt")
    }

    @Test(arguments: [
        (AppLockTimeout.oneMinute, 60.0),
        (AppLockTimeout.fiveMinutes, 300.0),
        (AppLockTimeout.fifteenMinutes, 900.0),
    ])
    func timedLockIsDueExactlyAtTheTimeout(timeout: AppLockTimeout, seconds: TimeInterval) {
        var early = unlocked(timeout)
        early.didEnterBackground(at: t0)
        #expect(!early.isLocked, "timed values do not lock while backgrounding")
        early.didBecomeActive(at: t0 + seconds - 0.001)
        #expect(!early.isLocked)

        var due = unlocked(timeout)
        due.didEnterBackground(at: t0)
        due.didBecomeActive(at: t0 + seconds)
        #expect(due.isLocked)
    }

    @Test func aWallClockSetBackCannotExtendTheTimeout() {
        // Backgrounded at 10:00 with 5 minutes; at 10:20 the user sets the
        // clock to 10:02. The machine only sees monotonic time, which counted
        // the full 20 minutes.
        var machine = unlocked(.fiveMinutes)
        machine.didEnterBackground(at: t0)
        machine.didBecomeActive(at: t0 + 20 * 60)
        #expect(machine.isLocked)
    }

    @Test func immediatelyLocksAsTheAppBackgrounds() {
        var machine = unlocked(.immediately)
        let generation = machine.scopedUnlockGeneration

        machine.didEnterBackground(at: t0)

        #expect(machine.isLocked, "locked before the app-switcher snapshot")
        #expect(machine.scopedUnlockGeneration == generation + 1)
    }

    @Test func offNeverLocksButEndsScopedUnlocksOnEveryBackground() {
        var machine = AppLockMachine(timeout: .off, isAvailable: true)
        let generation = machine.scopedUnlockGeneration

        machine.didEnterBackground(at: t0)
        machine.didBecomeActive(at: t0 + 3_600)
        machine.didEnterBackground(at: t0 + 3_700)
        machine.didBecomeActive(at: t0 + 3_701)

        #expect(!machine.isLocked)
        #expect(machine.scopedUnlockGeneration == generation + 2)
    }

    @Test func scopedUnlocksSurviveABackgroundShorterThanTheTimeout() {
        var machine = unlocked(.fiveMinutes)
        let generation = machine.scopedUnlockGeneration

        machine.didEnterBackground(at: t0)
        machine.didBecomeActive(at: t0 + 30)

        #expect(!machine.isLocked)
        #expect(machine.scopedUnlockGeneration == generation)
    }

    @Test func inactiveWithoutBackgroundNeverLocks() {
        // Control Center, the app switcher, or the Face ID sheet: inactive -> active.
        var machine = unlocked(.immediately)
        machine.didBecomeActive(at: t0 + 10_000)
        #expect(!machine.isLocked)
    }

    @Test func timeoutCountsFromTheFirstBackgroundAcrossScenes() {
        // iPad: a second background report must not restart the timer.
        var machine = unlocked(.oneMinute)
        machine.didEnterBackground(at: t0)
        machine.didEnterBackground(at: t0 + 50)
        machine.didBecomeActive(at: t0 + 60)
        #expect(machine.isLocked)
    }

    @Test func dueLockIsVisibleToIntentsBeforeTheAppForegrounds() {
        var machine = unlocked(.oneMinute)
        machine.didEnterBackground(at: t0)

        #expect(!machine.requiresUnlock(at: t0 + 59))
        #expect(machine.requiresUnlock(at: t0 + 61))
        #expect(!machine.isLocked, "the cover state itself changes only on foreground")
    }

    @Test func autoPromptHappensOncePerLock() {
        var machine = AppLockMachine(timeout: .fiveMinutes, isAvailable: true)
        let firstPrompt = machine.takeAutoPrompt()
        let repeatPrompt = machine.takeAutoPrompt()
        #expect(firstPrompt)
        #expect(!repeatPrompt)

        let beganAfterPrompt = machine.beginUnlock()
        #expect(beganAfterPrompt)
        machine.finishUnlock(.cancelled)
        let promptAfterCancel = machine.takeAutoPrompt()
        #expect(machine.isLocked)
        #expect(!promptAfterCancel, "after a cancel the cover waits for the Unlock button")

        let beganRetry = machine.beginUnlock()
        #expect(beganRetry)
        machine.finishUnlock(.success)
        machine.didEnterBackground(at: t0)
        machine.didBecomeActive(at: t0 + 300)
        let promptAfterRelock = machine.takeAutoPrompt()
        #expect(promptAfterRelock, "a new lock prompts again")
    }

    @Test func turningOffUnlocksAndLosingThePasscodeKeepsTheAppLocked() {
        var off = AppLockMachine(timeout: .fiveMinutes, isAvailable: true)
        off.setTimeout(.off)
        #expect(!off.isLocked)

        var noPasscode = AppLockMachine(timeout: .fiveMinutes, isAvailable: true)
        let began = noPasscode.beginUnlock()
        #expect(began)
        noPasscode.finishUnlock(.unavailable)
        #expect(!noPasscode.isAvailable)
        #expect(noPasscode.isLocked, "an unavailable attempt never opens the app")
        #expect(noPasscode.isEnabled, "App Lock stays configured on")
        #expect(noPasscode.requiresUnlock(at: t0))
    }

    @Test func settingAPasscodeLaterLetsTheWaitingPromptRun() {
        var machine = AppLockMachine(timeout: .fiveMinutes, isAvailable: false)
        machine.setAvailable(true)

        let prompt = machine.takeAutoPrompt()
        #expect(prompt, "the pending prompt runs once the device can authenticate")
        #expect(machine.isLocked)
    }

    private func unlocked(_ timeout: AppLockTimeout) -> AppLockMachine {
        var machine = AppLockMachine(timeout: timeout, isAvailable: true)
        if machine.beginUnlock() {
            machine.finishUnlock(.success)
        }
        return machine
    }
}

// MARK: - Service

@MainActor
@Suite("AppLockService")
struct AppLockServiceTests {
    @Test func authFailureStaysLockedAndRetryUnlocks() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.failed, .cancelled, .success])

        #expect(await harness.service.unlock() == false)
        #expect(harness.service.isLocked)
        #expect(harness.service.unlockFailed)

        #expect(await harness.service.unlock() == false)
        #expect(harness.service.isLocked)
        #expect(!harness.service.unlockFailed, "a cancel is not reported as a failure")

        #expect(await harness.service.unlock())
        #expect(!harness.service.isLocked)
        #expect(harness.authenticator.calls == 3)
    }

    @Test func aLocalAuthenticationGlitchKeepsTheAppLocked() async {
        // Any other LocalAuthentication error keeps the app locked.
        let glitch = Harness(timeout: .fiveMinutes, outcomes: [.failed], availability: .unavailable)
        #expect(glitch.service.isLocked)
        glitch.service.refreshAvailability()
        #expect(await glitch.service.sceneDidBecomeActive()?.value == false)
        #expect(glitch.service.isLocked)
        #expect(await glitch.service.authorizeProtectedAction(reason: "Remove") == false)
    }

    @Test func aMissingPasscodeStartsLockedAndRefusesEverything() async {
        // App Lock is configured on, so it gates even though nothing on this
        // device can unlock it yet: the cover asks for a passcode instead.
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.unavailable], availability: .noPasscode)

        #expect(harness.service.isEnabled)
        #expect(!harness.service.isAvailable)
        #expect(harness.service.isLocked)
        #expect(harness.service.requiresUnlock())
        #expect(harness.service.sceneDidBecomeActive() == nil, "no Face ID prompt without a passcode")
        #expect(await harness.service.unlock() == false)
        #expect(harness.service.isLocked)
        #expect(await harness.service.authorizeProtectedAction(reason: "Remove") == false)
        #expect(harness.service.isLocked)
    }

    @Test func anUnavailableUnlockLeavesTheAppLocked() async {
        // The passcode was removed while the locked app was in the background.
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.unavailable])

        #expect(await harness.service.unlock() == false)

        #expect(harness.service.isLocked)
        #expect(!harness.service.isAvailable)
        #expect(harness.service.isEnabled, "App Lock stays configured on")
        #expect(harness.service.requiresUnlock())
    }

    @Test func coldLaunchAutoPromptsOnceAndCancelDoesNotLoop() async {
        let harness = Harness(timeout: .immediately, outcomes: [.cancelled])

        let prompt = harness.service.sceneDidBecomeActive()
        #expect(await prompt?.value == false)
        // The cancelled sheet makes the scene active again.
        #expect(harness.service.sceneDidBecomeActive() == nil)

        #expect(harness.service.isLocked)
        #expect(harness.authenticator.calls == 1)
    }

    @Test func systemAuthSheetTransitionsDoNotObscureOrRelock() async {
        let harness = Harness(timeout: .immediately, outcomes: [.success])
        var obscuredDuringSheet: Bool?
        var promptStartedDuringSheet: Bool?
        harness.authenticator.duringPrompt = {
            // The Face ID / passcode sheet: scene inactive, then active again.
            obscuredDuringSheet = harness.service.obscuresInactiveScenes
            promptStartedDuringSheet = harness.service.sceneDidBecomeActive() != nil
        }

        let prompt = harness.service.sceneDidBecomeActive()
        #expect(await prompt?.value == true)
        #expect(harness.service.sceneDidBecomeActive() == nil)

        #expect(obscuredDuringSheet == false)
        #expect(promptStartedDuringSheet == false)
        #expect(!harness.service.isLocked)
        #expect(harness.authenticator.calls == 1)
        #expect(harness.service.obscuresInactiveScenes, "after the sheet, inactive obscures again")
    }

    @Test func returningAfterTheTimeoutLocksAndPrompts() async {
        let harness = Harness(timeout: .oneMinute, outcomes: [.success, .success])
        #expect(await harness.service.unlock())

        harness.service.appDidEnterBackground()
        harness.clock.monotonic += 30
        #expect(harness.service.sceneDidBecomeActive() == nil)
        #expect(!harness.service.isLocked)

        harness.service.appDidEnterBackground()
        harness.clock.monotonic += 60
        let prompt = harness.service.sceneDidBecomeActive()
        #expect(harness.service.isLocked)
        #expect(await prompt?.value == true)
        #expect(harness.authenticator.calls == 2)
    }

    @Test func coverAndForegroundIntentShareOneAuthentication() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        harness.authenticator.suspends = true

        let cover = harness.service.sceneDidBecomeActive()
        let intent = Task { await harness.service.unlock() }
        await harness.authenticator.waitForPrompt()
        harness.authenticator.resume()

        #expect(await cover?.value == true)
        #expect(await intent.value == true)
        #expect(harness.authenticator.calls == 1)
    }

    @Test func turningAppLockOnClearsContentShownWhileItWasOff() {
        let harness = Harness(timeout: .off, outcomes: [])
        harness.service.setTimeout(.fiveMinutes)
        #expect(harness.turnedOn == 1)
        harness.service.setTimeout(.fifteenMinutes)
        #expect(harness.turnedOn == 1, "changing the timeout is not turning it on")
        harness.service.setTimeout(.off)
        harness.service.setTimeout(.immediately)
        #expect(harness.turnedOn == 2)
    }

    @Test func onlyTheLatestLinkWaitsAndOnlyForASuccessfulUnlock() async {
        let harness = Harness(timeout: .oneMinute, outcomes: [.success, .cancelled, .success])
        var handled: [String] = []

        // Locked at cold launch: the latest request wins.
        harness.service.performWhenUnlocked { handled.append("oppi://connect") }
        harness.service.performWhenUnlocked { handled.append("notification tap") }
        #expect(handled.isEmpty)
        #expect(await harness.service.unlock())
        #expect(handled == ["notification tap"])

        // Unlocked: runs at once.
        harness.service.performWhenUnlocked { handled.append("in-app link") }
        #expect(handled.count == 2)

        // Lock due while backgrounded; a link opens Oppi before it activates.
        harness.service.appDidEnterBackground()
        harness.clock.monotonic += 61
        harness.service.performWhenUnlocked { handled.append("oppi://session") }
        _ = harness.service.sceneDidBecomeActive()
        #expect(await harness.service.unlock() == false, "cancelled")
        #expect(await harness.service.unlock())
        #expect(handled.count == 2, "a cancelled unlock drops the waiting link")
    }

    @Test func goingToTheBackgroundDropsTheWaitingLink() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        var handled = false
        harness.service.performWhenUnlocked { handled = true }

        harness.service.appDidEnterBackground()
        #expect(await harness.service.unlock())

        #expect(!handled)
    }

    @Test func protectedActionsAskOnlyWhileAppLockIsOn() async {
        let off = Harness(timeout: .off, outcomes: [])
        #expect(await off.service.authorizeProtectedAction(reason: "Remove"))
        #expect(off.authenticator.calls == 0)

        let on = Harness(timeout: .fiveMinutes, outcomes: [.success, .cancelled])
        #expect(await on.service.unlock())
        #expect(await on.service.authorizeProtectedAction(reason: "Remove") == false)
        #expect(on.authenticator.calls == 2)
    }

    @Test func relockEndsAKeptSSHApproval() async {
        let purpose = SSHApprovalCache.Purpose.savedPassword(account: "app-lock-test")
        let harness = Harness(timeout: .immediately, outcomes: [.success])
        #expect(await harness.service.unlock())
        harness.approvals.store(LAContext(), for: purpose)
        // Unlocking and being active again keep it, and the unlock's own approval.
        #expect(harness.approvals.context(for: purpose) != nil)
        #expect(harness.approvals.context(for: .appUnlock) != nil)
        harness.service.appDidEnterBackground() // Immediately: locks as the app backgrounds.
        #expect(harness.service.isLocked)
        #expect(harness.approvals.context(for: purpose) == nil)
        #expect(harness.approvals.context(for: .deviceKeySigning) == nil, "the unlock's approval ends with the lock")
    }

    /// Unlocking Oppi is the person's approval for a terminal sign-in: the
    /// device key and any saved password sign in within the window without a
    /// second Face ID, Touch ID, or passcode prompt.
    @Test func anUnlockApprovesTheNextSSHSignIn() async throws {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        #expect(await harness.service.unlock())
        let evaluated = try #require(harness.authenticator.contexts.first)
        #expect(evaluated.interactionNotAllowed, "a kept approval can never prompt")

        let prompts = PromptCount()
        for purpose in [SSHApprovalCache.Purpose.deviceKeySigning, .savedPassword(account: "host-a")] {
            let used = try await harness.approvals.approved(
                for: purpose,
                evaluate: { _ in prompts.add() },
                use: { $0 }
            )
            #expect(used === evaluated, "signs with the context App Lock evaluated")
        }
        #expect(prompts.value == 0)
    }

    @Test func anUnlockThatDidNotSucceedApprovesNothing() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.cancelled, .failed])
        #expect(await harness.service.unlock() == false)
        #expect(await harness.service.unlock() == false)
        #expect(harness.approvals.context(for: .deviceKeySigning) == nil)
    }

    /// Oppi left the foreground while the unlock was still finishing. A timed
    /// timeout does not lock yet, but the unlock keeps no approval: the next
    /// sign-in asks.
    @Test func anUnlockFinishingAfterOppiLeftKeepsNoApproval() async throws {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        harness.authenticator.suspends = true
        let unlock = Task { await harness.service.unlock() }
        await harness.authenticator.waitForPrompt()
        harness.service.appDidEnterBackground()
        harness.authenticator.resume()
        #expect(await unlock.value)

        let prompts = PromptCount()
        _ = try await harness.approvals.approved(
            for: .deviceKeySigning, evaluate: { _ in prompts.add() }, use: { _ in 1 }
        )
        #expect(prompts.value == 1)
    }

    /// App Lock locked or covered Oppi while the person was still unlocking
    /// (`invalidateAll`): the unlock opens Oppi but approves no sign-in.
    @Test func anUnlockSpanningACoverDoesNotApproveASignIn() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        let approvals = harness.approvals
        harness.authenticator.duringPrompt = { approvals.invalidateAll() }
        #expect(await harness.service.unlock())
        #expect(harness.approvals.context(for: .deviceKeySigning) == nil)
    }

    @Test func launchBeforeFirstUnlockStartsLockedOnceTheStoredTimeoutIsReadable() async {
        // The App Group value was unreadable at launch and read as off.
        let harness = Harness(timeout: .off, outcomes: [.success], protectedDataAvailable: false)
        #expect(!harness.service.isEnabled)
        AppLockSettings.setTimeout(.fiveMinutes, in: harness.defaults)
        harness.protectedData.available = true

        let prompt = harness.service.sceneDidBecomeActive()

        #expect(harness.service.timeout == .fiveMinutes)
        #expect(harness.service.isLocked)
        #expect(harness.service.requiresUnlock())
        #expect(prompt != nil, "starts locked with the automatic unlock prompt, like a cold launch")
        #expect(await prompt?.value == true)
        #expect(harness.authenticator.calls == 1)
    }

    @Test func intentGateSeesAppLockBeforeAnySceneBecomesActive() {
        let harness = Harness(timeout: .off, outcomes: [], protectedDataAvailable: false)
        AppLockSettings.setTimeout(.immediately, in: harness.defaults)
        #expect(!harness.service.requiresUnlock(), "protected data is still unavailable")

        harness.protectedData.available = true

        #expect(harness.service.requiresUnlock())
        #expect(harness.service.isLocked)
    }

    @Test func protectedActionsRefreshTheStoredTimeoutFirst() async {
        // Stored App Lock was unreadable at launch and read as off. The first
        // protected action after the data is available still prompts.
        let harness = Harness(timeout: .off, outcomes: [.cancelled], protectedDataAvailable: false)
        AppLockSettings.setTimeout(.fiveMinutes, in: harness.defaults)
        harness.protectedData.available = true

        #expect(await harness.service.authorizeProtectedAction(reason: "Remove") == false)

        #expect(harness.service.isEnabled)
        #expect(harness.authenticator.calls == 1)
    }

    @Test func startupRefreshMakesIsEnabledTrueBeforeAnyEntryPointRuns() {
        // Readers of isEnabled (local ask notifications, scoped locks) run
        // during startup, before any scene or intent calls the machine.
        let harness = Harness(timeout: .off, outcomes: [], protectedDataAvailable: false)
        AppLockSettings.setTimeout(.fiveMinutes, in: harness.defaults)
        #expect(!harness.service.isEnabled)

        harness.protectedData.available = true
        harness.service.refreshStoredTimeoutAfterProtectedData()

        #expect(harness.service.isEnabled)
        #expect(harness.service.timeout == .fiveMinutes)
    }

    @Test func startupRefreshKeepsScopedUnlocksFromBecomingValidAgain() {
        let harness = Harness(timeout: .off, outcomes: [], protectedDataAvailable: false)
        harness.service.appDidEnterBackground()
        harness.service.appDidEnterBackground()
        let before = harness.service.scopedUnlockGeneration
        AppLockSettings.setTimeout(.fiveMinutes, in: harness.defaults)
        harness.protectedData.available = true

        harness.service.refreshStoredTimeoutAfterProtectedData()

        #expect(harness.service.scopedUnlockGeneration == before + 1)
    }

    @Test func normalLaunchDoesNotReadTheStoredTimeoutAgain() {
        let harness = Harness(timeout: .off, outcomes: [])
        AppLockSettings.setTimeout(.fiveMinutes, in: harness.defaults)

        _ = harness.service.sceneDidBecomeActive()

        #expect(!harness.service.isEnabled)
        #expect(!harness.service.requiresUnlock())
    }

    @Test func timeoutPersistsInTheStoreTheShareExtensionReads() {
        let harness = Harness(timeout: .off, outcomes: [])
        harness.service.setTimeout(.fifteenMinutes)
        #expect(AppLockSettings.timeout(in: harness.defaults) == .fifteenMinutes)
        #expect(AppLockService(defaults: harness.defaults, availability: { .available }).timeout == .fifteenMinutes)
    }
}

// MARK: - Out-of-app entry points

@MainActor
@Suite("App Lock intent gate")
struct AppLockIntentGateTests {
    @Test func dueLockUnlocksInTheAppBeforeAnyWork() async {
        let harness = Harness(timeout: .oneMinute, outcomes: [.success, .cancelled, .success])
        #expect(await harness.service.unlock())
        harness.service.appDidEnterBackground()
        harness.clock.monotonic += 61

        var events: [String] = []
        harness.authenticator.duringPrompt = { events.append("auth") }
        let cancelled = await AppLockIntentGate.unlockIfNeeded(
            service: harness.service,
            continueInForeground: { events.append("foreground") },
            waitUntilActive: {}
        )
        if cancelled { events.append("work") }
        #expect(!cancelled, "a cancelled unlock must not create a session")
        #expect(events == ["foreground", "auth"])

        let unlocked = await AppLockIntentGate.unlockIfNeeded(
            service: harness.service,
            continueInForeground: { events.append("foreground") },
            waitUntilActive: {}
        )
        if unlocked { events.append("work") }
        #expect(events == ["foreground", "auth", "foreground", "auth", "work"])
    }

    @Test func insideTheTimeoutIntentsBehaveAsUnlocked() async {
        let harness = Harness(timeout: .fiveMinutes, outcomes: [.success])
        #expect(await harness.service.unlock())
        harness.service.appDidEnterBackground()
        harness.clock.monotonic += 120

        var cameForward = false
        let allowed = await AppLockIntentGate.unlockIfNeeded(
            service: harness.service,
            continueInForeground: { cameForward = true },
            waitUntilActive: {}
        )

        #expect(allowed)
        #expect(!cameForward)
        #expect(harness.authenticator.calls == 1, "only the initial unlock prompted")
    }

    @Test func refusingToComeForwardSendsNothing() async {
        let harness = Harness(timeout: .immediately, outcomes: [])
        struct Refused: Error {}
        let allowed = await AppLockIntentGate.unlockIfNeeded(
            service: harness.service,
            continueInForeground: { throw Refused() },
            waitUntilActive: {}
        )
        #expect(!allowed)
        #expect(harness.authenticator.calls == 0)
    }

    @Test func aRefusalOnAPasscodeLessDeviceSaysToSetOne() async {
        let noPasscode = Harness(timeout: .fiveMinutes, outcomes: [], availability: .noPasscode)
        let allowed = await AppLockIntentGate.unlockIfNeeded(
            service: noPasscode.service,
            continueInForeground: {},
            waitUntilActive: {}
        )
        #expect(!allowed, "no passcode: the unlock can never succeed")
        #expect(
            AppLockIntentGate.refusalDialog(service: noPasscode.service)
                == String(localized: "Set a device passcode in iOS Settings to unlock Oppi. Nothing was sent.")
        )

        let cancelled = Harness(timeout: .fiveMinutes, outcomes: [.cancelled])
        #expect(
            await !AppLockIntentGate.unlockIfNeeded(
                service: cancelled.service,
                continueInForeground: {},
                waitUntilActive: {}
            )
        )
        #expect(AppLockIntentGate.refusalDialog(service: cancelled.service) == AppLockIntentGate.lockedDialog)
    }

    @Test func aRefusedScopeOnAPasscodeLessDeviceSaysToSetOne() {
        // Opening Oppi cannot unlock the workspace without a passcode, so the
        // intent says how out instead of sending the person on a dead trip.
        let noPasscode = Harness(timeout: .fiveMinutes, outcomes: [.unavailable], availability: .noPasscode)
        #expect(AppLockIntentGate.scopeLockedDialog(service: noPasscode.service) == AppLockIntentGate.noPasscodeDialog)
        #expect(
            AppLockIntentGate.scopeLockedDialog(service: noPasscode.service)
                != AppLockIntentGate.scopeLockedMessage
        )

        let cancelled = Harness(timeout: .fiveMinutes, outcomes: [.cancelled])
        #expect(
            AppLockIntentGate.scopeLockedDialog(service: cancelled.service)
                == "That workspace is locked in Oppi. Open Oppi and unlock it, then try again. Nothing was sent."
        )
    }
}

@Suite("App Lock share extension")
struct AppLockShareExtensionTests {
    @Test func shareAsksEveryTimeWhileAppLockIsOn() throws {
        let defaults = try #require(UserDefaults(suiteName: "AppLockShare-\(UUID().uuidString)"))
        #expect(!AppLockSettings.shareRequiresAuthentication(in: defaults), "default is Off")
        for timeout in AppLockTimeout.allCases {
            AppLockSettings.setTimeout(timeout, in: defaults)
            #expect(AppLockSettings.shareRequiresAuthentication(in: defaults) == (timeout != .off))
        }
    }

    @Test func onlyASuccessfulUnlockLetsAShareLoadWorkspaces() {
        #expect(AppLockSettings.shareGate(for: .success) == ShareLockGate(allowsLoad: true, message: nil))

        let cancelled = AppLockSettings.shareGate(for: .cancelled)
        #expect(!cancelled.allowsLoad)
        #expect(cancelled.message == String(localized: "Oppi is locked. Nothing was loaded or sent."))

        let failed = AppLockSettings.shareGate(for: .failed)
        #expect(!failed.allowsLoad)
        #expect(failed.message == cancelled.message)

        // No device passcode: App Lock is still on, and the sheet says how out.
        let unavailable = AppLockSettings.shareGate(for: .unavailable)
        #expect(!unavailable.allowsLoad)
        #expect(unavailable.message == String(localized: "Set a device passcode in iOS Settings to unlock Oppi."))
    }
}

// MARK: - Redaction

@MainActor
@Suite("App Lock redaction")
struct AppLockRedactionTests {
    @Test func turningAppLockOnRemovesEverySessionNotificationIncludingRemotePushes() {
        func request(_ identifier: String, category: String, sessionId: String) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = category
            content.body = "Rotate the prod key?"
            content.userInfo = ["sessionId": sessionId]
            return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        }
        let requests = [
            request("ask-s1", category: AttentionNotificationPolicy.askCategoryId, sessionId: "s1"),
            request("5B2E-REMOTE", category: AttentionNotificationPolicy.agentMessageCategoryId, sessionId: "s1"),
            request("6F1C2A9E-REMOTE", category: AttentionNotificationPolicy.sessionFailedCategoryId, sessionId: "s2"),
            request("ask-s2", category: AttentionNotificationPolicy.askCategoryId, sessionId: "s2"),
            request("7A0D-REMOTE", category: AttentionNotificationPolicy.sessionBlockedCategoryId, sessionId: "s3"),
            request("other-app-category", category: "SOMETHING_ELSE", sessionId: "s4"),
        ]

        #expect(
            AttentionNotificationService.lockSensitiveIdentifiers(in: requests)
                == ["ask-s1", "5B2E-REMOTE", "6F1C2A9E-REMOTE", "ask-s2", "7A0D-REMOTE"]
        )
    }

    @Test func sessionLockDoesNotClearPairingNotifications() {
        func request(_ identifier: String, category: String, serverId: String) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = category
            content.userInfo = ["serverId": serverId]
            return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        }
        let requests = [
            request("pair-a", category: SessionNotificationCategory.pairingApproval, serverId: "sha256:a"),
            request("enroll-a", category: SessionNotificationCategory.deviceEnrolled, serverId: "sha256:a"),
            request("plugin-a", category: SessionNotificationCategory.pluginDisabled, serverId: "sha256:a"),
            request("vault-a", category: SessionNotificationCategory.vaultChanged, serverId: "sha256:a"),
            request("pair-b", category: SessionNotificationCategory.pairingApproval, serverId: "sha256:b"),
            request("ask-s1", category: AttentionNotificationPolicy.askCategoryId, serverId: "sha256:a"),
        ]
        #expect(AttentionNotificationService.lockSensitiveIdentifiers(in: requests) == ["ask-s1"])
        #expect(
            AttentionNotificationService.pairingNotificationIdentifiers(in: requests)
                == ["pair-a", "enroll-a", "plugin-a", "vault-a", "pair-b"]
        )
        #expect(
            AttentionNotificationService.pairingNotificationIdentifiers(in: requests, serverId: "sha256:a")
                == ["pair-a", "enroll-a", "plugin-a", "vault-a"]
        )
    }

    @Test func askNotificationHidesQuestionTextWhileAppLockIsOn() {
        let ask = AskRequest(
            id: "ask-1",
            sessionId: "s1",
            questions: [AskQuestion(id: "q1", question: "Deploy the secret branch?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )

        let payload = AttentionNotificationPolicy.askPayload(for: ask, revealsQuestionText: false)

        #expect(payload.body == String(localized: "Open Oppi to answer a question."))
        #expect(![payload.title, payload.subtitle, payload.body].contains { $0.contains("secret") })
    }
}

@MainActor
@Suite("App Lock content races")
struct AppLockContentRaceTests {
    @Test func anAskQueuedWhileAppLockTurnsOnIsAddedRedacted() async {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._deliverForTesting = nil
            service._appLockEnabledForTesting = nil
        }
        service._applicationStateForTesting = .background
        service._skipSchedulingForTesting = false
        service._appLockEnabledForTesting = false
        let ask = AskRequest(
            id: "ask-race",
            sessionId: "s-race",
            questions: [AskQuestion(id: "q1", question: "Rotate the prod key?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )

        let delivered: (identifier: String, body: String) = await withCheckedContinuation { continuation in
            service._deliverForTesting = { continuation.resume(returning: ($0.identifier, $0.content.body)) }
            service.notifyAskIfNeeded(ask, serverId: nil, activeSessionId: nil, hidesQuestionText: { false })
            // App Lock turns on after the ask was queued, before it is added.
            service._appLockEnabledForTesting = true
        }

        #expect(delivered.identifier == "ask-s-race")
        #expect(delivered.body == String(localized: "Open Oppi to answer a question."))
    }
}

// MARK: - Test doubles

@MainActor
private final class TestClock {
    /// Monotonic seconds; the only time App Lock reads.
    var monotonic: TimeInterval = 10_000
}

@MainActor
private final class StubAuthenticator {
    var outcomes: [DeviceOwnerAuthentication.Outcome]
    private(set) var calls = 0
    /// The contexts App Lock handed over to evaluate, in order.
    private(set) var contexts: [LAContext] = []
    var duringPrompt: (() -> Void)?
    var suspends = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var promptWaiter: CheckedContinuation<Void, Never>?

    init(outcomes: [DeviceOwnerAuthentication.Outcome]) {
        self.outcomes = outcomes
    }

    func authenticate(_ context: LAContext) async -> DeviceOwnerAuthentication.Outcome {
        calls += 1
        contexts.append(context)
        duringPrompt?()
        if suspends {
            promptWaiter?.resume()
            promptWaiter = nil
            await withCheckedContinuation { continuation = $0 }
        }
        return outcomes.isEmpty ? .failed : outcomes.removeFirst()
    }

    func waitForPrompt() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { promptWaiter = $0 }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private final class PromptCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}

@MainActor
private final class HookCounts {
    var turnedOn = 0
}

@MainActor
private struct Harness {
    let clock: TestClock
    let authenticator: StubAuthenticator
    let defaults: UserDefaults
    let service: AppLockService
    let approvals: SSHApprovalCache
    let protectedData: ProtectedDataFlag
    private let hooks: HookCounts

    var turnedOn: Int { hooks.turnedOn }

    init(
        timeout: AppLockTimeout,
        outcomes: [DeviceOwnerAuthentication.Outcome],
        availability: DeviceOwnerAuthentication.Availability = .available,
        protectedDataAvailable: Bool = true
    ) {
        guard let defaults = UserDefaults(suiteName: "AppLockTests-\(UUID().uuidString)") else {
            preconditionFailure("isolated UserDefaults suite")
        }
        AppLockSettings.setTimeout(timeout, in: defaults)
        let clock = TestClock()
        self.clock = clock
        let authenticator = StubAuthenticator(outcomes: outcomes)
        self.authenticator = authenticator
        self.defaults = defaults
        let hooks = HookCounts()
        self.hooks = hooks
        let protectedData = ProtectedDataFlag(available: protectedDataAvailable)
        self.protectedData = protectedData
        let approvals = SSHApprovalCache()
        self.approvals = approvals
        service = AppLockService(
            defaults: defaults,
            monotonicNow: { clock.monotonic },
            availability: { availability },
            method: { .faceID },
            authenticator: { _, context in await authenticator.authenticate(context) },
            sshApprovals: approvals,
            didTurnOn: { hooks.turnedOn += 1 },
            isProtectedDataAvailable: { protectedData.available }
        )
    }
}

@MainActor
private final class ProtectedDataFlag {
    var available: Bool
    init(available: Bool) { self.available = available }
}
