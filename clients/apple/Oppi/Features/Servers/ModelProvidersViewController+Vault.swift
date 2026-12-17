import UIKit

/// Vault enrollment, phone approvals, sealed API key entry, unsealed-key fallback warnings,
/// and invalidated approver key handling for `ModelProvidersViewController`.
extension ModelProvidersViewController {
    // MARK: - Sealing policy

    /// Decide whether typed API keys must be X-Wing sealed before leaving this device.
    ///
    /// Security invariant: whenever this device holds a confirmed approver record for the server
    /// (`.active` or `.invalidated`), it ALWAYS seals (never trusting server-reported `mode` or
    /// `approvalsGated` flags to downgrade to plaintext). Only devices without a confirmed record
    /// fall back to server-reported gating flags.
    static func shouldSealAPIKeys(
        approverHealth: VaultApproverKeyHealth,
        vaultStatus: VaultStatus?
    ) -> Bool {
        switch approverHealth {
        case .active, .invalidated:
            true
        case .notEnrolled, .unsupportedPlatform:
            vaultStatus?.mode == .vault
                && vaultStatus?.available == true
                && vaultStatus?.approvalsGated == true
        }
    }

    static func isNoApproverOrVaultDisabledError(_ error: any Error) -> Bool {
        let message: String
        switch error {
        case let APIError.server(status, text) where status == 409:
            message = text
        case let APIError.codedServer(status, _, text) where status == 409:
            message = text
        default:
            return false
        }
        return message.localizedCaseInsensitiveContains("no vault approver is enrolled")
            || message.localizedCaseInsensitiveContains("credential vault is not enabled")
    }

    /// True only when the server explicitly reports that vault approvals are turned off
    /// (standard mode, or reachable vault mode with no approvers enrolled and no approvers error).
    static func areApprovalsTurnedOffOnServer(_ vaultStatus: VaultStatus?) -> Bool {
        guard let vaultStatus else { return false }
        if vaultStatus.mode == .standard { return true }
        return vaultStatus.mode == .vault
            && vaultStatus.available
            && vaultStatus.approvalsGated != true
            && vaultStatus.approversError == nil
            && (vaultStatus.approverCount ?? 0) == 0
    }

    var shouldSealAPIKeys: Bool {
        let health = server.map { keyStore.keyHealth(forServerId: $0.id) } ?? vaultApproverHealth
        return Self.shouldSealAPIKeys(approverHealth: health, vaultStatus: vaultStatus)
    }

    // MARK: - Vault approvals & enrollment

    func handleApproverStatusTap(_ row: VaultStatusSectionModel.ApproverStatusRow) {
        guard row.isInvalidated,
              Self.areApprovalsTurnedOffOnServer(vaultStatus),
              let serverId = server?.id else {
            presentVaultEnrollment()
            return
        }
        let cell = indexPath(for: .vaultApproverStatus).flatMap(collectionView.cellForItem(at:))
        Confirmation(
            title: String(localized: "Approver Key Invalidated"),
            message: String(
                localized: "Face ID changed on this device, and approvals are turned off on your Mac. Re-enroll on your Mac or forget this device's local approver key."
            ),
            actionTitle: String(localized: "Forget this approver key"),
            style: .actionSheet,
            isDestructive: true,
            additionalActions: [
                Confirmation.AdditionalAction(
                    title: String(localized: "Re-enroll on Mac")
                ) { [weak self] in
                    self?.presentVaultEnrollment()
                },
            ]
        ).present(from: self, anchor: cell) { [weak self] in
            self?.presentForgetInvalidatedApproverConfirmation(
                serverId: serverId,
                pendingSave: nil,
                editor: nil
            )
        }
    }

    func presentVaultEnrollment() {
        guard offersCredentialVault,
              VaultApproverKeyStore.isPlatformSupported,
              let serverId = server?.id,
              let api = apiClient() else { return }
        let sheet = VaultEnrollmentViewController(
            serverId: serverId,
            api: api,
            keyStore: keyStore,
            root: root
        ) { [weak self] in
            self?.setNeedsLoad()
        }
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
    }

    func presentApprovalDetail(payloadB64: String, expectedSealedDigest: String? = nil) {
        guard offersCredentialVault, let serverId = server?.id, let api = apiClient() else { return }
        let sheet = VaultApprovalDetailViewController(
            serverId: serverId,
            payloadB64: payloadB64,
            expectedSealedDigest: expectedSealedDigest,
            api: api,
            keyStore: keyStore,
            root: root,
            onApproved: { [weak self] in self?.setNeedsLoad() },
            onKeyInvalidated: { [weak self] in self?.setNeedsLoad() }
        )
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
    }

    func requestPhoneApproval(for row: VaultStatusSectionModel.WaitingRouteRow) {
        if let pendingId = row.pendingApprovalId,
           let existing = vaultPendingApprovals.first(where: { $0.id == pendingId }) {
            presentApprovalDetail(payloadB64: existing.payloadB64)
            return
        }
        guard let api = apiClient() else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                if let pendingId = row.pendingApprovalId {
                    let refreshed = try await api.listVaultApprovals()
                    self.vaultPendingApprovals = refreshed
                    if let existing = refreshed.first(where: { $0.id == pendingId }) {
                        self.errorMessage = nil
                        self.presentApprovalDetail(payloadB64: existing.payloadB64)
                        return
                    }
                }
                guard let waitingKey = row.waitingKey else { return }
                let created = try await api.requestVaultRouteApproval(waitingKey: waitingKey)
                self.errorMessage = nil
                self.setNeedsLoad()
                self.presentApprovalDetail(payloadB64: created.payloadB64)
            } catch {
                self.errorMessage = "Failed to request route approval: \(error.localizedDescription)"
            }
        }
    }

    func confirmRemovePhoneRoute(_ row: VaultStatusSectionModel.ApprovedRouteRow) {
        let cell = indexPath(for: .vaultApprovedRoute(row.id)).flatMap(collectionView.cellForItem(at:))
        Confirmation(
            title: "Remove approved route?",
            message: "Stop sending \(row.providerName) credentials to \(row.endpoint). You can approve it again later.",
            actionTitle: "Remove"
        ).present(from: self, anchor: cell) { [weak self] in
            self?.removePhoneRoute(row)
        }
    }

    private func removePhoneRoute(_ row: VaultStatusSectionModel.ApprovedRouteRow) {
        guard let api = apiClient() else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await api.removeVaultPhoneRoute(
                    providerId: row.providerId,
                    origin: row.origin,
                    pathPrefix: row.pathPrefix
                )
                self.errorMessage = nil
                self.setNeedsLoad()
            } catch {
                self.errorMessage = "Failed to remove route: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Sealed API keys & invalidated key recovery

    struct PendingUnsealedAPIKeySave {
        let key: String
        let provider: ProviderAuthProviderStatus
        let api: APIClient
    }

    func presentUnsealedFallbackWarning(
        key: String,
        provider: ProviderAuthProviderStatus,
        api: APIClient,
        editor: ProviderAPIKeyViewController?
    ) {
        let presenter: UIViewController = editor ?? self
        Confirmation(
            title: String(localized: "Send API Key Unsealed?"),
            message: String(
                localized: "This device holds a confirmed vault approver key for this server, but the server says no vault approver is enrolled. Sending the key unsealed exposes it in plaintext to the server. Only continue if you intentionally removed all approvers on your Mac."
            ),
            actionTitle: String(localized: "Send Unsealed Key"),
            style: .alert,
            isDestructive: true
        ).present(from: presenter, anchor: nil) { [weak self, weak editor] in
            guard let self else { return }
            self.actionInFlightId = provider.id
            editor?.isSaving = true
            editor?.errorMessage = nil
            Task { [weak self, weak editor] in
                defer {
                    self?.actionInFlightId = nil
                    editor?.isSaving = false
                }
                await self?.savePlaintextAPIKey(key, for: provider, api: api, editor: editor)
            }
        }
    }

    private func presentForgetInvalidatedApproverConfirmation(
        serverId: String,
        pendingSave: PendingUnsealedAPIKeySave?,
        editor: ProviderAPIKeyViewController?
    ) {
        let presenter: UIViewController = editor ?? self
        Confirmation(
            title: String(localized: "Forget this approver key?"),
            message: String(
                localized: "Face ID changed and invalidated this device's approver key, and approvals are turned off on your Mac. Forgetting it deletes only the local record on this device and does not send your API key."
            ),
            actionTitle: String(localized: "Forget this approver key"),
            style: .alert,
            isDestructive: true
        ).present(from: presenter, anchor: nil) { [weak self, weak editor] in
            self?.confirmForgetInvalidatedApproverKey(
                serverId: serverId,
                pendingSave: pendingSave,
                editor: editor
            )
        }
    }

    func confirmForgetInvalidatedApproverKey(
        serverId: String,
        pendingSave: PendingUnsealedAPIKeySave? = nil,
        editor: ProviderAPIKeyViewController? = nil
    ) {
        do {
            try keyStore.forgetApproverKey(forServerId: serverId)
        } catch {
            let message = error.localizedDescription
            if let editor {
                editor.errorMessage = message
            } else {
                errorMessage = message
            }
            return
        }
        vaultApproverHealth = keyStore.keyHealth(forServerId: serverId)
        editor?.errorMessage = nil
        setNeedsLoad()
        if let pendingSave {
            // Never send plaintext without the existing explicit unsealed-key warning.
            presentUnsealedFallbackWarning(
                key: pendingSave.key,
                provider: pendingSave.provider,
                api: pendingSave.api,
                editor: editor
            )
        }
    }

    func saveSealedAPIKey(
        _ key: String,
        for provider: ProviderAuthProviderStatus,
        serverId: String,
        api: APIClient,
        editor: ProviderAPIKeyViewController?
    ) async {
        let health = keyStore.keyHealth(forServerId: serverId)
        switch health {
        case .unsupportedPlatform:
            editor?.errorMessage = String(
                localized: "API keys must be sealed from an enrolled iPhone or iPad while vault approvals are active."
            )
        case .notEnrolled:
            editor?.errorMessage = String(
                localized: "Enroll this device as a vault approver before saving a sealed API key."
            )
        case .invalidated(_, let reason):
            editor?.errorMessage = reason
            setNeedsLoad()
            if Self.areApprovalsTurnedOffOnServer(vaultStatus) {
                presentForgetInvalidatedApproverConfirmation(
                    serverId: serverId,
                    pendingSave: PendingUnsealedAPIKeySave(key: key, provider: provider, api: api),
                    editor: editor
                )
            }
        case .active(let record):
            var recordedDigest: String?
            do {
                guard let brokerPublicKey = Data(base64Encoded: record.brokerPublicKeyB64) else {
                    throw VaultApprovalCryptoError.invalidBrokerPublicKey
                }
                let sealed = try VaultApprovalCrypto.sealAPIKey(
                    key,
                    providerId: provider.id,
                    brokerPublicKey: brokerPublicKey,
                    brokerKeyId: record.brokerKeyId
                )
                keyStore.recordLocalSealedDigest(sealed.sealedDigest, forServerId: serverId)
                recordedDigest = sealed.sealedDigest
                let pending = try await api.sealedPutVaultAPIKey(
                    providerId: provider.id,
                    enc: sealed.encB64,
                    ct: sealed.ctB64
                )
                // Verify the broker's approval payload matches our pinned broker key AND the exact
                // ciphertext digest we just sealed before presenting Face ID approval.
                _ = try VaultApprovalCrypto.decodeAndValidateForSigning(
                    payloadB64: pending.payloadB64,
                    expectedBrokerKeyId: record.brokerKeyId,
                    expectedSealedDigest: sealed.sealedDigest
                )
                // Wait for the API key editor sheet to finish dismissing before presenting the
                // Face ID approval sheet; presenting synchronously mid-dismissal is dropped by UIKit.
                let showApproval: () -> Void = { [weak self] in
                    self?.presentApprovalDetail(
                        payloadB64: pending.payloadB64,
                        expectedSealedDigest: sealed.sealedDigest
                    )
                }
                if let editor {
                    Router.finish(editor, completion: showApproval)
                } else {
                    showApproval()
                }
            } catch {
                if let recordedDigest {
                    keyStore.consumeLocalSealedDigest(recordedDigest, forServerId: serverId)
                }
                if Self.isNoApproverOrVaultDisabledError(error) {
                    presentUnsealedFallbackWarning(key: key, provider: provider, api: api, editor: editor)
                } else {
                    editor?.errorMessage = error.localizedDescription
                }
            }
        }
    }
}
