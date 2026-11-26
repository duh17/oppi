import CryptoKit
import Foundation
@testable import Oppi

/// What a file server answers a test's read, as the real server does: the
/// bytes with a version named by their content, or — to a reader that holds
/// that version — `304` with no bytes.
func testFileRead(_ data: Data, at location: String, holding held: FileVersion?) -> FileRead {
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let version = FileVersion(location: location, etag: "\"sha256-\(digest)\"")
    return held == version ? .notModified(version) : .modified(data, version: version)
}

/// A workspace-file provider that serves `read`'s bytes as the server does
/// (`testFileRead`): versioned, and `304` to a holder of the current version.
func served(
    _ read: @escaping (_ workspaceID: String, _ path: String) async throws -> Data
) -> MarkdownResourceAccess.FetchWorkspaceFile {
    { workspaceID, path, held in testFileRead(try await read(workspaceID, path), at: "\(workspaceID)/\(path)", holding: held) }
}

/// A session-file provider served like `served(_:)` for workspace files.
func served(
    _ read: @escaping (_ workspaceID: String, _ sessionID: String, _ path: String) async throws -> Data
) -> MarkdownResourceAccess.FetchSessionFile {
    { workspaceID, sessionID, path, held in
        testFileRead(try await read(workspaceID, sessionID, path), at: "\(sessionID)/\(path)", holding: held)
    }
}

/// A host-file provider served like `served(_:)` for workspace files.
func served(_ read: @escaping (_ path: String) async throws -> Data) -> MarkdownResourceAccess.FetchHostFile {
    { path, held in testFileRead(try await read(path), at: path, holding: held) }
}

/// A file a test edits between reads, served by `testFileRead`. Counts the
/// reads that returned bytes and the `304`s separately.
final class TestServedFile: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    private var offline = false
    private var bodies = 0
    private var unchanged = 0

    init(_ data: Data?) { bytes = data }

    var data: Data? {
        get { lock.withLock { bytes } }
        set { lock.withLock { bytes = newValue } }
    }

    /// The server cannot be reached: reads fail without an answer.
    var unreachable: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    /// Reads that returned bytes.
    var bodyReads: Int { lock.withLock { bodies } }
    /// Reads answered `304`.
    var notModifiedReads: Int { lock.withLock { unchanged } }

    /// The read at `location`; a missing file throws a 404, an unreachable
    /// server a timeout.
    func read(at location: String, holding held: FileVersion?) throws -> FileRead {
        try lock.withLock {
            if offline { throw URLError(.timedOut) }
            guard let bytes else { throw APIError.server(status: 404, message: "File not found") }
            let read = testFileRead(bytes, at: location, holding: held)
            if case .notModified = read { unchanged += 1 } else { bodies += 1 }
            return read
        }
    }
}
