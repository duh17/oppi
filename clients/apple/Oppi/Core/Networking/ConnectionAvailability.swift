/// What a connection is doing while it has no API client: whether an attempt is
/// on its way by itself, or whether nothing brings a client back without the
/// person. The words a screen shows for it live with the screen's states
/// (`LoadStateContent.swift`): this is the connection's fact, not its copy.
enum ConnectionAvailability: Equatable {
    /// An attempt is on its way now or on a timer: a route rebuild between its
    /// teardown and its commit, a setup pass running, or a failure that waits
    /// retry.
    case reconnecting
    /// The server stopped answering while the app is in front, and still has its
    /// time to wake (`ServerWakeWindow`): retries run every few seconds, and the
    /// screen says it is connecting to that server.
    case waking(serverName: String)
    /// Nothing is coming without the person: a terminal answer, a failure only a
    /// boundary or a Retry restarts, or no server behind the connection at all.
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
