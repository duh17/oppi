import Foundation
import Testing
@testable import Oppi

/// `GET /data-sources/{source}/{file}` as the app asks it, against the answers in
/// `protocol/live-documents.json`, which the server's own reader produced.
@Suite("Source read API client", .serialized)
struct SourceReadAPIClientTests {
    private struct Fixture: Decodable {
        struct Read: Decodable {
            let request: String
            let status: Int
            let headers: [String: String]
            let body: JSONValue?
        }

        let reads: [Read]
    }

    private static func fixture(_ request: String) throws -> Fixture.Read {
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("live-documents.json"))
        return try #require(fixture.reads.first { $0.request.hasPrefix("GET \(request)") }, "no fixture read \(request)")
    }

    private static func answer(_ read: Fixture.Read, to request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let body: Data = switch read.body {
        case .string(let text)?: Data(text.utf8)
        case let value?: try JSONEncoder().encode(value)
        case nil: Data()
        }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: read.status, httpVersion: nil, headerFields: read.headers
        ))
        return (body, response)
    }

    @Test func aReadSendsItsParametersAndDefaultsAndKeepsTheAnswersVersionAndFreshness() async throws {
        let rows = try Self.fixture("/data-sources/sample/series.csv?top=3&default.range=24h&default.zone=x")
        let unchanged = try Self.fixture("/data-sources/sample/series.csv?top=3&default.range=24h (If-None-Match")
        let asked = OSAllocatedUnfairLockBox<[URLRequest]>([])
        let scope = TestURLProtocol.routeScope { request in
            asked.withLock { $0.append(request) }
            return try Self.answer(request.value(forHTTPHeaderField: "If-None-Match") == nil ? rows : unchanged, to: request)
        }
        defer { scope.end() }
        let client = makeTestURLProtocolClient()
        let path = try LiveDocumentSourcePath("datasource:sample/series.csv?top=3")

        let first = try await client.sourceRead(path, defaults: ["range": "24h", "zone": "a+b c"])
        let url = try #require(asked.withLock { $0.first?.url })
        #expect(url.path == "/data-sources/sample/series.csv")
        // The path's own parameter, then each default under its prefix; a `+` stays a plus.
        #expect(url.query(percentEncoded: true) == "top=3&default.range=24h&default.zone=a%2Bb%20c")
        guard case .modified(let data, let version) = first.read else {
            Issue.record("the first read returns bytes")
            return
        }
        #expect(String(decoding: data, as: UTF8.self).hasPrefix("t,value,note\n"))
        #expect(first.maxAge == 30)
        let held = try #require(version)
        #expect(held.etag == rows.headers["ETag"])

        // Holding that version, the same read is a 304 with its freshness renewed.
        let again = try await client.sourceRead(path, defaults: ["range": "24h", "zone": "a+b c"], holding: held)
        #expect(asked.withLock { $0.last?.value(forHTTPHeaderField: "If-None-Match") } == held.etag)
        guard case .notModified(let current) = again.read else {
            Issue.record("an unchanged answer is not read again")
            return
        }
        #expect(current == held)
        #expect(again.maxAge == 30)
    }

    @Test(arguments: [
        ("/data-sources/sampel/series.csv", 404, "unknown_data_source"),
        ("/data-sources/sample/series.csv?stat=avg", 400, "invalid_param"),
        ("/data-sources/sample/route.csv", 406, "wrong_format"),
        ("/data-sources/sample/series.csv?host=off", 422, "refused"),
        ("/data-sources/sample/slow.csv", 504, "timeout"),
    ])
    func aRefusalCarriesTheServersCodeAndWords(_ request: String, status: Int, code: String) async throws {
        let read = try Self.fixture(request)
        let scope = TestURLProtocol.routeScope { try Self.answer(read, to: $0) }
        defer { scope.end() }
        guard case .object(let body)? = read.body, case .object(let error)? = body["error"],
              case .string(let message)? = error["message"] else {
            Issue.record("the fixture read \(request) has no error body")
            return
        }
        await #expect(throws: LiveDocumentSourceError(status: status, code: code, message: message)) {
            _ = try await makeTestURLProtocolClient().sourceRead(try LiveDocumentSourcePath("datasource:sample/series.csv"), defaults: [:])
        }
    }

    @Test func aServerWithoutTheRouteIsAnOrdinaryNotFound() async throws {
        let scope = TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(#"{"error":"Not found"}"#.utf8), response)
        }
        defer { scope.end() }
        do {
            _ = try await makeTestURLProtocolClient().sourceRead(try LiveDocumentSourcePath("datasource:a/b.csv"), defaults: [:])
            Issue.record("a 404 throws")
        } catch APIError.server(let status, _) {
            #expect(status == 404)
        }
    }

    @Test func aFlatRefusalCarriesTheServersCodeAndWords() async throws {
        let scope = TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            let body = #"{"error":"No data source sampel on this server.","code":"unknown_data_source","param":"source"}"#
            return (Data(body.utf8), response)
        }
        defer { scope.end() }
        await #expect(throws: LiveDocumentSourceError(
            status: 404, code: "unknown_data_source", message: "No data source sampel on this server."
        )) {
            _ = try await makeTestURLProtocolClient().sourceRead(try LiveDocumentSourcePath("datasource:sampel/series.csv"), defaults: [:])
        }
    }

    @Test(arguments: [
        // Flat, the canonical body.
        (400, #"{"error":"stat must be one of avg, max.","code":"invalid_param","param":"stat"}"#,
         LiveDocumentSourceError(status: 400, code: "invalid_param", message: "stat must be one of avg, max.")),
        // Nested, as servers before the flip write it.
        (422, #"{"error":{"code":"refused","message":"Host reads are off.","param":"host"}}"#,
         LiveDocumentSourceError(status: 422, code: "refused", message: "Host reads are off.")),
        // A coded 401 is a credential failure, never a source's answer.
        (401, #"{"error":"Token expired.","code":"token_expired"}"#, nil),
        // A flat body without a code is any route's ordinary error.
        (404, #"{"error":"Not found"}"#, nil),
        (502, "<html>Bad gateway</html>", nil),
        (500, "", nil),
    ] as [(Int, String, LiveDocumentSourceError?)])
    func aRefusalBodyIsReadInEitherShape(_ status: Int, body: String, expected: LiveDocumentSourceError?) {
        #expect(LiveDocumentSourceError(status: status, body: Data(body.utf8)) == expected)
    }

    @Test func maxAgeIsReadFromCacheControl() {
        #expect(APIClient.maxAge("private, max-age=30") == 30)
        #expect(APIClient.maxAge("max-age=2147483648") == 2_147_483_648)
        #expect(APIClient.maxAge("private, no-cache") == nil)
        #expect(APIClient.maxAge("private, max-age=0") == nil)
        #expect(APIClient.maxAge(nil) == nil)
    }
}

/// A lock around a value a `Sendable` handler writes.
private final class OSAllocatedUnfairLockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
