import Foundation
import Observation
import OSLog
import PiDeviceKit

private let storeLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "DeviceMCP")

/// One MCP server the owner added for This iPhone's sessions, reached over Streamable HTTP. Its tools are
/// `mcp__<name>__<tool>`. Secrets are not here: sign-in tokens, a pasted token and a client secret live in the
/// Keychain (`DeviceMcpCredentials`).
struct DeviceMcpServer: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    var name: String
    var url: URL
    var enabled: Bool
    /// A client registered ahead of time with the server's authorization server; nil registers dynamically.
    var clientId: String?
}

/// A tool the owner chose Always Allow for, on one server.
struct DeviceMcpGrant: Codable, Hashable, Sendable {
    let server: UUID
    let tool: String
}

/// What the owner typed in the add sheet, checked: the name scripts use and a URL a session may reach. URLs come only
/// from the owner, never the model.
enum DeviceMcpServerInput {
    struct Failure: Error, Equatable {
        let message: String
    }

    /// The name `phone` belongs to the phone tools' own server.
    static let reservedNames: Set<String> = ["phone"]

    static func validate(name rawName: String, url rawURL: String, taken: [DeviceMcpServer]) -> Result<(name: String, url: URL), Failure> {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard name.range(of: #"^[a-z][a-z0-9_]{0,31}$"#, options: .regularExpression) != nil else {
            return .failure(Failure(message: String(localized: "Use a short name of lowercase letters, digits and _, starting with a letter.")))
        }
        guard !reservedNames.contains(name) else {
            return .failure(Failure(message: String(localized: "The name \(name) is taken by Phone Tools.")))
        }
        guard !taken.contains(where: { $0.name == name }) else {
            return .failure(Failure(message: String(localized: "Another server is named \(name).")))
        }
        let validated: PiEndpointURLValidation
        switch PiEndpointURLPolicy.validate(urlString: rawURL) {
        case .success(let value): validated = value
        case .failure(let failure): return .failure(Failure(message: failure.message))
        }
        let url = validated.url
        guard url.user == nil, url.password == nil, url.fragment == nil else {
            return .failure(Failure(message: String(localized: "Enter the server's URL without a user name, password or #fragment.")))
        }
        // Two servers at one canonical URL would share one sign-in.
        let key = DeviceMcpCredentials.resource(of: url) ?? url
        if let other = taken.first(where: { (DeviceMcpCredentials.resource(of: $0.url) ?? $0.url) == key }) {
            return .failure(Failure(message: String(localized: "The server \(other.name) already uses this URL.")))
        }
        return .success((name, url))
    }
}

/// The servers and Always Allow grants, in `Application Support/<app>/DeviceMCP/servers.json`: outside every
/// workspace folder an agent's tools reach, and never sent anywhere. Settings › Experiments › MCP Servers edits it.
@MainActor @Observable
final class DeviceMcpServerStore {
    private struct Saved: Codable {
        var servers: [DeviceMcpServer] = []
        var grants: Set<DeviceMcpGrant> = []
    }

    private(set) var servers: [DeviceMcpServer]
    private(set) var grants: Set<DeviceMcpGrant>
    @ObservationIgnored private let fileURL: URL

    static func appDefault(fileManager: FileManager = .default) -> URL {
        AppLibrary.applicationSupport(fileManager: fileManager).appendingPathComponent("DeviceMCP", isDirectory: true)
    }

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("servers.json")
        let saved = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        servers = saved.servers
        grants = saved.grants
    }

    func server(_ id: UUID) -> DeviceMcpServer? {
        servers.first { $0.id == id }
    }

    func add(_ server: DeviceMcpServer) {
        servers.append(server)
        save()
    }

    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let index = servers.firstIndex(where: { $0.id == id }), servers[index].enabled != enabled else { return }
        servers[index].enabled = enabled
        save()
    }

    /// Drops the server and its grants; when the file can't be written, nothing changes.
    func remove(_ id: UUID) throws {
        let kept = servers.filter { $0.id != id }
        let keptGrants = grants.filter { $0.server != id }
        try write(Saved(servers: kept, grants: keptGrants))
        servers = kept
        grants = keptGrants
    }

    func allows(_ tool: String, on server: UUID) -> Bool {
        grants.contains(DeviceMcpGrant(server: server, tool: tool))
    }

    func allowAlways(_ tool: String, on server: UUID) {
        guard grants.insert(DeviceMcpGrant(server: server, tool: tool)).inserted else { return }
        save()
    }

    func revoke(_ grant: DeviceMcpGrant) {
        guard grants.remove(grant) != nil else { return }
        save()
    }

    private func save() {
        do {
            try write(Saved(servers: servers, grants: grants))
        } catch {
            storeLogger.error("Saving MCP servers failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func write(_ saved: Saved) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(saved).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
