import CoreGraphics
import Foundation
#if !targetEnvironment(macCatalyst)
import QuickLook
#endif

/// What this build of the app can do where it runs: the one owner of the
/// differences between the iOS app and its Mac Catalyst build.
///
/// Code asks here instead of testing the platform. `targetEnvironment(macCatalyst)`
/// and `isMacCatalystApp` appear only in this file and in the few files that
/// must hide an iOS-only API from the Catalyst compiler, each named with its
/// reason in `scripts/uikit-structure-guard.ts`. `userInterfaceIdiom` is never
/// a layout signal (`AdaptiveWidth`).
enum PlatformCapabilities {
    #if targetEnvironment(macCatalyst)
    private static let isMacCatalyst = true
    #else
    private static let isMacCatalyst = false
    #endif

    /// Live Activities. The SDK the app builds with marks ActivityKit's
    /// `Activity` unavailable on Mac Catalyst; Apple lists it for Catalyst
    /// 27.3, which is still in beta.
    static let liveActivities = !isMacCatalyst

    /// Oppi's own Tailscale node. TailscaleKit has no Catalyst build, and a Mac
    /// reaches its tailnet through the Tailscale app, so a Tailscale name
    /// resolves and connects like any other host there.
    static let inAppTailnet = !isMacCatalyst

    /// Oppi's own WireGuard tunnel, which runs in the same Go runtime as the
    /// Tailscale node and so has no Catalyst build either. A Mac uses the
    /// WireGuard app.
    static let inAppWireGuard = !isMacCatalyst

    /// On-device Cohere dictation and its model downloads are iOS/iPadOS only in v1.
    static let cohereDictation = !isMacCatalyst

    /// Whether this build can run the in-process on-device Oppi host ("This iPhone" /
    /// "This iPad"): iOS and iPadOS only; Mac Catalyst runs a full local server via
    /// `BundledServerAgent` instead. Settings › Experiments offers its switch here.
    static let deviceHostAvailable = !isMacCatalyst

    /// The in-process host runs: the build can (`deviceHostAvailable`) and its experiment
    /// is on (`SettingsCatalog.experimentDeviceHost`, off by default). The one gate: the
    /// host and its server-list row exist only while this is true.
    static var onDeviceHost: Bool {
        deviceHostAvailable && AppPreferenceStore.Experiments.deviceHostEnabled
    }

    /// Phone tools (calendar tools for This iPhone's sessions and paired servers) can be offered: iOS and
    /// iPadOS only. A Mac app is always in front, so a server would choose it over the phone the owner holds.
    static let phoneToolsAvailable = !isMacCatalyst

    /// Phone tools are on: the build offers them and their experiment is on
    /// (`SettingsCatalog.experimentPhoneTools`, off by default). Off, no session gets them and no server hears
    /// of them.
    static var phoneTools: Bool {
        phoneToolsAvailable && AppPreferenceStore.Experiments.phoneToolsEnabled
    }

    /// MCP servers the owner added are offered to This iPhone's sessions: the build runs This iPhone
    /// (`deviceHostAvailable`) and its experiment is on (`SettingsCatalog.experimentDeviceMcp`, off by default).
    static var deviceMcp: Bool {
        deviceHostAvailable && AppPreferenceStore.Experiments.deviceMcpEnabled
    }

    /// Where a link the person consented to open in an Ask card goes. iOS shows
    /// Safari's own sheet over the app, which cannot read the page; a Mac opens
    /// the default browser, because that is where a Mac opens a page and its
    /// sheet would hand the page to the app's own windows.
    static let consentLinksOpenInApp = !isMacCatalyst

    /// The app's folders under `~/Library` are shared with every other app.
    /// The Mac build is not sandboxed (it ships with Developer ID and will run
    /// the server), so its Library is the user's own, not a container.
    static let sharesUserLibrary = isMacCatalyst

    /// iOS suspends an app soon after it leaves the screen, so a backgrounded
    /// scene borrows a short background task and then closes its sockets
    /// (`BackgroundConnectionPlan`). A Mac app keeps running while it is
    /// hidden, minimized, or behind another app, so it keeps its connections;
    /// a background task there only delays quitting.
    static let suspendsInBackground = !isMacCatalyst

    /// Telemetry names this build's client kind `mac` and reads the machine's
    /// model from `hw.model`; on the Mac `hw.machine` names only the CPU
    /// (`arm64`). Uploads from the Mac then never mix with the iPad's.
    static let reportsAsMac = isMacCatalyst

    /// This device as copy names it: "Mac", "iPad" or "iPhone".
    @MainActor static var deviceName: String {
        isMacCatalyst ? "Mac" : DeviceHostIdentity.deviceKind(deviceModel: DeviceHostIdentity.currentDeviceModel())
    }

    /// Automatic same-Mac pairing and transport over the owner Unix socket
    /// (`~/.config/oppi/run/oppi.sock`). Mac Catalyst only; iOS stays HTTPS/WSS.
    static let localUnixSocketPairing = isMacCatalyst

    /// Vault phone approver enrollment and Face ID signing. iOS and iPadOS only: a Mac Catalyst
    /// build on the server Mac is directly reachable by local signing identities.
    static let vaultPhoneApprover = !isMacCatalyst

    /// The smallest window: the sidebar's minimum (320 pt, `WorkspaceShellController`)
    /// beside one chat pane at its minimum (375 pt, `PaneMinimumSize.chat`); a
    /// companion beside it needs a wider window, else it opens over the chat
    /// (`PaneWidthPolicy.fitsBeside`). nil where the system
    /// sizes the window: the iPhone, and iPad windowing keeps its own limits.
    static let minimumWindowSize: CGSize? = isMacCatalyst ? CGSize(width: 700, height: 500) : nil

    /// A page's switcher between its pages goes in the window's toolbar, as a
    /// Mac's view switchers do; on iOS it sits under the navigation bar
    /// (`PluginScreenSwitcherControl`).
    static let switchersInToolbar = isMacCatalyst

    /// The most pane leaves a window keeps live at once; more go to overflow
    /// (`PanePresentation.resolve`). The iPad mini holds four within its
    /// memory budget; on the Mac the window's width binds first.
    static let livePaneLimit = isMacCatalyst ? 8 : 4

    /// Whether Quick Look can preview the file at `url`, by its type; the
    /// file need not exist yet. `QLPreviewController.canPreview` is unavailable
    /// to Mac Catalyst, so the Mac's file card offers Share and Save to Files
    /// only.
    @MainActor
    static func quickLookPreviews(_ url: URL) -> Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        QLPreviewController.canPreview(url as NSURL)
        #endif
    }
}
