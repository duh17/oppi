/// Pure logic for multi-server selection, extracted for testability.
enum ServerSelection {
    static func resolve(selectedId: String?, from servers: [PairedServer]) -> PairedServer? {
        if let selectedId, let match = servers.first(where: { $0.id == selectedId }) { return match }
        return servers.first
    }

    /// Opened host jobs follow the pill's active host. Frozen route IDs are a fallback.
    static func resolveVisible(
        activeId: String?,
        frozenId: String?,
        from servers: [PairedServer]
    ) -> PairedServer? {
        resolve(selectedId: activeId ?? frozenId, from: servers)
    }
}
