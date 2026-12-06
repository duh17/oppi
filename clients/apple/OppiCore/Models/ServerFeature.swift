import Foundation

/// Server behaviour the owner switches off for every device (`features` in `/server/info`, a
/// toggle row in Server Settings). Only what the server itself runs has a switch; each device
/// hides a sidebar place in Edit Sidebar. A device Experiment only hides a feature that is
/// unfinished (`dev/architecture-client.md`, "Server features and Experiments").
enum ServerFeature: String, CaseIterable, Sendable {
    case schedules, mcp, liveStreams, providerAuth

    /// The switch's row title in Server Settings.
    var title: String {
        switch self {
        case .schedules: String(localized: "Schedules")
        case .mcp: String(localized: "MCP Servers")
        case .liveStreams: String(localized: "Live Streams")
        case .providerAuth: String(localized: "Provider Sign-In")
        }
    }

    /// What off does, for the switch's footer in Server Settings.
    var footer: String {
        switch self {
        case .schedules: String(localized: "Off pauses every schedule and hides Schedules. Turned back on, each schedule runs at its next time; times missed while it was off are skipped.")
        case .mcp: String(localized: "Off hides MCP Servers, and new sessions load no MCP tools.")
        case .liveStreams: String(localized: "Programs on this server's Mac can publish video (RTMP, on 127.0.0.1 only) for this server's devices to watch. Off by default; add a stream with oppi stream add.")
        case .providerAuth: String(localized: "Off hides Connect in Model Providers, and the server takes no new sign-in, API key, or sign-out. For a server whose providers are set up outside Oppi.")
        }
    }

    /// The switch where a server leaves it unset: on, except an opt-in feature with a footprint
    /// of its own. Live Streams opens a listener on the server's Mac, and a server from before
    /// it does not list it, so it is off there too.
    var isOnByDefault: Bool {
        self != .liveStreams
    }
}
