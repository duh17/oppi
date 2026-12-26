import Foundation

/// What this device's person allowed: views of one MCP server, on one paired server, that reach these places. A page that
/// names another place asks again. Withdrawn in Settings › Privacy & Security; gone with the paired server.
@MainActor @Observable
final class McpAppConsent {
    struct Grant: Codable, Equatable, Hashable, Sendable {
        let serverID: String
        /// `McpAppRef.Server`.
        let mcpServer: String
        let name: String
        /// `McpAppReach.hosts`.
        let hosts: [String]
    }

    static let device = McpAppConsent(defaults: .standard)
    private static let key = "mcpApps.allowed"

    private let defaults: UserDefaults
    private(set) var grants: [Grant]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        grants = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Grant].self, from: $0) } ?? []
    }

    func allows(_ asked: Grant) -> Bool {
        grants.contains { isSameServer($0, asked) && Set(asked.hosts).isSubset(of: $0.hosts) }
    }

    /// Each yes is kept as it was asked: a page runs when one of them holds for all its places. Two joined would let one
    /// page carry to a place what the person allowed another page of the server alone.
    func allow(_ asked: Grant) {
        save(grants.filter { !(isSameServer($0, asked) && Set($0.hosts).isSubset(of: asked.hosts)) } + [asked])
    }

    /// One for each server, with the places of all its pages: for a list, not for a page.
    var servers: [Grant] {
        var seen: [Grant] = []
        for grant in grants where !seen.contains(where: { isSameServer($0, grant) }) {
            let hosts = Set(grants.filter { isSameServer($0, grant) }.flatMap(\.hosts)).sorted()
            seen.append(Grant(serverID: grant.serverID, mcpServer: grant.mcpServer, name: grant.name, hosts: hosts))
        }
        return seen
    }

    private func isSameServer(_ one: Grant, _ other: Grant) -> Bool { one.serverID == other.serverID && one.mcpServer == other.mcpServer }

    func withdraw(_ grant: Grant) { save(grants.filter { !isSameServer($0, grant) }) }
    func withdrawAll(serverID: String) { save(grants.filter { $0.serverID != serverID }) }

    private func save(_ next: [Grant]) {
        guard next != grants else { return }
        grants = next
        if next.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(try? JSONEncoder().encode(next), forKey: Self.key) }
    }
}
