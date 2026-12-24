/// The connection's one answer to "is this server connected?": `.connected`
/// while a committed route has its API client, otherwise what the connection is
/// doing without one: whether an attempt is on its way by itself, or whether
/// nothing brings a client back without the person. The words a screen shows
/// for it live with the screen's states (`LoadStateContent.swift`): this is the
/// connection's fact, not its copy.
enum ConnectionAvailability: Equatable {
    /// A committed route with its API client installed: the server is reachable,
    /// and catalog freshness says whether its data is current.
    case connected
    /// An attempt is on its way and none has failed before it: a route rebuild
    /// between its teardown and its commit, or a setup pass running.
    case reconnecting
    /// The server stopped answering a few seconds ago while the app is in front
    /// (`ServerWakeWindow.showsWaking`): retries run every few seconds, and the
    /// screen says it is connecting to that server.
    case waking(serverName: String)
    /// The last attempt failed, whether or not a timer tries again, or no server
    /// is behind the connection at all.
    case offline
    /// The server refused this device's pairing: no retry and no retry button
    /// brings it back, only pairing again does. The screen's copy says so instead
    /// of calling the server offline (`LoadStateContent.swift`).
    case unpaired(serverName: String)
    /// The server is bound to WireGuard and its tunnel is not there (the
    /// configuration is missing or unreadable, or the tunnel did not start).
    /// It is never tried directly; a boundary or Retry tries the tunnel again.
    case wireGuardUnavailable(WireGuardRouteError)
}
