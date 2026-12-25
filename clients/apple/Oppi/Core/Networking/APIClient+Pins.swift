import Foundation

extension APIClient {
    /// Says this app reads pins of things: a server sends them to no other.
    private static let pinsPath = "/pins?draws=thing"

    /// `GET /pins`: every pin with what the server finds at its target now.
    func listPins() async throws -> PinsList {
        try await get(Self.pinsPath, as: PinsList.self)
    }

    /// `POST /pins`: pins `target`; a route already pinned answers its pin.
    func addPin(_ target: PaneRoute, label: String? = nil) async throws -> PinAddResult {
        struct Body: Encodable { let target: PaneRoute; let label: String? }
        return try await post(Self.pinsPath, body: Body(target: target, label: label), as: PinAddResult.self)
    }

    /// `PUT /pins`: the pins in this order with these labels; the rest are
    /// removed. A stale `baseRevision` throws `PinsRevisionConflict`.
    func savePins(baseRevision: Int, _ pins: [PinOrderEntry]) async throws -> PinsList {
        struct Body: Encodable { let baseRevision: Int; let pins: [PinOrderEntry] }
        let (data, response) = try await request("PUT", path: Self.pinsPath, body: Body(baseRevision: baseRevision, pins: pins))
        if (response as? HTTPURLResponse)?.statusCode == 409 {
            struct Conflict: Decodable { let current: PinsList }
            if let conflict = try? JSONDecoder().decode(Conflict.self, from: data) {
                throw PinsRevisionConflict(current: conflict.current)
            }
        }
        try checkStatus(response, data: data)
        return try JSONDecoder().decode(PinsList.self, from: data)
    }
}
