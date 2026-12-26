import Foundation

// MARK: - Requests approved on this device (`capabilities.requestApprovals`)

/// The request is no longer what the person was shown: this is what it is now.
struct RequestApprovalChanged: Error {
    let now: RequestApproval
}

/// The server answered for another request than the one asked about.
struct RequestApprovalForeign: Error {}

extension APIClient {
    struct ApprovalChallenge: Decodable, Sendable {
        let nonce: String
        let person: String
    }

    struct ApprovalKeyChallenge: Decodable, Sendable {
        let nonce: String
        let person: String
        /// The name of the key this device enrolled before.
        let current: String?
    }

    func requestApproval(_ id: String) async throws -> RequestApproval {
        let approval = try await get(approvalPath(id), as: RequestApproval.self)
        guard approval.card.request == id else { throw RequestApprovalForeign() }
        return approval
    }

    func approvalChallenge(for shown: RequestApproval) async throws -> ApprovalChallenge {
        struct Body: Encodable { let print: String }
        let id = shown.card.request
        let data = try await postApproval("\(try approvalPath(id))/challenge", of: id, body: Body(print: shown.print))
        return try JSONDecoder().decode(ApprovalChallenge.self, from: data)
    }

    func approveRequest(_ id: String, nonce: String, signature: String) async throws {
        struct Body: Encodable { let nonce: String, signature: String }
        _ = try await postApproval(try approvalPath(id), of: id, body: Body(nonce: nonce, signature: signature))
    }

    func approvalKeyChallenge() async throws -> ApprovalKeyChallenge {
        try await post("/auth/approval-key/challenge", body: EmptyBody(), as: ApprovalKeyChallenge.self)
    }

    func enrolApprovalKey(_ publicKey: DevicePublicKey, nonce: String, signature: String, proof: String) async throws {
        struct Body: Encodable { let publicKey: DevicePublicKey, nonce: String, signature: String, proof: String }
        _ = try await put("/auth/approval-key", body: Body(publicKey: publicKey, nonce: nonce, signature: signature, proof: proof))
    }

    private func approvalPath(_ id: String) throws -> String { "/requests/\(try percentEncodePathSegment(id))/approval" }

    /// A 409 brings request `id` as it is now.
    private func postApproval<Body: Encodable>(_ path: String, of id: String, body: Body) async throws -> Data {
        let (data, response) = try await request("POST", path: path, body: body)
        if (response as? HTTPURLResponse)?.statusCode == 409, let now = try? JSONDecoder().decode(RequestApproval.self, from: data) {
            guard now.card.request == id else { throw RequestApprovalForeign() }
            throw RequestApprovalChanged(now: now)
        }
        try checkStatus(response, data: data)
        return data
    }
}
