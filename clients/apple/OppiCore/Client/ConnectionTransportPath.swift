import Foundation

/// Preferred transport path selected for a server connection.
enum ConnectionTransportPath: String, Sendable, Equatable {
    case paired
    case lan
    /// The server's owner Unix socket (`~/.config/oppi/run/oppi.sock`) on the same Mac.
    case unix
}
