import Foundation
@testable import Oppi

/// Pages from memory, by their path.
struct MemoryPageSource: PageSource {
    let files: [String: (Data, String)]

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard let entry = files[normalized] else {
            throw PageSourceError.notFound
        }
        return entry
    }
}
