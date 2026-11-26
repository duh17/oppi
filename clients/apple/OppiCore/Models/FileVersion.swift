import Foundation

/// One version of one file: where its bytes were read, and the server's
/// strong validator (`ETag`) for exactly those bytes.
///
/// Every cache of something derived from a file keys on this value, never on
/// a path or URL alone, so a changed file is a different key and a cache
/// cannot hand back what the file held before. The server sends a version on
/// every file read and answers a read that already holds it with `304`
/// (`dev/architecture-client.md`, "File-derived caches").
struct FileVersion: Hashable, Sendable {
    /// The address the bytes were read from (the request URL). Two locations
    /// with one tag are different versions: the tag is only unique per file.
    let location: String
    let etag: String

    /// A string key for `NSCache` and dictionaries keyed by strings.
    var cacheKey: String { "\(location)\u{1}\(etag)" }

    /// The version a response names, if it names one.
    init?(location: URL, response: URLResponse) {
        guard let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
              !etag.isEmpty else { return nil }
        self.init(location: location.absoluteString, etag: etag)
    }

    init(location: String, etag: String) {
        self.location = location
        self.etag = etag
    }

    /// The `If-None-Match` a read of `url` sends while holding this version:
    /// its tag, only when it was read from that same address (a tag is unique
    /// per file, not across them). Nil sends none, and the read returns bytes.
    func ifNoneMatch(for url: URL) -> String? {
        location == url.absoluteString ? etag : nil
    }
}

/// What a versioned read returns: a new body with its version, or — when the
/// reader already held the current version — that version, unchanged.
enum VersionedRead<Body: Sendable>: Sendable {
    /// The new body. `version` is nil when the server named none; such a body
    /// may be shown but never cached.
    case modified(Body, version: FileVersion?)
    /// `304 Not Modified`: the held copy is current.
    case notModified(FileVersion)

    /// The body of a read that held no version (it always returns one).
    var data: Body? {
        if case .modified(let body, _) = self { return body }
        return nil
    }

    /// The version the reader holds after this read.
    var version: FileVersion? {
        switch self {
        case .modified(_, let version): version
        case .notModified(let version): version
        }
    }
}

/// A file's bytes, or `304` to the version held.
typealias FileRead = VersionedRead<Data>

/// The newest version each cache-facing name was last read at.
///
/// A view names a file by what it already has before any request (an image's
/// URL, a media source's identity). It finds that name's version here, finds
/// its cached copy under the version, shows it, and asks the server again
/// with `If-None-Match`. Whichever reader sees a new version records it, so
/// every cache keyed on the old one misses from then on.
@MainActor
final class FileVersionIndex {
    static let shared = FileVersionIndex()

    /// Names held before the index starts over. Forgetting only costs one
    /// unconditional read per name, so a simple bound is enough.
    static let capacity = 4_096

    private var versions: [String: FileVersion] = [:]

    func version(for name: String) -> FileVersion? {
        versions[name]
    }

    /// Record the version a read of `name` returned. A read with no version
    /// forgets the name: its bytes cannot be cached, so no cached copy is current.
    func record(_ version: FileVersion?, for name: String) {
        guard let version else {
            versions[name] = nil
            return
        }
        if versions[name] == nil, versions.count >= Self.capacity {
            versions.removeAll(keepingCapacity: true)
        }
        versions[name] = version
    }
}
