import Foundation

extension APIClient {
    /// `GET /vault/status`: credential vault mode, per-provider coverage, approved routes,
    /// and refused requests waiting for approval (never secrets).
    ///
    /// Returns `nil` when the server answers 404 (an older server without the vault route).
    func getVaultStatus() async throws -> VaultStatus? {
        do {
            return try await get("/vault/status", as: VaultStatus.self)
        } catch let APIError.server(status, _) where status == 404 {
            return nil
        } catch let APIError.codedServer(status, _, _) where status == 404 {
            return nil
        }
    }

    /// `GET /vault/broker-key`: long-lived X-Wing public key and brokerKeyId.
    func getVaultBrokerKey() async throws -> VaultBrokerKeyResponse {
        try await get("/vault/broker-key", as: VaultBrokerKeyResponse.self)
    }

    /// `POST /vault/approvers/candidates`: register a temporary Secure Enclave approver candidate.
    func enrollVaultApproverCandidate(
        publicKeyX963: String,
        label: String
    ) async throws -> VaultEnrollCandidateResponse {
        struct Body: Encodable {
            let publicKeyX963: String
            let label: String
        }
        return try await post(
            "/vault/approvers/candidates",
            body: Body(publicKeyX963: publicKeyX963, label: label),
            as: VaultEnrollCandidateResponse.self
        )
    }

    /// `GET /vault/approvals`: list pending approval payloads waiting for Face ID signatures.
    func listVaultApprovals() async throws -> [VaultPendingApproval] {
        try await get("/vault/approvals", as: VaultApprovalsResponse.self).approvals
    }

    /// `POST /vault/approvals/route`: create a pending phone approval for a refused waiting route.
    func requestVaultRouteApproval(waitingKey: String) async throws -> VaultPendingCreationResponse {
        struct Body: Encodable {
            let waitingKey: String
        }
        return try await post(
            "/vault/approvals/route",
            body: Body(waitingKey: waitingKey),
            as: VaultPendingCreationResponse.self
        )
    }

    /// `POST /vault/sealed-put`: submit an X-Wing HPKE-sealed provider API key for approval.
    func sealedPutVaultAPIKey(
        providerId: String,
        enc: String,
        ct: String
    ) async throws -> VaultPendingCreationResponse {
        struct Body: Encodable {
            let providerId: String
            let enc: String
            let ct: String
        }
        return try await post(
            "/vault/sealed-put",
            body: Body(providerId: providerId, enc: enc, ct: ct),
            as: VaultPendingCreationResponse.self
        )
    }

    /// `POST /vault/approvals/approve`: submit a P-256 signature over a pending approval payload.
    func approveVaultRequest(
        id: String,
        approverId: String,
        signature: String
    ) async throws -> VaultApproveResponse {
        struct Body: Encodable {
            let id: String
            let approverId: String
            let signature: String
        }
        return try await post(
            "/vault/approvals/approve",
            body: Body(id: id, approverId: approverId, signature: signature),
            as: VaultApproveResponse.self
        )
    }

    /// `POST /vault/routes/remove`: remove phone-approved routes (never admin-cli or built-in).
    func removeVaultPhoneRoute(
        providerId: String? = nil,
        origin: String? = nil,
        pathPrefix: String? = nil
    ) async throws -> VaultRemoveRouteResponse {
        struct Body: Encodable {
            let providerId: String?
            let origin: String?
            let pathPrefix: String?
        }
        return try await post(
            "/vault/routes/remove",
            body: Body(providerId: providerId, origin: origin, pathPrefix: pathPrefix),
            as: VaultRemoveRouteResponse.self
        )
    }
}
