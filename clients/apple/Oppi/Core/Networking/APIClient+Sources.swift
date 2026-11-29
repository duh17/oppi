import Foundation

/// One answer of a data source read: the bytes (CSV or GeoJSON) with their version,
/// or `304` to the version held, and how long the answer stays fresh.
struct LiveDocumentSourceRead: Sendable {
    let read: FileRead
    /// The answer's `Cache-Control: max-age`, in seconds; nil when the source
    /// named none (the server says `no-cache`), so the block asks again only
    /// when it is opened, pulled, or its controls change.
    let maxAge: TimeInterval?
}

/// A data source read the server answered with a refusal: its status, its code
/// (`unknown_data_source`, `invalid_param`, `refused`, …) and the words it wrote for
/// the person reading the document (`protocol/live-documents.json`).
struct LiveDocumentSourceError: Error, Equatable {
    let status: Int
    let code: String?
    let message: String
}

extension APIClient {
    /// `GET /data-sources/{source}/{file}`: one read of a plugin's data source, with the
    /// path's own parameters and `defaults` (the document's control values) as
    /// `default.<name>`. `path` passed the grammar when it was parsed, so the
    /// request can name only a data source read. Holding `held`, an unchanged answer
    /// comes back as `.notModified` with its new freshness.
    func sourceRead(
        _ path: LiveDocumentSourcePath,
        defaults: [String: String],
        holding held: FileVersion? = nil
    ) async throws -> LiveDocumentSourceRead {
        let url = try makeURL(
            pathSegments: ["data-sources", path.source, path.file],
            queryItems: path.query(defaults: defaults)
        )
        let ifNoneMatch = held?.ifNoneMatch(for: url)
        let (data, response) = try await performAuthorized {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
            return request
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        let maxAge = Self.maxAge(http.value(forHTTPHeaderField: "Cache-Control"))
        if let held, ifNoneMatch != nil, http.statusCode == 304 {
            return LiveDocumentSourceRead(read: .notModified(held), maxAge: maxAge)
        }
        guard (200 ... 299).contains(http.statusCode) else {
            if let refusal = try? JSONDecoder().decode(SourceRefusal.self, from: data) {
                throw LiveDocumentSourceError(
                    status: http.statusCode, code: refusal.error.code, message: refusal.error.message
                )
            }
            // Not a source's answer: a credential failure, or a server without the route.
            try checkStatus(response, data: data)
            throw LiveDocumentSourceError(status: http.statusCode, code: nil, message: "")
        }
        return LiveDocumentSourceRead(
            read: .modified(data, version: FileVersion(location: url, response: response)),
            maxAge: maxAge
        )
    }

    /// The seconds of a `Cache-Control`'s `max-age`, when it names one.
    static func maxAge(_ cacheControl: String?) -> TimeInterval? {
        guard let cacheControl else { return nil }
        for directive in cacheControl.split(separator: ",") {
            let parts = directive.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "max-age", let seconds = TimeInterval(parts[1]),
                  seconds > 0 else { continue }
            return seconds
        }
        return nil
    }

    /// `{ "error": { "code", "message", "param"? } }`.
    private struct SourceRefusal: Decodable {
        struct Body: Decodable {
            let code: String
            let message: String
        }

        let error: Body
    }
}
