import Foundation

/// What the owner is asked: one call of one tool that is not read-only, on a server they added, from one of This
/// iPhone's sessions.
struct DeviceMcpApprovalRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let server: DeviceMcpServer
    let tool: String
    /// The arguments as the script passed them, pretty-printed.
    let arguments: String
    /// This device's own name: This iPhone or This iPad.
    let machine: String
    let sessionName: String?
    /// `provider/id`.
    let model: String?
    let expiresAt: Date

    /// "Run create_issue on linear?"
    var title: String { String(localized: "Run \(tool) on \(server.name)?") }

    /// The server's origin, where the arguments go: its host, and its port when it names one.
    var host: String {
        let host = server.url.host(percentEncoded: false) ?? server.url.absoluteString
        return server.url.port.map { "\(host):\($0)" } ?? host
    }
}
