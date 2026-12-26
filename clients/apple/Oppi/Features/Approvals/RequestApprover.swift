import Foundation

/// The person's yes to one request, signed for exactly what they were shown, and before the first one there this device's key
/// for approvals enrolled with it. One face or passcode covers both, and nothing else.
@MainActor
struct RequestApprover {
    enum Outcome: Equatable {
        case approved
        /// It is another request by now; nothing was approved.
        case changed(RequestApproval)
        case cancelled
        case refused(String)
        /// The yes was sent and its answer never came: it may have been taken.
        case unknown
    }

    let api: APIClient
    /// This device as the server knows it, and the server by the fingerprint pinned at pairing.
    let device: String
    let server: String
    let deviceKey: () throws -> any DeviceKey
    let key: ApprovalKeyStore

    /// `stands`: whether `shown` is still in front of the person, unlocked. Asked after every wait: what went out of sight
    /// is not signed.
    func approve(_ shown: RequestApproval, stands: () -> Bool) async -> Outcome {
        var enrolled = shown.approvalKey
        do {
            if let enrolled, try key.thumbprint() != enrolled { throw OtherKey() }
            var challenge = enrolled == nil ? nil : try await api.approvalChallenge(for: shown)
            guard stands() else { return .cancelled }
            let (nonce, signature) = try await key.released(for: shown.card.headline, creating: enrolled == nil) { key in
                if enrolled == nil {
                    guard stands() else { throw CancellationError() }
                    enrolled = try await enrol(key)
                    challenge = try await api.approvalChallenge(for: shown)
                }
                guard stands() else { throw CancellationError() }
                guard let challenge, let lines = ApprovalLines.yes(
                    to: shown.card, print: shown.print, person: challenge.person, device: device, server: server, nonce: challenge.nonce
                ) else { throw APIError.invalidResponse }
                return (challenge.nonce, try Self.signature(of: lines, by: key))
            }
            do { try await api.approveRequest(shown.card.request, nonce: nonce, signature: signature) } catch where Self.leavesOpen(error) { return .unknown }
            return .approved
        } catch let changed as RequestApprovalChanged {
            var now = changed.now
            now.approvalKey = enrolled
            return .changed(now)
        } catch ApprovalKeyStore.Failure.cancelled {
            return .cancelled
        } catch {
            return Task.isCancelled || error is CancellationError ? .cancelled : .refused(Self.words(for: error))
        }
    }

    private static func signature(of lines: Data, by key: any DeviceKey) throws -> String {
        do { return try key.sign(lines).base64URLEncodedString } catch { throw ApprovalKeyStore.Failure.unavailable }
    }

    /// Whether `error` came in place of the server's own word on the yes.
    private static func leavesOpen(_ error: any Error) -> Bool {
        switch error {
        case is URLError, APIError.invalidResponse: true
        // Whatever stands before the server speaks for it then.
        case APIError.server(let status, _): status >= 500
        default: false
        }
    }

    private func enrol(_ key: any DeviceKey) async throws -> String {
        let challenge = try await api.approvalKeyChallenge()
        let name = key.publicKey.thumbprint
        // Enrolled before, and the answer got lost.
        if challenge.current == name { return name }
        guard challenge.current == nil else { throw OtherKey() }
        guard let lines = ApprovalLines.firstKey(name, person: challenge.person, device: device, server: server, nonce: challenge.nonce) else {
            throw APIError.invalidResponse
        }
        try await api.enrolApprovalKey(
            key.publicKey, nonce: challenge.nonce, signature: try Self.signature(of: lines, by: deviceKey()), proof: try Self.signature(of: lines, by: key)
        )
        return name
    }

    // MARK: Words

    /// The server has a key for this device which isn't the one here.
    struct OtherKey: Error {}

    static func words(for error: any Error) -> String {
        switch error {
        case is OtherKey:
            String(localized: "Your server knows another approval key for this device, and only that one counts. If you didn\u{2019}t set this up, someone else may have. To approve here, remove this server from Oppi and pair again. Until then, answer on your computer.")
        case is RequestApprovalForeign:
            String(localized: "Your server answered with another request. Nothing was approved. Answer it on your computer.")
        case ApprovalKeyStore.Failure.noPasscode:
            String(localized: "Approving needs a passcode on this device. Set one in Settings, or answer on your computer.")
        case ApprovalKeyStore.Failure.notConfirmed:
            String(localized: "That wasn\u{2019}t confirmed. Nothing was approved.")
        case ApprovalKeyStore.Failure.gone:
            String(localized: "This device\u{2019}s key for approvals is gone, as when its passcode was removed. To approve here again, remove this server from Oppi and pair again. Until then, answer on your computer.")
        case ApprovalKeyStore.Failure.unavailable:
            String(localized: "This device can\u{2019}t use a key for approvals now. Try again, or answer on your computer.")
        case is DecodingError, APIError.invalidResponse:
            String(localized: "Oppi can\u{2019}t read this request. Update Oppi, or answer it on your computer.")
        default: error is APIError || error is URLError
            ? error.localizedDescription : String(localized: "That didn\u{2019}t work. Nothing was approved. Try again, or answer on your computer.")
        }
    }

    static var unknownWords: String {
        String(localized: "The connection was lost as your yes was sent. It may have been approved. Check again before you rely on it.")
    }
}
