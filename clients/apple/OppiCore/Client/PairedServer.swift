import Foundation

/// The one paired-server record. The app and the Share extension decode the
/// same Keychain item into it (`PairedServerKeychain`); the app adds pairing
/// and credential updates on top (`Oppi/Core/Models/PairedServer+Credentials.swift`).

enum ServerScheme: String, Codable, Sendable {
    case http
    case https

    func baseURL(host: String, port: Int) -> URL? {
        guard !host.isEmpty, (1...65_535).contains(port) else { return nil }
        let formattedHost = if host.contains(":"), !(host.hasPrefix("[") && host.hasSuffix("]")) {
            "[\(host)]"
        } else {
            host
        }
        return URL(string: "\(rawValue)://\(formattedHost):\(port)")
    }
}

/// Configurable icon options for server badges in the UI.
enum ServerBadgeIcon: String, Codable, CaseIterable, Identifiable, Sendable, Hashable {
    // Computers
    case macStudio = "macstudio.fill"
    case desktop = "desktopcomputer"
    case laptop = "laptopcomputer"
    case macMini = "macmini.fill"
    case macPro = "macpro.gen3.fill"
    case display = "display"
    case iphone = "iphone"
    case ipad = "ipad"

    // Infrastructure
    case serverRack = "server.rack"
    case cpu = "cpu"
    case memorychip = "memorychip"
    case externaldrive = "externaldrive.fill"

    // Network & Cloud
    case cloud = "cloud.fill"
    case network = "network"
    case antenna = "antenna.radiowaves.left.and.right"
    case wifi = "wifi"

    // Dev & Tools
    case terminal = "terminal"
    case hammer = "hammer.fill"
    case wrench = "wrench.and.screwdriver.fill"
    case gearshape = "gearshape.2.fill"

    // Abstract
    case bolt = "bolt.horizontal.circle"
    case cube = "cube.fill"
    case hexagon = "hexagon.fill"
    case atom = "atom"
    case sparkles = "sparkles"
    case shield = "shield.checkered"

    static let defaultValue: Self = .macStudio

    var id: String { rawValue }
    var symbolName: String { rawValue }
}

/// A paired Oppi server reachable over HTTPS/WSS.
struct PairedServer: Identifiable, Codable, Sendable, Hashable {
    let id: String
    /// The name the server gives itself, as the last pairing told it.
    var ownName: String
    /// The name the person gave the server, kept on this device only; nil
    /// shows the server's own. `choose(name:)` sets it.
    private(set) var chosenName: String?
    var host: String
    var port: Int
    var scheme: ServerScheme?
    var token: String
    var tlsCertFingerprint: String?
    var deviceCredential: DeviceCredential?
    var addedAt: Date
    var sortOrder: Int
    var badgeIcon: ServerBadgeIcon?
    /// The WireGuard profile this device reaches the server through, kept on
    /// this device only; nil connects as usual.
    var wireGuardProfileId: String?

    static let maxChosenNameLength = 40
    /// A character can carry any number of marks; this leaves room for forty joined emoji.
    static let maxChosenNameScalars = 400

    /// The server's name everywhere the app shows one.
    var name: String { chosenName ?? ownName }

    /// The name for a question that must not leave open which server it means
    /// (a new device's pairing, a link from outside, a removal). Any server
    /// may call itself what another one is called here, so the host always
    /// stands beside the name, which is cleaned here because a server chooses
    /// its own.
    var nameWithHost: String {
        let shown = Self.cleaned(name)
        return shown.isEmpty ? host : "\(shown) (\(host))"
    }

    /// Names the server on this device (`cleaned(_:)`). Nothing left, or the
    /// server's own name, goes back to the server's own.
    mutating func choose(name typed: String) {
        let kept = Self.cleaned(typed)
        chosenName = kept.isEmpty || kept == ownName ? nil : kept
    }

    /// One line, trimmed, at most `maxChosenNameLength` characters, without
    /// controls and direction marks, which could reorder the words around it.
    private static func cleaned(_ name: String) -> String {
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: name.unicodeScalars.lazy.filter {
            let properties = $0.properties
            return properties.isWhitespace
                || !(properties.generalCategory == .control || properties.isBidiControl || $0 == "\u{FEFF}")
        }.prefix(maxChosenNameScalars))
        let line = String(visible).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.prefix(maxChosenNameLength).trimmingCharacters(in: .whitespaces)
    }

    var resolvedBadgeIcon: ServerBadgeIcon { badgeIcon ?? .defaultValue }
    var resolvedScheme: ServerScheme { scheme ?? .https }

    var baseURL: URL? {
        resolvedScheme.baseURL(host: host, port: port)
    }

    enum CodingKeys: String, CodingKey {
        case id, host, port, scheme, token, tlsCertFingerprint, transports
        case ownName = "name"
        case chosenName
        case credentialGrant = "credentialTransports"
        case deviceCredential, addedAt, sortOrder, badgeIcon, wireGuardProfileId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        let port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 0
        if container.contains(.transports) || container.contains(.credentialGrant), host.isEmpty && port == 0 {
            throw DecodingError.dataCorruptedError(
                forKey: .transports,
                in: container,
                debugDescription: "Unsupported connection; pair this server over HTTPS/Tailscale again"
            )
        }
        self.id = try container.decode(String.self, forKey: .id)
        self.ownName = try container.decode(String.self, forKey: .ownName)
        self.chosenName = try container.decodeIfPresent(String.self, forKey: .chosenName)
        self.host = host
        self.port = port
        self.scheme = try container.decodeIfPresent(ServerScheme.self, forKey: .scheme)
        self.token = try container.decodeIfPresent(String.self, forKey: .token) ?? ""
        self.tlsCertFingerprint = try container.decodeIfPresent(String.self, forKey: .tlsCertFingerprint)
        self.deviceCredential = try container.decodeIfPresent(DeviceCredential.self, forKey: .deviceCredential)
        self.addedAt = try container.decode(Date.self, forKey: .addedAt)
        self.sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        self.badgeIcon = try container.decodeIfPresent(ServerBadgeIcon.self, forKey: .badgeIcon)
        self.wireGuardProfileId = try container.decodeIfPresent(String.self, forKey: .wireGuardProfileId)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(ownName, forKey: .ownName)
        try container.encodeIfPresent(chosenName, forKey: .chosenName)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encodeIfPresent(scheme, forKey: .scheme)
        try container.encode(token, forKey: .token)
        try container.encodeIfPresent(tlsCertFingerprint, forKey: .tlsCertFingerprint)
        try container.encodeIfPresent(deviceCredential, forKey: .deviceCredential)
        try container.encode(addedAt, forKey: .addedAt)
        try container.encode(sortOrder, forKey: .sortOrder)
        try container.encodeIfPresent(badgeIcon, forKey: .badgeIcon)
        try container.encodeIfPresent(wireGuardProfileId, forKey: .wireGuardProfileId)
    }
}
