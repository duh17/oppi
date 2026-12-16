import Foundation

/// The last dictionary selection each server gave this device, per workspace (or All
/// Workspaces), so on-device dictation keeps its phrases when the server is slow, asleep or
/// out of reach. Kept in the app's defaults across launches; the phrases are not secret, but
/// they are never logged. Remove Server forgets a server's copy, and reads still in flight store
/// nothing for it until a pairing of the same id commits (`resumeServer(_:)`).
@MainActor
final class DictationDictionaryCache {
    static let shared = DictationDictionaryCache(defaults: .standard)

    let defaults: UserDefaults
    private var removedServerIds: Set<String> = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The selection last fetched for this scope, or nil when none was.
    func selection(serverId: String, workspaceId: String?) -> [String]? {
        scopes(serverId: serverId)[Self.scope(workspaceId)]
    }

    func store(_ selected: [String], serverId: String, workspaceId: String?) {
        guard !removedServerIds.contains(serverId) else { return }
        var scopes = scopes(serverId: serverId)
        guard scopes[Self.scope(workspaceId)] != selected else { return }
        scopes[Self.scope(workspaceId)] = selected
        defaults.set(scopes, forKey: Self.key(serverId: serverId))
    }

    /// Drops the server's copy and refuses later stores for it until `resumeServer(_:)`.
    func forget(serverId: String) {
        removedServerIds.insert(serverId)
        defaults.removeObject(forKey: Self.key(serverId: serverId))
    }

    /// A pairing of this id committed: its copy may be stored again.
    func resumeServer(_ serverId: String) {
        removedServerIds.remove(serverId)
    }

    /// Fetches every scope this device keeps for the server again (after its dictionary was
    /// edited here) and keeps what succeeds.
    func refresh(serverId: String, api: APIClient, timeout: Duration = .seconds(10)) async {
        for scope in scopes(serverId: serverId).keys {
            let workspaceId = scope.isEmpty ? nil : scope
            guard let fetched = await api.fetchDictationTakeDictionary(
                workspaceId: workspaceId, serverId: serverId, timeout: timeout
            ) else { continue }
            store(fetched.selected, serverId: serverId, workspaceId: workspaceId)
        }
    }

    private func scopes(serverId: String) -> [String: [String]] {
        defaults.dictionary(forKey: Self.key(serverId: serverId)) as? [String: [String]] ?? [:]
    }

    /// A workspace by its id; All Workspaces as the empty string, which no workspace id is.
    private static func scope(_ workspaceId: String?) -> String {
        workspaceId ?? ""
    }

    private static func key(serverId: String) -> String {
        "\(AppIdentifiers.subsystem).dictation.dictionaryCache.\(serverId)"
    }
}
