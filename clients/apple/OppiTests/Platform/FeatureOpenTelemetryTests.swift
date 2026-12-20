import Foundation
import Testing
import UIKit
@testable import Oppi

/// `AppFeatureOpen` is counted once per open or activation of each feature it names, at
/// that feature's entry point: never per redraw, rebuild, or repeat of the same open.
/// (The HTML element picker's case lives with its fixture in `HTMLDOMElementAnnotationTests`.)
@MainActor
@Suite("Feature open telemetry")
struct FeatureOpenTelemetryTests {
    private func windowScene() throws -> UIWindowScene {
        try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    private func makeWindow(root: UIViewController, appRoot: AppRootEnvironment? = nil) throws -> UIWindow {
        let window = UIWindow(windowScene: try windowScene())
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        if let appRoot { window.traitOverrides.appRootEnvironment = appRoot }
        window.rootViewController = root
        window.makeKeyAndVisible()
        return window
    }

    // MARK: - Chat

    @Test("the outline counts each time it opens, not while it stays open")
    func outlineOpens() async {
        let (connection, _) = await makeTestConnection(sessionId: "feature-outline")
        let chat = ChatViewController(sessionId: "feature-outline", connection: connection, navigation: SceneNavigation())
        let capture = TelemetryCapture()
        capture.runSync {
            chat.showPanel(.outline)
            chat.showPanel(.outline)
            chat.showPanel(.context)
            chat.showPanel(nil)
        }
        #expect(capture.featureOpens == [.outline])
        capture.runSync { chat.showPanel(.outline) }
        #expect(capture.featureOpens == [.outline, .outline])
    }

    @Test("the chat's staged-comment drawer counts when it opens, not when it closes")
    func chatStashDrawerOpens() async {
        let (connection, _) = await makeTestConnection(sessionId: "feature-stash")
        let chat = ChatViewController(sessionId: "feature-stash", connection: connection, navigation: SceneNavigation())
        let capture = TelemetryCapture()
        capture.runSync {
            chat.toggleReviewCommentDrawer()
            chat.toggleReviewCommentDrawer()
        }
        #expect(capture.featureOpens == [.reviewCommentStash])
    }

    @Test("a guided composer's staged-comment drawer counts when it opens")
    func guidedStashDrawerOpens() {
        let model = GuidedControlComposerModel(
            configuration: GuidedControlComposerConfiguration(domain: .schedules, intent: .create, placeholder: "Describe it…"),
            connection: { ServerConnection() },
            navigation: SceneNavigation()
        )
        let capture = TelemetryCapture()
        capture.runSync {
            model.toggleReviewCommentDrawer()
            model.toggleReviewCommentDrawer()
        }
        #expect(capture.featureOpens == [.reviewCommentStash])
    }

    @Test("the staged-comment sheet counts once per sheet, however often it redraws")
    func stashSheetOpens() throws {
        let suite = "FeatureOpenStash.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let comments = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: suite))
        let sheet = ReviewCommentStashViewController(stash: comments, onClose: {})
        let capture = TelemetryCapture()
        capture.runSync {
            sheet.loadViewIfNeeded()
            sheet.updatePropertiesIfNeeded()
            sheet.setNeedsUpdateProperties()
            sheet.updatePropertiesIfNeeded()
        }
        #expect(capture.featureOpens == [.reviewCommentStash])
    }

    // MARK: - Reader and editor

    @Test("a reader task edit counts once per edit; a tap while it saves is not one")
    func readerTaskEdits() async {
        var applied = 0
        let editing = ReaderTaskEditing(
            dialect: .markdown,
            isAvailable: { true },
            source: { "- [ ] ship it\n" },
            apply: { _ in applied += 1 }
        )
        let capture = TelemetryCapture()
        capture.runSync {
            editing.toggle(line: 0)
            editing.toggle(line: 0)
        }
        #expect(capture.featureOpens == [.readerTaskEdit])
        let saved = await waitForMainActorCondition(timeout: .seconds(2)) { !editing.isCommitting }
        #expect(saved && applied == 1)
    }

    @Test("Vim mode counts when an editor opens in it and when it is switched on, not on every pass")
    func vimModeActivations() throws {
        let defaults = try #require(UserDefaults(suiteName: "feature-open-vim-\(UUID().uuidString)"))
        let preferences = CodeEditorPreferences(defaults: defaults)
        preferences.keybindings = .vim
        let session = try #require(WorkspaceFileEditSession(
            identity: WorkspaceFileEditIdentity(serverId: "srv", workspaceId: "w1", worktreeId: nil, path: "notes.md"),
            disk: WorkspaceFileDiskSnapshot(bytes: Data("x".utf8), etag: "\"sha256-\(String(repeating: "a", count: 64))\""),
            maxBytes: 4_000_000,
            transport: WorkspaceFileEditTransport(read: { _ in .failed }, write: { _, _, _ in .notSent }),
            draftStore: WorkspaceFileDraftStore(
                directory: FileManager.default.temporaryDirectory.appendingPathComponent("feature-open-vim-\(UUID().uuidString)")
            ),
            idleDelay: .seconds(600)
        ))
        let editor = WorkspaceFileEditorViewController(session: session, themeID: .dark, preferences: preferences) { _ in UIViewController() }
        let capture = TelemetryCapture()
        capture.runSync {
            editor.loadViewIfNeeded()
            editor.updatePropertiesIfNeeded()
            editor.setNeedsUpdateProperties()
            editor.updatePropertiesIfNeeded()
        }
        #expect(capture.featureOpens == [.vimMode])

        capture.runSync {
            preferences.keybindings = .standard
            editor.setNeedsUpdateProperties()
            editor.updatePropertiesIfNeeded()
            preferences.keybindings = .vim
            editor.setNeedsUpdateProperties()
            editor.updatePropertiesIfNeeded()
        }
        #expect(capture.featureOpens == [.vimMode, .vimMode])
    }

    @Test("follow-along counts once when the player shows timed text, not on each rebuild or without text")
    func timedTextOpens() {
        func configuration(lyrics: String?) -> AudioLyricsPlayerViewController.Configuration {
            .init(title: "song.m4a", lyrics: lyrics, itemID: "audio-1", audioPlayer: nil, play: { _ in }, openFile: nil)
        }
        let withText = AudioLyricsPlayerViewController(configuration: configuration(lyrics: "First line\nSecond line"))
        let withoutText = AudioLyricsPlayerViewController(configuration: configuration(lyrics: nil))
        let capture = TelemetryCapture()
        capture.runSync {
            withText.loadViewIfNeeded()
            // New text rebuilds the same player's content.
            withText.apply(configuration(lyrics: "Third line\nFourth line"))
            withoutText.loadViewIfNeeded()
        }
        #expect(capture.featureOpens == [.timedText])
    }

    // MARK: - Decoration

    @Test("the Living π scene counts once per sheet; a long press over an open sheet is not one")
    func livingPiOpens() throws {
        let base = UIViewController()
        let window = try makeWindow(root: base)
        defer {
            base.dismiss(animated: false)
            hideTestWindow(window)
        }
        let capture = TelemetryCapture()
        capture.runSync {
            LivingPiSceneViewController.present(from: base)
            LivingPiSceneViewController.present(from: base)
        }
        #expect(base.presentedViewController != nil)
        #expect(capture.featureOpens == [.livingPi])
    }

    @Test("a Game of Life spinner counts once when it first runs, not when it pauses and resumes")
    func gameOfLifeSpinnerOpens() throws {
        let base = UIViewController()
        let window = try makeWindow(root: base)
        defer { hideTestWindow(window) }
        let spinner = GameOfLifeUIView(gridSize: 6)
        spinner.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        let capture = TelemetryCapture()
        capture.runSync {
            base.view.addSubview(spinner)
            spinner.isFrozen = true
            spinner.isFrozen = false
            spinner.isHidden = true
            spinner.isHidden = false
            spinner.removeFromSuperview()
            base.view.addSubview(spinner)
        }
        #expect(spinner.isTicking)
        #expect(capture.featureOpens == [.gameOfLifeSpinner])
        spinner.removeFromSuperview()
    }

    // MARK: - Canvas, terminal, schedules

    @Test("the markup canvas counts once per canvas opened")
    func markupCanvasOpens() {
        let capture = TelemetryCapture()
        capture.runSync {
            PaperMarkupCanvasHostController(background: .blank).loadViewIfNeeded()
            PaperMarkupCanvasHostController(background: .blank).loadViewIfNeeded()
        }
        #expect(capture.featureOpens == [.markupCanvas, .markupCanvas])
    }

    @Test("the Herdr sheet counts when its watching starts, not again while it stays open")
    func herdrSheetOpens() {
        let herdr = HerdrMonitor()
        let capture = TelemetryCapture()
        capture.runSync {
            herdr.watching = true
            herdr.watching = true
            herdr.watching = false
        }
        #expect(capture.featureOpens == [.herdr])
    }

    @Test("Calendar in Schedules counts when a calendar shows the device's events, once per appearance")
    func deviceCalendarOpens() async throws {
        let suite = "FeatureOpenCalendar-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(serverId: nil, device: DeviceAdapter(defaults: defaults), server: ServerAdapter { _ in nil })
        _ = await settings.set(SettingsCatalog.experimentCalendarEvents, true).value
        let root = makeTestAppRoot(settings: settings, deviceCalendar: DeviceCalendar(store: GrantedCalendarStore()))
        let schedules = SchedulesViewController(root: root)
        let navigation = UINavigationController(rootViewController: schedules)
        let window = try makeWindow(root: navigation, appRoot: root)
        defer { hideTestWindow(window) }
        try #require(schedules.mode != .list, "Schedules opens on a calendar view")

        let capture = TelemetryCapture()
        capture.runSync {
            window.layoutIfNeeded()
            schedules.updatePropertiesIfNeeded()
            schedules.setNeedsUpdateProperties()
            schedules.updatePropertiesIfNeeded()
        }
        #expect(capture.featureOpens == [.deviceCalendar])

        // Off, the calendar shows no device events and nothing is counted.
        _ = await settings.set(SettingsCatalog.experimentCalendarEvents, false).value
        capture.runSync {
            schedules.setNeedsUpdateProperties()
            schedules.updatePropertiesIfNeeded()
        }
        #expect(capture.featureOpens == [.deviceCalendar])
    }

    // MARK: - Keyboard

    @Test("a timeline key command counts each time it runs")
    func timelineChordRuns() throws {
        let responder = HardwareKeybindingResponder(frame: .zero)
        responder.hardwareKeyboardConnectedOverride = true
        responder.mode = .vim
        responder.focus = .timeline
        var actions: [KeybindingAction] = []
        responder.onAction = { actions.append($0) }
        let down = try #require(responder.keyCommands?.first { $0.input == "j" && $0.modifierFlags.isEmpty })
        let capture = TelemetryCapture()
        capture.runSync { responder.handleKeyCommand(down) }
        #expect(actions.count == 1)
        #expect(capture.featureOpens == [.keyboardShortcut])
    }

    @Test("an app key command counts when it runs, not when it has nothing to act on")
    func appKeyCommandRuns() throws {
        let root = makeTestAppRoot()
        root.navigation.app.launchPhase = .ready
        root.navigation.app.showOnboarding = false
        let base = UIViewController()
        let window = AppWindow(windowScene: try windowScene())
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = base
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let close = KeyboardCommand.close.makeMenuCommand(action: #selector(AppWindow.performKeyboardCommand(_:)))
        let capture = TelemetryCapture()

        // Nothing is presented and no pane can close: Close does nothing.
        capture.runSync { window.performKeyboardCommand(close) }
        #expect(capture.featureOpens.isEmpty)

        base.present(UIViewController(), animated: false)
        capture.runSync { window.performKeyboardCommand(close) }
        #expect(capture.featureOpens == [.keyboardShortcut])
    }

    // MARK: - Locks

    @Test("App Lock counts each unlock prompt and protected action; a scoped lock counts its own")
    func lockPrompts() async throws {
        let suite = "FeatureOpenLock-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppLockSettings.setTimeout(.immediately, in: defaults)
        let service = AppLockService(
            defaults: defaults,
            monotonicNow: { 0 },
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .success },
            sshApprovals: SSHApprovalCache(),
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        try #require(service.isLocked)
        let capture = TelemetryCapture()
        let unlocked = await capture.run { await service.unlock() }
        #expect(unlocked)
        // Unlocked already: no prompt.
        _ = await capture.run { await service.unlock() }
        #expect(capture.featureOpens == [.appLock])

        _ = await capture.run { await service.authorizeProtectedAction(reason: "Remove server") }
        _ = await capture.run { await service.authenticateScopedUnlock(reason: "Open workspace") }
        #expect(capture.featureOpens == [.appLock, .appLock, .scopedLock])
    }
}

/// A device calendar that has given access and holds no events.
@MainActor
private final class GrantedCalendarStore: DeviceCalendarStore {
    let access = DeviceCalendarAccess.granted
    func requestAccess() async -> Bool { true }
    func calendars() -> [DeviceCalendarInfo] { [] }
    func events(in interval: DateInterval, hiddenCalendarIds: Set<String>) -> [ScheduleCalendarEvent] { [] }
}
