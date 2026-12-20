import Foundation

/// UIKit-free UserDefaults-backed preferences shared by Apple clients.
///
/// Keys match iOS `AppPreferences`. Platform Settings views paint these values.
enum AppPreferenceStore {

    // MARK: - Voice

    /// User-facing preferences for dictation engine selection and voice replies.
    enum Voice {
        /// Where a take's audio goes: this device, or the paired server's speech service.
        enum EngineMode: String, CaseIterable, Identifiable, Sendable {
            case onDevice
            case remote

            var id: String { rawValue }

            var label: String {
                switch self {
                case .onDevice: return "On-device"
                case .remote: return "Server"
                }
            }
        }

        /// The model that dictates on this device. A case joins only when its model ships.
        enum OnDeviceModel: String, CaseIterable, Sendable {
            case apple
            case cohereNano
        }

        /// The one stored dictation choice every reader takes: where audio goes, and the
        /// model that dictates on this device when Engine is On-device or the server has
        /// no dictation.
        struct DictationEngineSelection: Hashable, Sendable {
            var mode: EngineMode
            var onDeviceModel: OnDeviceModel = .apple
        }

        enum ReplyMode: String, CaseIterable, Identifiable, Sendable {
            case manual
            case autoplay

            var id: String { rawValue }

            var label: String {
                switch self {
                case .manual: return "Manual"
                case .autoplay: return "Agent decides"
                }
            }

            var detail: String {
                switch self {
                case .manual:
                    return "Keep voice replies tap-to-play in this app until you change the setting or session mode."
                case .autoplay:
                    return "Let each reply choose whether to play now or stay tap-to-play."
                }
            }
        }

        /// User-facing engine choices.
        static let supportedModes: [EngineMode] = [.remote, .onDevice]

        static let engineModeKey = "\(AppIdentifiers.subsystem).voice.engineMode"
        static let onDeviceModelKey = "\(AppIdentifiers.subsystem).voice.onDeviceModel"
        static let replyModeKey = "\(AppIdentifiers.subsystem).voice.replyMode"
        static let sessionReplyModeOverridesKey = "\(AppIdentifiers.subsystem).voice.sessionReplyModeOverrides"
        static let showFinalPassChangesKey = "\(AppIdentifiers.subsystem).voice.showFinalPassChanges"
        static let showFinalPassChangesDefault = true

        static var showFinalPassChanges: Bool {
            showFinalPassChanges(in: .standard)
        }

        static func showFinalPassChanges(in defaults: UserDefaults) -> Bool {
            defaults.object(forKey: showFinalPassChangesKey) as? Bool ?? showFinalPassChangesDefault
        }

        static func setShowFinalPassChanges(_ enabled: Bool, in defaults: UserDefaults = .standard) {
            defaults.set(enabled, forKey: showFinalPassChangesKey)
        }

        /// Unset (new install) is On-device with Apple, so audio leaves the phone only
        /// after the user picks Server. A stored `auto` was only ever written by an
        /// explicit "Automatic" pick in the old three-way picker (server when connected,
        /// else on-device), so it keeps the nearest current meaning: Server. A stored
        /// `cohere` was the old engine "On-device (Cohere)" and reads as On-device with
        /// Cohere Nano. Only an older build writes `cohere` (the setter below writes both
        /// keys), so it is the latest choice even beside a stored model. Reading old
        /// values in place needs no launch migration, and an older build still reads
        /// what it wrote. An unknown engine or model (from a newer build) reads as the
        /// default.
        static var engineSelection: DictationEngineSelection {
            let defaults = UserDefaults.standard
            let model = defaults.string(forKey: onDeviceModelKey).flatMap(OnDeviceModel.init(rawValue:)) ?? .apple
            switch defaults.string(forKey: engineModeKey) {
            case "cohere": return DictationEngineSelection(mode: .onDevice, onDeviceModel: .cohereNano)
            case "auto": return DictationEngineSelection(mode: .remote, onDeviceModel: model)
            case let raw: return DictationEngineSelection(mode: raw.flatMap(EngineMode.init(rawValue:)) ?? .onDevice, onDeviceModel: model)
            }
        }

        static func setEngineSelection(_ selection: DictationEngineSelection) {
            UserDefaults.standard.set(selection.mode.rawValue, forKey: engineModeKey)
            UserDefaults.standard.set(selection.onDeviceModel.rawValue, forKey: onDeviceModelKey)
        }

        static var replyMode: ReplyMode {
            guard let raw = UserDefaults.standard.string(forKey: replyModeKey) else {
                return .autoplay
            }
            switch raw {
            case ReplyMode.manual.rawValue, "voice", "audioMessage":
                return .manual
            case ReplyMode.autoplay.rawValue, "directSpeak":
                return .autoplay
            default:
                return .autoplay
            }
        }

        static func setReplyMode(_ mode: ReplyMode) {
            UserDefaults.standard.set(mode.rawValue, forKey: replyModeKey)
        }

        static func sessionReplyMode(for sessionId: String?) -> ReplyMode? {
            guard let sessionId = normalizedSessionId(sessionId) else { return nil }
            let stored = sessionReplyModeOverrides()[sessionId]
            return stored.flatMap(ReplyMode.init(rawValue:))
        }

        static func setSessionReplyMode(_ mode: ReplyMode?, for sessionId: String?) {
            guard let sessionId = normalizedSessionId(sessionId) else { return }
            var overrides = sessionReplyModeOverrides()
            overrides[sessionId] = mode?.rawValue
            if overrides.isEmpty {
                UserDefaults.standard.removeObject(forKey: sessionReplyModeOverridesKey)
            } else {
                UserDefaults.standard.set(overrides, forKey: sessionReplyModeOverridesKey)
            }
        }

        static func applySessionReplyModeDetails(_ details: JSONValue?, sessionId: String?) {
            guard let object = details?.objectValue,
                  object["kind"]?.stringValue == "voice_reply_mode"
            else {
                return
            }

            switch object["mode"]?.stringValue {
            case ReplyMode.manual.rawValue:
                setSessionReplyMode(.manual, for: sessionId)
            case ReplyMode.autoplay.rawValue:
                setSessionReplyMode(.autoplay, for: sessionId)
            case "default", nil:
                setSessionReplyMode(nil, for: sessionId)
            default:
                break
            }
        }

        static func shouldAutoplay(playbackBehavior: AudioPlaybackBehavior?, sessionId: String? = nil) -> Bool {
            let resolvedBehavior = playbackBehavior ?? .tapToPlay
            switch sessionReplyMode(for: sessionId) ?? replyMode {
            case .manual:
                return false
            case .autoplay:
                return resolvedBehavior == .playNow
            }
        }

        private static func sessionReplyModeOverrides() -> [String: String] {
            UserDefaults.standard.dictionary(forKey: sessionReplyModeOverridesKey) as? [String: String] ?? [:]
        }

        private static func normalizedSessionId(_ sessionId: String?) -> String? {
            guard let sessionId = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sessionId.isEmpty else {
                return nil
            }
            return sessionId
        }
    }

    // MARK: - Screen Awake

    /// Keep the display awake while a session is working. Key matches iOS
    /// `AppPreferences.ScreenAwake`.
    enum ScreenAwake {
        enum TimeoutPreset: Int, CaseIterable, Identifiable, Sendable, Codable {
            case off = 0
            case oneMinute = 60
            case twoMinutes = 120
            case fiveMinutes = 300
            case tenMinutes = 600

            var id: Int { rawValue }

            var duration: Duration? {
                guard rawValue > 0 else { return nil }
                return .seconds(rawValue)
            }

            var label: String {
                switch self {
                case .off: return "Off"
                case .oneMinute: return "1 minute"
                case .twoMinutes: return "2 minutes"
                case .fiveMinutes: return "5 minutes"
                case .tenMinutes: return "10 minutes"
                }
            }
        }

        static let timeoutPresetKey = "\(AppIdentifiers.subsystem).screenAwake.timeoutPreset"
        /// What nothing stored means; `SettingsCatalog.keepAwakeAfterActivity` uses this same constant.
        static let timeoutPresetDefault = TimeoutPreset.twoMinutes

        static var timeoutPreset: TimeoutPreset {
            if let raw = UserDefaults.standard.object(forKey: timeoutPresetKey) as? Int,
               let preset = TimeoutPreset(rawValue: raw) {
                return preset
            }
            return timeoutPresetDefault
        }

        static var keepAwakeDuration: Duration? {
            timeoutPreset.duration
        }

        static func setTimeoutPreset(_ preset: TimeoutPreset) {
            UserDefaults.standard.set(preset.rawValue, forKey: timeoutPresetKey)
        }
    }

    // MARK: - Remote images

    /// Whether Markdown images from public HTTPS sites load without a tap.
    enum RemoteImages {
        static let autoloadKey = "\(AppIdentifiers.subsystem).remoteImages.autoload"
        /// Off: a website sees nothing until a person taps. `SettingsCatalog.remoteImages` uses this constant.
        static let autoloadDefault = false

        static var isAutoloadEnabled: Bool {
            UserDefaults.standard.object(forKey: autoloadKey) as? Bool ?? autoloadDefault
        }
    }

    // MARK: - Render preview

    /// Whether this device draws a render preview when an agent runs `oppi render`.
    enum RenderPreview {
        static let enabledKey = "\(AppIdentifiers.subsystem).renderPreview.enabled"
        /// On: the app draws without asking. `SettingsCatalog.renderPreviews` uses this constant.
        static let enabledDefault = true

        static var isEnabled: Bool {
            UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? enabledDefault
        }
    }

    // MARK: - Phone tools

    /// Whether this device offers its phone tools (calendar tools) to This iPhone's sessions and paired servers,
    /// each call approved on the device; switched on the Phone page (`SettingsCatalog.phoneTools(deviceName:)`).
    enum PhoneTools {
        /// Kept under the name it had on the Experiments page, so that choice carries over.
        static let enabledKey = "\(AppIdentifiers.subsystem).experiments.phoneTools"
        /// Off until turned on; `SettingsCatalog.phoneTools(deviceName:)` uses this same constant.
        static let enabledDefault = false

        static var isEnabled: Bool { isEnabled(in: .standard) }

        /// Anything stored reads as a bool, so a launch argument's `-key YES` (a test's switch) counts too.
        static func isEnabled(in defaults: UserDefaults) -> Bool {
            defaults.object(forKey: enabledKey) == nil ? enabledDefault : defaults.bool(forKey: enabledKey)
        }
    }

    // MARK: - Editor

    /// The code editor's Auto-Save, for every document the editor writes. Key
    /// matches `CodeEditorPreferences`, which stores and reads this same value,
    /// so the editor's "…" menu, Settings > Editor, and the edit session's
    /// write gate see one setting.
    enum Editor {
        static let autoSaveKey = "\(AppIdentifiers.subsystem).editor.autoSave"
        /// Off: nothing is written until a person saves. `SettingsCatalog.autoSave` uses this constant.
        static let autoSaveDefault = false
    }

    // MARK: - Interaction

    /// Optional tactile feedback. Key matches iOS `AppPreferences.Interaction`.
    enum Interaction {
        static let hapticFeedbackEnabledKey = "\(AppIdentifiers.subsystem).interaction.hapticFeedback.enabled"
        /// What nothing stored means; `SettingsCatalog.hapticFeedback` uses this same constant.
        static let hapticFeedbackEnabledDefault = true

        static var isHapticFeedbackEnabled: Bool { isHapticFeedbackEnabled(in: .standard) }

        static func isHapticFeedbackEnabled(in defaults: UserDefaults) -> Bool {
            defaults.object(forKey: hapticFeedbackEnabledKey) as? Bool ?? hapticFeedbackEnabledDefault
        }

        static func setHapticFeedbackEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
            defaults.set(enabled, forKey: hapticFeedbackEnabledKey)
        }
    }

    // MARK: - Experiments

    /// Features on trial, kept on this device (Settings → Experiments). Every flag
    /// defaults to off, and this is the one place their keys live,
    /// so iOS `AppPreferences.Experiments` and `SettingsCatalog` read one value. An
    /// Experiment only hides an unfinished feature; whether a plugin page exists on a
    /// server is that server's switch (`ServerFeature`), and a feature
    /// shows only where both allow it.
    enum Experiments {
        static let calendarEventsKey = "\(AppIdentifiers.subsystem).experiments.calendarEvents"
        static let liveActivityKey = "\(AppIdentifiers.subsystem).experiments.liveActivity"
        static let deviceHostKey = "\(AppIdentifiers.subsystem).experiments.deviceHost"
        static let deviceMcpKey = "\(AppIdentifiers.subsystem).experiments.deviceMcp"
        /// The calendars Schedules leaves out, by EventKit identifier: a calendar added
        /// later shows until it is hidden.
        static let calendarEventsHiddenKey = "\(AppIdentifiers.subsystem).experiments.calendarEvents.hidden"
        /// What nothing stored means; both declarations use it.
        static let enabledDefault = false

        /// Calendar Events: this device's events in the Schedules calendar.
        static var calendarEventsEnabled: Bool { flag(calendarEventsKey) }

        /// Live Activity: the Lock Screen card and each server's switch for it. While off,
        /// every server's card reads off and its saved choice is kept (`LiveActivitySettings`).
        static var liveActivityEnabled: Bool { liveActivityEnabled(in: .standard) }

        static func liveActivityEnabled(in defaults: UserDefaults) -> Bool { flag(liveActivityKey, in: defaults) }

        /// This iPhone: Pi running inside the app with no server (the in-process device
        /// host). While off, it is hidden and never built; its sessions, workspaces and
        /// keys stay on the device for when it is turned on again.
        static var deviceHostEnabled: Bool { flag(deviceHostKey) }

        /// MCP Servers: network MCP servers the owner adds for This iPhone's sessions.
        static var deviceMcpEnabled: Bool { flag(deviceMcpKey) }

        /// Nothing stored means the default; anything stored reads as a bool, so a
        /// launch argument's `-key YES` (a test's switch) counts too.
        private static func flag(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
            defaults.object(forKey: key) == nil ? enabledDefault : defaults.bool(forKey: key)
        }
    }

    // MARK: - Terminal

    /// The terminal's own choices, saved on this device.
    enum Terminal {
        /// What a tap on the terminal grid does when it opens nothing and no
        /// program takes the click (`SSHTerminalTapAction`).
        enum TapMode: String, CaseIterable, Sendable, Codable {
            /// Typing starts only from the bar's Type in Terminal button.
            case keyboardButtonOnly
            /// A tap raises the terminal's keyboard.
            case tapShowsKeyboard

            var label: String {
                switch self {
                case .keyboardButtonOnly: String(localized: "Keyboard Button Only")
                case .tapShowsKeyboard: String(localized: "Tap Shows Keyboard")
                }
            }
        }

        static let tapModeKey = "\(AppIdentifiers.subsystem).sshTerminal.tapMode"
        /// What nothing stored means; `SettingsCatalog.terminalTapMode` uses this same constant.
        static let tapModeDefault = TapMode.keyboardButtonOnly

        static func tapMode(in defaults: UserDefaults = .standard) -> TapMode {
            defaults.string(forKey: tapModeKey).flatMap(TapMode.init(rawValue:)) ?? tapModeDefault
        }

        /// Whether the Terminal tab asks the tailnet's computers if they run Rex
        /// (`RexTailnetDiscovery`). Off unless someone turns it on: like Rex's own
        /// apps, Oppi connects only to the Rex servers you add.
        static let findsTailnetRexKey = "\(AppIdentifiers.subsystem).sshTerminal.findsTailnetRex"
        /// What nothing stored means; `SettingsCatalog.terminalFindsTailnetRex` uses this same constant.
        static let findsTailnetRexDefault = false

        static func findsTailnetRex(in defaults: UserDefaults = .standard) -> Bool {
            defaults.object(forKey: findsTailnetRexKey) == nil ? findsTailnetRexDefault : defaults.bool(forKey: findsTailnetRexKey)
        }
    }

    // MARK: - Durable Sessions

    /// Which engine Quick Session starts a new session on, where its server has Durable
    /// Sessions on (Server Settings). The pill still switches one session either way.
    enum DurableSessions {
        /// Kept under the name it had on the Experiments page, so that choice carries over.
        static let startDurableKey = "\(AppIdentifiers.subsystem).experiments.durableSessionsDefault"
        /// What nothing stored means; `SettingsCatalog.startSessionsAsDurable` uses this same constant.
        /// This device's own toggle, read only on a server with Durable Sessions on (Classic is the
        /// server's default): unset starts Durable there, and a device that saved off keeps starting Classic.
        static let startDurableDefault = true

        static var startsDurable: Bool {
            UserDefaults.standard.object(forKey: startDurableKey) as? Bool ?? startDurableDefault
        }
    }

    // MARK: - New Panes

    /// Which side of the pane it comes from a new pane opens on, per kind of
    /// content, when nothing says (Settings › Panes › New Panes, wide
    /// windows). `PanePlacement.sideContent` reads it; an explicit
    /// choice (Open in New Pane Below, a drop on an edge, Split Right) wins.
    enum NewPanes {
        /// The kinds a person can set: Rex goes with Terminal, and a file with
        /// a folder (Files).
        enum Kind: String, CaseIterable, Sendable {
            case terminal, files, web, sessions

            var title: String {
                switch self {
                case .terminal: String(localized: "Terminal")
                case .files: String(localized: "Files")
                case .web: String(localized: "Web")
                case .sessions: String(localized: "Sessions")
                }
            }
        }

        enum Side: String, CaseIterable, Sendable, Codable {
            /// To the right in a landscape window, below in a portrait one.
            case automatic
            case right
            case below

            var title: String {
                switch self {
                case .automatic: String(localized: "Automatic")
                case .right: String(localized: "Right")
                case .below: String(localized: "Below")
                }
            }
        }

        static func key(_ kind: Kind) -> String { "\(AppIdentifiers.subsystem).panes.newPaneSide.\(kind.rawValue)" }

        /// A shell wants width, so a terminal opens below in either
        /// orientation; everything else follows the window.
        static func sideDefault(_ kind: Kind) -> Side { kind == .terminal ? .below : .automatic }

        static func side(for kind: Kind, in defaults: UserDefaults = .standard) -> Side {
            defaults.string(forKey: key(kind)).flatMap(Side.init(rawValue:)) ?? sideDefault(kind)
        }
    }

    // MARK: - Browser

    /// Where regular web links open. Key matches iOS `AppPreferences.Browser`.
    enum Browser {
        enum LinkOpeningMode: String, CaseIterable, Identifiable, Sendable, Codable {
            case inApp
            case external

            var id: String { rawValue }

            var label: String {
                switch self {
                case .inApp: return "In-App Browser"
                case .external: return "External Browser"
                }
            }

            var detail: String {
                switch self {
                case .inApp:
                    return "Open web links in Oppi's built-in Safari sheet. Oppi cannot read browser cookies or page data."
                case .external:
                    return "Open web links in your default browser outside Oppi."
                }
            }

            var openActionTitle: String {
                switch self {
                case .inApp: return "Open In-App Browser"
                case .external: return "Open in External Browser"
                }
            }
        }

        static let linkOpeningModeKey = "\(AppIdentifiers.subsystem).browser.linkOpeningMode"
        /// What nothing stored means; `SettingsCatalog.openLinks` uses this same constant.
        static let linkOpeningModeDefault = LinkOpeningMode.inApp

        static var linkOpeningMode: LinkOpeningMode { linkOpeningMode(in: .standard) }

        static func linkOpeningMode(in defaults: UserDefaults) -> LinkOpeningMode {
            guard let raw = defaults.string(forKey: linkOpeningModeKey),
                  let mode = LinkOpeningMode(rawValue: raw)
            else {
                return linkOpeningModeDefault
            }
            return mode
        }

        static func setLinkOpeningMode(_ mode: LinkOpeningMode, in defaults: UserDefaults = .standard) {
            defaults.set(mode.rawValue, forKey: linkOpeningModeKey)
        }
    }

    // MARK: - Appearance

    /// Motion, spinner, dictation indicator, Pi icon, and session icon size.
    /// Spinner key matches iOS `AppPreferences.Appearance`.
    enum Appearance {
        static let spinnerStyleKey = "spinnerStyle"
        static let dictationIndicatorStyleKey =
            "\(AppIdentifiers.subsystem).appearance.dictationIndicatorStyle"
        static let spinnerDidChangeNotification = Notification.Name(
            "\(AppIdentifiers.subsystem).appearance.spinnerStyleDidChange"
        )
        static let dictationIndicatorDidChangeNotification = Notification.Name(
            "\(AppIdentifiers.subsystem).appearance.dictationIndicatorStyleDidChange"
        )
        static let motionKey = "\(AppIdentifiers.subsystem).appearance.motion"
        static let motionDidChangeNotification = Notification.Name(
            "\(AppIdentifiers.subsystem).appearance.motionDidChange"
        )
        static let piIconStyleKey = "\(AppIdentifiers.subsystem).appearance.piIconStyle"

        /// Nothing stored is every animation: what the app played before the
        /// Animations setting existed, so an update never stills an app that moved.
        static let motionDefault = MotionSetting.full

        static var motion: MotionSetting { motion(in: .standard) }

        static func motion(in defaults: UserDefaults) -> MotionSetting {
            defaults.string(forKey: motionKey).flatMap(MotionSetting.init(rawValue:)) ?? motionDefault
        }

        /// What nothing stored means; `SettingsCatalog.piIcon` uses this same constant.
        static let piIconStyleDefault = PiIconStyle.color

        static var piIconStyle: PiIconStyle { piIconStyle(in: .standard) }

        static func piIconStyle(in defaults: UserDefaults) -> PiIconStyle {
            defaults.string(forKey: piIconStyleKey).flatMap(PiIconStyle.init(rawValue:)) ?? piIconStyleDefault
        }

        static var spinnerStyle: SpinnerStyle { spinnerStyle(in: .standard) }

        static func spinnerStyle(in defaults: UserDefaults) -> SpinnerStyle {
            guard let raw = defaults.string(forKey: spinnerStyleKey),
                  let style = SpinnerStyle(rawValue: raw)
            else {
                return .working
            }
            return style
        }

        static func setSpinnerStyle(_ style: SpinnerStyle, in defaults: UserDefaults = .standard) {
            guard style != spinnerStyle(in: defaults) else { return }
            defaults.set(style.rawValue, forKey: spinnerStyleKey)
            NotificationCenter.default.post(name: spinnerDidChangeNotification, object: nil)
        }

        static var dictationIndicatorStyle: DictationIndicatorStyle { dictationIndicatorStyle(in: .standard) }

        static func dictationIndicatorStyle(in defaults: UserDefaults) -> DictationIndicatorStyle {
            guard let raw = defaults.string(forKey: dictationIndicatorStyleKey),
                  let style = DictationIndicatorStyle(rawValue: raw)
            else {
                return .ring
            }
            return style
        }

        static func setDictationIndicatorStyle(_ style: DictationIndicatorStyle, in defaults: UserDefaults = .standard) {
            guard style != dictationIndicatorStyle(in: defaults) else { return }
            defaults.set(style.rawValue, forKey: dictationIndicatorStyleKey)
            NotificationCenter.default.post(name: dictationIndicatorDidChangeNotification, object: nil)
        }

        // MARK: Session icons

        static let sessionIconSizeKey = "\(AppIdentifiers.subsystem).appearance.sessionIconSize"
        /// Posted by `SettingsStore` when Settings › Session Rows › Session
        /// Icons saves, so rows on screen redraw at the new size in place.
        static let sessionIconSizeDidChangeNotification = Notification.Name(
            "\(AppIdentifiers.subsystem).appearance.sessionIconSizeDidChange"
        )
        /// Nothing stored is the 32 pt circle rows drew before the size was a
        /// setting, so an update never resizes a list.
        static let sessionIconSizeDefault = SessionIconSize.small

        static var sessionIconSize: SessionIconSize { sessionIconSize(in: .standard) }

        static func sessionIconSize(in defaults: UserDefaults) -> SessionIconSize {
            defaults.string(forKey: sessionIconSizeKey).flatMap(SessionIconSize.init(rawValue:)) ?? sessionIconSizeDefault
        }

        // MARK: Compact row detail

        static let sessionRowDetailKey = "\(AppIdentifiers.subsystem).appearance.sessionRowDetail"
        /// Posted by `SettingsStore` when Settings › Session Rows › Row Detail saves, so compact rows on
        /// screen redraw with the new detail in place.
        static let sessionRowDetailDidChangeNotification = Notification.Name(
            "\(AppIdentifiers.subsystem).appearance.sessionRowDetailDidChange"
        )
        static let sessionRowDetailDefault = SessionRowDetail.context

        static var sessionRowDetail: SessionRowDetail { sessionRowDetail(in: .standard) }

        static func sessionRowDetail(in defaults: UserDefaults) -> SessionRowDetail {
            defaults.string(forKey: sessionRowDetailKey).flatMap(SessionRowDetail.init(rawValue:)) ?? sessionRowDetailDefault
        }
    }
}
