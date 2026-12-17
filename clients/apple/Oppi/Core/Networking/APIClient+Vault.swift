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
}
