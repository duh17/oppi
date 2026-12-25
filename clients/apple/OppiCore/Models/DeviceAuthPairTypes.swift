import Foundation

struct PairDeviceRequest: Encodable {
    let pairingToken: String
    let deviceName: String?
    let devicePublicKey: DevicePublicKey
    /// This device shows `PairingApprovalRequired.approvalCode` while it waits.
    let showsApprovalCode = true
}

struct TailscalePairingInvite: Decodable, Equatable, Sendable {
    let name: String
    let pairingToken: String
    let fingerprint: String
    let tlsCertFingerprint: String?
    let host: String
    let port: Int
    let scheme: String
    let inviteURL: String
}

struct PairDeviceResponse: Decodable {
    let deviceId: String
    let accessToken: String
    let expiresAt: Int64
    let refreshChallenge: DeviceAuthChallenge?

    var deviceCredential: DeviceCredential? {
        guard !accessToken.isEmpty, !deviceId.isEmpty else { return nil }
        return DeviceCredential(
            deviceId: deviceId,
            accessToken: accessToken,
            expiresAt: expiresAt,
            refreshChallenge: refreshChallenge
        )
    }
}

struct PairingApprovalRequired: Decodable, Equatable, Sendable {
    let status: String
    let approvalId: String
    let pendingToken: String
    let expiresAt: Int64
    /// The digits the request shows on the devices that can approve it, when the server sends them.
    var approvalCode: String?
}

/// What this device shows while its pairing request waits for a yes.
struct PairingWait: Hashable, Sendable {
    /// The host the request went to, not a name the server or its link gives.
    let host: String
    /// Epoch milliseconds.
    var expiresAt: Int64
    /// This request's code, to compare with the one on the approving device.
    let approvalCode: String?
    /// The request on that server.
    var approvalId: String?
    /// The server's signed identity and this device's own key: with the id, what tells this very
    /// request from any other (`PairingApprovalController.isWaitedFor`).
    var serverId: String?
    var keyThumbprint: String?
}

struct PairingApprovalPendingStatus: Decodable, Equatable, Sendable {
    let status: String
    let expiresAt: Int64
}

enum PairDeviceStart: Sendable {
    case enrolled(PairDeviceResponse)
    case approvalRequired(PairingApprovalRequired)
}

enum PairingApprovalPoll: Sendable {
    case enrolled(PairDeviceResponse)
    case pending(expiresAt: Int64)
}

struct PendingPairingApproval: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let deviceName: String
    let method: String
    let source: String?
    let requestedAt: Int64
    let expiresAt: Int64
    let keyThumbprint: String
    /// Whether the waiting device shows the code in `source` itself; nil when the server does not say.
    var showsCode: Bool?
}

struct PairingApprovalListResponse: Decodable, Equatable, Sendable {
    let approvals: [PendingPairingApproval]
}

enum PairingApprovalSettlement: String, Decodable, Equatable, Sendable {
    case approved, denied, expired
}

enum PairingApprovalSigning {
    static func message(approvalId: String, keyThumbprint: String) -> String {
        "oppi:pair-approve:v1.\(approvalId).\(keyThumbprint)"
    }

    static func signatureBase64URL(
        key: any DeviceKey,
        approvalId: String,
        keyThumbprint: String
    ) throws -> String {
        let data = try key.sign(Data(message(approvalId: approvalId, keyThumbprint: keyThumbprint).utf8))
        return data.base64URLEncodedString
    }
}
