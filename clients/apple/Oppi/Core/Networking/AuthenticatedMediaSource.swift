import Foundation

/// Bearer-authenticated media endpoint for AVFoundation resource loading.
///
/// The auth token stays in the `Authorization` header. It is never embedded in
/// the media URL that AVPlayer sees. The loader resolves a fresh bearer via
/// `authorizationProvider` on every range request, so long playback outlives a
/// short-lived access token.
struct AuthenticatedMediaSource: Sendable {
    let url: URL
    /// Returns the full `Authorization` header value (`Bearer …`), resolved per
    /// request so media playback refreshes instead of snapshotting one bearer.
    let authorizationProvider: @Sendable () async throws -> String
    let tlsCertFingerprint: String?
    let tlsServerName: String?
    let contentTypeHint: String?
    let sourceFileExtension: String?
    /// `/files/current/media-info` for the same file. Nil for sources the
    /// server cannot describe (session attachments).
    let mediaInfoURL: URL?
    /// The API client's long-lived session, pinned to this server: a version
    /// check reuses its warm connection instead of a new handshake. Nil for
    /// sources built outside a client (tests, static credentials).
    let session: URLSession?
    /// The address names whatever track a data source answers now, not one
    /// file (`APIClient.makeSourceTrackMediaSource`). A playback keeps the
    /// version its first response named: every later range asks for that one
    /// (`If-Range`), so a range of a newer track is never joined to an older
    /// one, and a resume position is kept per version (`resumeKey`).
    let pinsVersion: Bool

    init(
        url: URL,
        authorizationProvider: @escaping @Sendable () async throws -> String,
        tlsCertFingerprint: String?,
        tlsServerName: String? = nil,
        contentTypeHint: String?,
        sourceFileExtension: String?,
        mediaInfoURL: URL? = nil,
        session: URLSession? = nil,
        pinsVersion: Bool = false
    ) {
        self.session = session
        self.url = url
        self.authorizationProvider = authorizationProvider
        self.tlsCertFingerprint = tlsCertFingerprint
        self.tlsServerName = tlsServerName
        self.contentTypeHint = contentTypeHint
        self.sourceFileExtension = sourceFileExtension
        self.mediaInfoURL = mediaInfoURL
        self.pinsVersion = pinsVersion
    }

    /// Convenience for tests and static-credential callers.
    init(
        url: URL,
        authorizationHeaderValue: String,
        tlsCertFingerprint: String?,
        tlsServerName: String? = nil,
        contentTypeHint: String?,
        sourceFileExtension: String?,
        mediaInfoURL: URL? = nil
    ) {
        self.init(
            url: url,
            authorizationProvider: { authorizationHeaderValue },
            tlsCertFingerprint: tlsCertFingerprint,
            tlsServerName: tlsServerName,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension,
            mediaInfoURL: mediaInfoURL
        )
    }

    var identity: String {
        [
            url.absoluteString,
            tlsCertFingerprint ?? "",
            tlsServerName ?? "",
            contentTypeHint ?? "",
            sourceFileExtension ?? ""
        ].joined(separator: "|")
    }

    /// Where a resume position is kept: by the address, which names one file;
    /// for a source's track (`pinsVersion`), by the address and the version
    /// (`ETag`) its playback was served, so a source whose track changed never
    /// resumes inside another recording. Nil, and nothing kept, until a
    /// response named that version.
    func resumeKey(servedVersion: String?) -> String? {
        guard pinsVersion else { return url.absoluteString }
        guard let servedVersion, !servedVersion.isEmpty else { return nil }
        return "\(url.absoluteString)|\(servedVersion)"
    }

    /// Fetch the complete media file only for an explicit export/share action.
    /// Playback continues to use range requests through the AV resource loader.
    func loadFileData(configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
        try await authenticatedGET(url, configuration: configuration)
    }

    /// Downloads the complete file to `destination` for Share, reporting bytes
    /// as they arrive, resuming after a dropped connection and verifying the
    /// server's digest (`ResumableFileDownload`). Nothing is held in memory,
    /// so a long video costs disk only. Cancelling the task stops the transfer
    /// and leaves no file. A refused request throws `FileDownloadError.rejected`
    /// with the server's status and words.
    func downloadFile(
        to destination: URL,
        configuration: URLSessionConfiguration,
        onProgress: @escaping @Sendable (FileDownloadProgress) -> Void
    ) async throws {
        try await resumableDownload(configuration: configuration).run(to: destination, onProgress: onProgress)
    }

    /// This file's download, through the same bearer and pinned certificate as playback.
    func resumableDownload(configuration: URLSessionConfiguration) -> ResumableFileDownload {
        let endpoint = downloadEndpoint(configuration: configuration)
        return ResumableFileDownload { endpoint }
    }

    /// Where a download of this file goes, for one attempt.
    func downloadEndpoint(configuration: URLSessionConfiguration) -> ResumableFileDownload.Endpoint {
        ResumableFileDownload.Endpoint(
            url: url,
            authorizationProvider: authorizationProvider,
            pinnedLeafFingerprint: tlsCertFingerprint,
            expectedServerName: tlsServerName,
            configuration: configuration
        )
    }

    /// What a HEAD says about the file: its size, when it last changed, and
    /// its version. Holding a version of this source asks with
    /// `If-None-Match`; an unchanged file answers `304`, returned as a head
    /// that carries only the held version. A refused request throws
    /// `FileDownloadError.rejected` with its status.
    ///
    /// It goes through the client's `session` when the source has one;
    /// otherwise a one-off session built from `configuration`.
    func loadFileHead(
        configuration: URLSessionConfiguration = .ephemeral,
        holding held: FileVersion? = nil
    ) async throws -> RemoteFileHead {
        let authorization = try await authorizationProvider()
        guard !authorization.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(held?.ifNoneMatch(for: url), forHTTPHeaderField: "If-None-Match")

        let (_, response) = try await pinnedData(for: request, configuration: configuration)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if let held, held.ifNoneMatch(for: url) != nil, http.statusCode == 304 {
            return RemoteFileHead(byteCount: nil, modifiedAt: nil, version: held)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FileDownloadError.rejected(status: http.statusCode, message: nil)
        }
        return RemoteFileHead(response: http, location: url)
    }

    /// Header-derived length, format and tags, without downloading audio bytes.
    /// Nil when the source has no media-info route or the body is not one;
    /// each field the server could not read is nil.
    func loadMediaInfo(
        configuration: URLSessionConfiguration = .ephemeral
    ) async throws -> MediaInfo? {
        guard let mediaInfoURL else { return nil }
        let data = try await authenticatedGET(mediaInfoURL, configuration: configuration)
        guard let info = try? JSONDecoder().decode(MediaInfo.self, from: data) else { return nil }
        let duration = info.durationSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        return MediaInfo(durationSeconds: duration, format: info.format, tags: info.tags, artwork: info.artwork)
    }

    /// A data source's track label (`{track}/media-info`: the file's length,
    /// format and cover, with the answer's words over its tags), or why there
    /// is none in the server's own words: `LiveDocumentSourceError` with the
    /// read's refusal. A server without track labels, from before audio
    /// sources, is asked one byte of the track instead, whose refusal names
    /// the source ("no data source … on this server").
    func loadSourceTrackLabel() async throws -> MediaInfo {
        guard let mediaInfoURL else { throw LiveDocumentSourceError(status: 404, code: nil, message: "") }
        let (data, status) = try await authorizedRead(mediaInfoURL, range: nil)
        if (200..<300).contains(status) {
            guard let info = try? JSONDecoder().decode(MediaInfo.self, from: data) else {
                return MediaInfo(durationSeconds: nil, format: nil, tags: nil, artwork: nil)
            }
            let duration = info.durationSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            return MediaInfo(durationSeconds: duration, format: info.format, tags: info.tags, artwork: info.artwork)
        }
        if let refusal = LiveDocumentSourceError(status: status, body: data) { throw refusal }
        let (trackData, trackStatus) = try await authorizedRead(url, range: "bytes=0-0")
        if (200..<300).contains(trackStatus) {
            return MediaInfo(durationSeconds: nil, format: nil, tags: nil, artwork: nil)
        }
        throw LiveDocumentSourceError(status: trackStatus, body: trackData)
            ?? LiveDocumentSourceError(status: trackStatus, code: nil, message: "")
    }

    /// One GET through this source's bearer and pinned certificate, whatever its status.
    private func authorizedRead(_ url: URL, range: String?) async throws -> (Data, Int) {
        let authorization = try await authorizationProvider()
        guard !authorization.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(range, forHTTPHeaderField: "Range")
        let (data, response) = try await pinnedData(for: request, configuration: .ephemeral)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http.statusCode)
    }

    /// `/files/current/media-artwork` for the same file: the media-info route's
    /// sibling, so a source the server can describe can also show its cover.
    var artworkURL: URL? {
        mediaInfoURL.map { $0.deletingLastPathComponent().appending(path: "media-artwork") }
    }

    /// The cover the file embeds, holding the version last read: an unchanged
    /// file answers `304`. Throws `FileDownloadError.rejected` with the status
    /// for a refused read (404: no cover).
    func loadArtwork(holding held: FileVersion?) async throws -> FileRead {
        guard let artworkURL else { throw FileDownloadError.rejected(status: 404, message: nil) }
        return try await versionedRead(artworkURL, range: nil, holding: held)
    }

    /// The file's first `count` bytes, all of a shorter one, holding the
    /// version last read: an unchanged file answers `304`. Throws
    /// `FileDownloadError.rejected` with the status for a refused read.
    func loadBeginning(_ count: Int, holding held: FileVersion?) async throws -> FileRead {
        do {
            return try await versionedRead(url, range: "bytes=0-\(count - 1)", holding: held)
        } catch FileDownloadError.rejected(status: 416, _) {
            // An empty file has no range.
            return .modified(Data(), version: nil)
        }
    }

    private func versionedRead(_ url: URL, range: String?, holding held: FileVersion?) async throws -> FileRead {
        let authorization = try await authorizationProvider()
        guard !authorization.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue(held?.ifNoneMatch(for: url), forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await pinnedData(for: request, configuration: .ephemeral)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if let held, held.ifNoneMatch(for: url) != nil, http.statusCode == 304 {
            return .notModified(held)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FileDownloadError.rejected(status: http.statusCode, message: nil)
        }
        return .modified(data, version: FileVersion(location: url, response: http))
    }

    /// One request through the client's pinned `session`, else a one-off
    /// session that pins the same certificate.
    private func pinnedData(
        for request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> (Data, URLResponse) {
        if let session { return try await session.data(for: request) }
        let delegate = AuthenticatedMediaFileDownloadDelegate(
            pinnedLeafFingerprint: tlsCertFingerprint,
            expectedServerName: tlsServerName
        )
        TunnelRoute.apply(to: configuration, route: .forHost(request.url?.host))
        let oneOff = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { oneOff.finishTasksAndInvalidate() }
        return try await oneOff.data(for: request)
    }

    private func authenticatedGET(
        _ url: URL,
        configuration: URLSessionConfiguration
    ) async throws -> Data {
        let authorization = try await authorizationProvider()
        guard !authorization.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let delegate = AuthenticatedMediaFileDownloadDelegate(
            pinnedLeafFingerprint: tlsCertFingerprint,
            expectedServerName: tlsServerName
        )
        TunnelRoute.apply(to: configuration, route: .forHost(url.host))
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

/// Keeps file sharing on the same TLS trust boundary as range playback and
/// refuses redirects so an Authorization header cannot be replayed elsewhere.
class AuthenticatedMediaFileDownloadDelegate: NSObject, @unchecked Sendable,
    URLSessionDelegate, URLSessionTaskDelegate {
    private let trustDelegate: PinnedServerTrustDelegate

    init(pinnedLeafFingerprint: String?, expectedServerName: String?) {
        trustDelegate = PinnedServerTrustDelegate(
            pinnedLeafFingerprint: pinnedLeafFingerprint,
            expectedServerName: expectedServerName
        )
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        trustDelegate.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        trustDelegate.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Bytes of a file download so far. `expected` is nil when the response
/// states no length. `reconnecting` while the connection dropped and the
/// download waits to resume from `received`.
struct FileDownloadProgress: Sendable, Equatable {
    let received: Int64
    let expected: Int64?
    var reconnecting = false
}

/// A file's size, modification time, version and type, from the headers of a HEAD.
struct RemoteFileHead: Sendable, Equatable {
    let byteCount: Int64?
    let modifiedAt: Date?
    let version: FileVersion?
    /// The type the server named, for an address whose path does not say it (a source's track).
    let contentType: String?

    init(byteCount: Int64?, modifiedAt: Date?, version: FileVersion? = nil, contentType: String? = nil) {
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.version = version
        self.contentType = contentType
    }

    init(response: HTTPURLResponse, location: URL) {
        contentType = response.mimeType
        let length = response.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
        byteCount = length.flatMap { $0 >= 0 ? $0 : nil }
        modifiedAt = response.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate)
        version = FileVersion(location: location, response: response)
    }

    /// An HTTP date (`Wed, 04 Mar 2026 05:06:07 GMT`, RFC 9110).
    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

enum FileDownloadError: Error, Equatable {
    /// The server answered with a status that is not success: 413 for a file
    /// over its size limit for the kind. `message` is its JSON `error`, when
    /// it sent one.
    case rejected(status: Int, message: String?)
    /// The finished file's SHA-256 is not the one the server sent: it
    /// changed or was damaged in transfer. Nothing is kept.
    case digestMismatch
}
