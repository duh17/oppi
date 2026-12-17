import Foundation

/// Preferred transport path selected for a server connection.
enum ConnectionTransportPath: String, Sendable, Equatable {
    case paired
    case lan
    /// The server's owner Unix socket (`~/.config/oppi/run/oppi.sock`) on the same Mac.
    case unix
}

/// How the app reaches a server connection. `inProcess` is the on-device host
/// mounted directly in the app (no network path or pairing).
enum ConnectionTransportKind: Sendable, Equatable {
    case network
    case inProcess
}
