import Foundation
@testable import Oppi

/// Read-only `PageSource` confined to a local `file://` folder, for test fixtures that
/// serve a page's sibling files. The root's real path is pinned when the source is
/// made; every read walks the normalized path one component at a time with
/// `openat(..., O_NOFOLLOW)`.
struct FixtureFolderPageSource: PageSource {
    static let defaultMaxReadBytes = ConfinedLocalFile.defaultMaxReadBytes

    let rootURL: URL
    let maxBytes: Int
    /// The root's real path when the source was made; nil when it did not exist.
    private let rootRealPath: String?

    init(rootURL: URL, maxBytes: Int = defaultMaxReadBytes) {
        let rootURL = rootURL.standardizedFileURL
        self.rootURL = rootURL
        self.maxBytes = maxBytes
        let didAccess = rootURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { rootURL.stopAccessingSecurityScopedResource() }
        }
        self.rootRealPath = ConfinedLocalFile.realpathString(rootURL.path)
    }

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        return try await Task.detached(priority: .userInitiated) { [self] in
            try ConfinedLocalFile.readSync(
                normalizedRelativePath: normalized,
                rootURL: rootURL,
                rootRealPath: rootRealPath,
                maxBytes: maxBytes
            )
        }.value
    }
}
