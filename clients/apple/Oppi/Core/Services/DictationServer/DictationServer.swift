import DictationRemote
import Foundation

/// The transcription server this device dictates to: any server that speaks OpenAI's documented
/// transcription API. Its key is not here: it is in the Keychain (`DictationServerStore`).
struct DictationServer: Codable, Equatable, Sendable {
    /// New each time an address or key is saved, so an answer to an earlier one is told apart.
    let id: UUID
    let url: URL
    let hasKey: Bool
    /// For live text; nil leaves the choice to the server.
    var model: String?
    /// For recordings, of phrases on a weak link too; nil leaves the choice to the server.
    var recordingModel: String?
    /// The engine saving this server took the place of, which removing it gives back.
    var replacedEngine: String?

    /// What menus, rows and notices call it.
    var name: String { url.host(percentEncoded: false) ?? url.absoluteString }

    /// Grants for this server are kept under one scope, since no paired server is involved.
    static let consentScope = "dictation-server"

    /// Who the consent sheet names: this address and no other.
    var consentRecipient: AISharingConsent.Recipient {
        AISharingConsent.Recipient(
            kind: .dictationServer,
            id: "\(url.scheme ?? "https")://\(name)\(url.port.map { ":\($0)" } ?? "")",
            name: name
        )
    }
}

/// An address and key as typed, scanned or pasted, checked before anything uses them.
struct DictationServerEntry: Equatable, Sendable {
    /// https, or http to this device itself; no trailing slash.
    let url: URL
    let key: String?

    enum Problem: LocalizedError, Equatable {
        case noAddress
        case badAddress
        case notHTTPS
        case badKey
        case notACode

        var errorDescription: String? {
            switch self {
            case .noAddress: String(localized: "Enter the server\u{2019}s address.")
            case .badAddress: String(localized: "This address can\u{2019}t be used. It looks like https://speech.example.com.")
            case .notHTTPS: String(localized: "The address has to start with https://.")
            case .badKey: String(localized: "This key can\u{2019}t be used: a key has no spaces or special characters. Copy it again.")
            case .notACode: String(localized: "This isn\u{2019}t a dictation server\u{2019}s code.")
            }
        }
    }

    init(address: String, key: String) throws(Problem) {
        url = try Self.url(address)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // It travels in a header: visible ASCII only.
        guard key.utf8.allSatisfy({ (0x21 ... 0x7E).contains($0) }) else { throw .badKey }
        self.key = key.isEmpty ? nil : key
    }

    /// `{"base_url": …, "api_key": …}`, as a server's QR code holds it. Other fields are ignored.
    init(code: String) throws(Problem) {
        struct Code: Decodable {
            let base_url: String
            let api_key: String?
        }
        guard let code = try? JSONDecoder().decode(Code.self, from: Data(code.utf8)) else { throw .notACode }
        try self.init(address: code.base_url, key: code.api_key ?? "")
    }

    /// Pasted text: a code, or an address alone.
    init(pasted text: String) throws(Problem) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            try self.init(code: text)
        } else {
            try self.init(address: text, key: "")
        }
    }

    private static func url(_ text: String) throws(Problem) -> URL {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .noAddress }
        guard var parts = URLComponents(
            string: text.contains("://") ? text : "https://\(text)", encodingInvalidCharacters: false
        ), let host = parts.host?.lowercased(), !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { throw .badAddress }
        parts.host = host
        parts.scheme = parts.scheme?.lowercased()
        switch parts.scheme {
        case "https": break
        case "http" where ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host): break
        default: throw .notHTTPS
        }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw .badAddress }
        return url
    }
}

/// Why the dictation server cannot do its work, in the words the person can act on.
enum DictationServerProblem: Error, Equatable, Sendable {
    case unreachable
    case keyRefused
    /// This device has no key for it, as after a restore onto a new device.
    case keyMissing
    case notTranscription
    case needsModel
    /// The server's own words.
    case refused(String)

    init(_ error: any Error) {
        self = switch error {
        case let problem as Self: problem
        case TranscriptionServerError.keyRefused: .keyRefused
        case TranscriptionServerError.modelNeeded: .needsModel
        case TranscriptionServerError.unexpectedAnswer: .notTranscription
        case TranscriptionServerError.recordingTooLarge:
            .refused(String(localized: "The recording is too large to send."))
        case TranscriptionServerError.refused(let answer): Self(answer)
        default: .unreachable
        }
    }

    private init(_ answer: TranscriptionServerError.Answer) {
        switch answer.status {
        // A proxy with no server behind it, or a server in trouble.
        case let status? where status >= 500: self = .unreachable
        // No such route: something else answers at this address.
        case let status? where status < 400 || [404, 405, 426].contains(status): self = .notTranscription
        default: self = .refused(String(answer.message.prefix(200)))
        }
    }

    /// Two or three words for a row.
    var title: String {
        switch self {
        case .unreachable: String(localized: "Can\u{2019}t Be Reached")
        case .keyRefused: String(localized: "Key Refused")
        case .keyMissing: String(localized: "No Key")
        case .notTranscription: String(localized: "Not a Transcription Server")
        case .needsModel: String(localized: "Needs a Model")
        case .refused: String(localized: "Refused")
        }
    }

    /// What is wrong and what to do about it.
    func explanation(host: String, device: String) -> String {
        switch self {
        case .unreachable where TunnelRoute.routes(host: host):
            String(localized: "\(host) can\u{2019}t be reached. It is a Tailscale address: check that Tailscale is on, on this \(device) and on the server\u{2019}s computer.")
        case .unreachable:
            String(localized: "\(host) can\u{2019}t be reached. Check that it is running and that this \(device) is online.")
        case .keyRefused:
            String(localized: "\(host) refused the key. Check it, or get a new one from the server.")
        case .keyMissing:
            String(localized: "This \(device) has no key for \(host). Enter it again.")
        case .notTranscription:
            String(localized: "\(host) answers, but not with OpenAI\u{2019}s live transcription API. Check the address.")
        case .needsModel:
            String(localized: "\(host) needs a model. Choose one under Model.")
        case .refused(let words):
            String(localized: "\(host) refused: \u{201C}\(words)\u{201D}")
        }
    }

    /// The same for a whole recording, which has its own model.
    func recordingExplanation(host: String, device: String) -> String {
        switch self {
        case .needsModel:
            String(localized: "\(host) needs a model for whole recordings. Choose one under Model for Whole Recordings.")
        case .notTranscription:
            String(localized: "\(host) doesn\u{2019}t take whole recordings.")
        default:
            explanation(host: host, device: device)
        }
    }
}
