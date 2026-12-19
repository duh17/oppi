import Foundation

/// Which sections of a native list page the person folded, kept on this device across launches and
/// servers: one `[section id: folded]` map per page under `<subsystem>.listFolds.<page>`. A section
/// they never folded opens expanded. A page draws a fold with `ListSection(fold:)`.
@MainActor
struct ListFoldMemory {
    private let key: String
    private let defaults: UserDefaults

    init(page: String, defaults: UserDefaults = .standard) {
        key = "\(AppIdentifiers.subsystem).listFolds.\(page)"
        self.defaults = defaults
    }

    func isFolded(_ sectionID: String) -> Bool {
        folds[sectionID] ?? false
    }

    func setFolded(_ folded: Bool, for sectionID: String) {
        var folds = folds
        folds[sectionID] = folded
        defaults.set(folds, forKey: key)
    }

    private var folds: [String: Bool] {
        defaults.object(forKey: key) as? [String: Bool] ?? [:]
    }
}
