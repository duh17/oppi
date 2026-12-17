import Foundation

enum ClientLogLevel: String, Codable, Sendable {
    case debug
    case info
    case warning
    case error
}

enum ClientLog {
    static func record(
        _ level: ClientLogLevel,
        category: String,
        message: String,
        metadata: [String: String] = [:],
        flush: Bool = false
    ) {
        let safeCategory = ClientLogRedactor.redactedText(category, maxLength: 96)
        let safeMessage = ClientLogRedactor.redactedText(message, maxLength: 2_048)
        let safeMetadata = ClientLogRedactor.redactedMetadata(metadata)

        ClientLogUploadService.record(
            level: level,
            category: safeCategory,
            message: safeMessage,
            metadata: safeMetadata,
            flush: flush
        )
    }

    static func info(_ category: String, _ message: String, metadata: [String: String] = [:], flush: Bool = false) {
        record(.info, category: category, message: message, metadata: metadata, flush: flush)
    }

    static func warning(_ category: String, _ message: String, metadata: [String: String] = [:], flush: Bool = false) {
        record(.warning, category: category, message: message, metadata: metadata, flush: flush)
    }

    static func error(_ category: String, _ message: String, metadata: [String: String] = [:], flush: Bool = false) {
        record(.error, category: category, message: message, metadata: metadata, flush: flush)
    }

    static func flush() {
        ClientLogUploadService.flush()
    }

    /// Privacy-preserving network error metadata for remote diagnostics.
    ///
    /// Do not include localized descriptions or failing URLs here: both can
    /// contain private hostnames, LAN IPs, paths, or query strings. Domain and
    /// numeric code are enough to distinguish TLS, DNS, handoff, and timeout
    /// failures without leaking server identity.
    ///
    /// An `APIError` also names its case, HTTP status, and (for coded errors)
    /// the server's error code, because the bridged `errorCode` is only the
    /// case index. Its message stays out: server and client-synthesized
    /// messages can carry paths or hostnames.
    static func networkErrorMetadata(_ error: Error) -> [String: String] {
        let nsError = error as NSError
        var metadata: [String: String] = [
            "errorDomain": nsError.domain,
            "errorCode": String(nsError.code),
        ]

        if nsError.domain == NSURLErrorDomain {
            metadata["urlErrorCode"] = String(nsError.code)
        }

        if let apiError = error as? APIError {
            switch apiError {
            case .invalidResponse:
                metadata["apiError"] = "invalidResponse"
            case .server(let status, _):
                metadata["apiError"] = "server"
                metadata["httpStatusCode"] = String(status)
            case .codedServer(let status, _, let code):
                metadata["apiError"] = "codedServer"
                metadata["httpStatusCode"] = String(status)
                if isFixedServerErrorCode(code) {
                    metadata["apiErrorCode"] = code
                }
            }
        }

        return metadata
    }

    /// Server error codes are fixed identifiers (`revision_conflict`,
    /// `AGENT_IDEMPOTENCY_CONFLICT`). The client decodes `code` from any
    /// response body, including a proxy's, so anything else (dots, slashes,
    /// colons, spaces, or overlong) is dropped rather than uploaded.
    private static func isFixedServerErrorCode(_ code: String) -> Bool {
        guard let first = code.unicodeScalars.first,
              code.unicodeScalars.count <= 64,
              first.isASCII, CharacterSet.letters.contains(first) else {
            return false
        }
        return code.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_")
        }
    }

    /// Privacy-preserving endpoint metadata for remote diagnostics.
    ///
    /// Hostnames and IPs are deliberately reduced to coarse classes. This lets
    /// us prove whether a failure happened on Tailscale, private LAN, localhost,
    /// or a public hostname without uploading the actual address.
    static func endpointMetadata(_ url: URL?, prefix: String) -> [String: String] {
        guard let url else {
            return [
                "\(prefix)Scheme": "none",
                "\(prefix)HostKind": "none",
                "\(prefix)Port": "none",
            ]
        }

        if UnixSocketURL.isUnixURL(url) {
            return [
                "\(prefix)Scheme": "unix",
                "\(prefix)HostKind": "local",
                "\(prefix)Port": "none",
            ]
        }

        return [
            "\(prefix)Scheme": url.scheme ?? "unknown",
            "\(prefix)HostKind": hostKind(url.host),
            "\(prefix)Port": url.port.map(String.init) ?? "default",
        ]
    }

    static func hostKind(_ host: String?) -> String {
        guard var normalized = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return "none"
        }

        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }

        if normalized == "localhost" {
            return "localhost"
        }

        // Any tailnet name, a learned MagicDNS suffix (Headscale) included.
        if TunnelRoute.routes(host: normalized) {
            return "tailscale"
        }

        if normalized.hasSuffix(".local") {
            return "local-hostname"
        }

        if let ipv4Kind = ipv4HostKind(normalized) {
            return ipv4Kind
        }

        if normalized.contains(":") {
            if normalized == "::1" { return "localhost" }
            if normalized.hasPrefix("fc") || normalized.hasPrefix("fd") || normalized.hasPrefix("fe80") {
                return "private-ipv6"
            }
            return "ipv6"
        }

        return "hostname"
    }

    private static func ipv4HostKind(_ value: String) -> String? {
        let parts = value.split(separator: ".")
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return nil
        }

        if octets[0] == 127 {
            return "localhost"
        }
        if octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 169 && octets[1] == 254) {
            return "private-ipv4"
        }
        return "public-ipv4"
    }
}
