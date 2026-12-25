import Foundation

extension APIClient {
    /// `GET /things/<id>` (`capabilities.things`): the thing's kind and where it lives, asked before its
    /// name. A thing that is gone and one this person may not see are the same 404.
    func thing(_ id: String) async throws -> ServerThing {
        try await get("/things/\(try percentEncodePathSegment(id))", as: ServerThing.self)
    }

    /// `POST /links/resolve`: the `oppi://` link of one of the server's own web addresses; a 404 for an
    /// address that leads to nothing the app may open.
    func resolveLink(_ url: URL) async throws -> String {
        struct Body: Encodable { let url: String }
        struct Response: Decodable { let link: String }
        return try await post("/links/resolve", body: Body(url: url.absoluteString), as: Response.self).link
    }
}
