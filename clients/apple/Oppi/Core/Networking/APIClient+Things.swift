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

    // MARK: Things in a chat (`capabilities.chatOffers`)

    /// `GET /sessions/<id>/offers`: what "+" offers in this chat beside the app's own.
    func chatOffers(_ sessionId: String) async throws -> [ChatOffer] {
        struct Response: Decodable { let offers: [ChatOffer] }
        return try await get("/sessions/\(try percentEncodePathSegment(sessionId))/offers", as: Response.self).offers
    }

    /// How long finding or making what was offered may take, here and on the server.
    static let chatOfferLimit: TimeInterval = 15

    /// `POST /sessions/<id>/offers/<offer>`: finds or makes the thing, however often it is asked, and answers its link.
    func openChatOffer(_ offer: String, in sessionId: String) async throws -> String {
        struct Response: Decodable { let link: String }
        let path = "/sessions/\(try percentEncodePathSegment(sessionId))/offers/\(try percentEncodePathSegment(offer))"
        let (data, response) = try await request("POST", path: path, timeoutInterval: Self.chatOfferLimit)
        try checkStatus(response, data: data)
        return try JSONDecoder().decode(Response.self, from: data).link
    }

    /// `GET /sessions/<id>/things`: what that chat itself has made, of every kind the server knows, as the app lists
    /// it. A chat the person may not read answers as a refusal, and without Roam's pages the list is empty.
    func chatThings(_ sessionId: String) async throws -> [ThingCard] {
        struct Response: Decodable { let things: [ThingCard] }
        return try await get("/sessions/\(try percentEncodePathSegment(sessionId))/things", as: Response.self).things
    }

    /// `GET /things/<id>/mention`: the thing as a chip for a message to chat `sessionId`, else to the one it lives in.
    /// A 400 says in words why that chat's agents get nothing of it.
    func thingChip(_ id: String, for sessionId: String?) async throws -> ThingCard {
        struct Response: Decodable { let chip: ThingCard }
        let path = "/things/\(try percentEncodePathSegment(id))/mention"
        let query = try sessionId.map { "?session=\(try percentEncodePathSegment($0))" } ?? ""
        return try await get(path + query, as: Response.self).chip
    }
}
