import Foundation

/// The control server Oppi's embedded Tailscale node registers with: Tailscale
/// itself, or a self-hosted one such as Headscale.
enum TailnetControlURL {
    /// Validates what the user typed. Blank means Tailscale (`nil`). Otherwise
    /// the address must be an https URL with a host; a trailing slash is
    /// dropped so `https://hs.example.com/` and `https://hs.example.com` name
    /// the same server.
    static func parse(_ input: String) -> Result<URL?, TailnetControlURLError> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success(nil) }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme else { return .failure(.invalid) }
        guard scheme.lowercased() == "https" else { return .failure(.notHTTPS) }
        guard let host = components.host, !host.isEmpty else { return .failure(.missingHost) }
        components.scheme = "https"
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let url = components.url else { return .failure(.invalid) }
        return .success(url)
    }
}

enum TailnetControlURLError: Error, Equatable, LocalizedError {
    case invalid
    case notHTTPS
    case missingHost

    var errorDescription: String? {
        switch self {
        case .invalid: "Enter the control server's full address, starting with https://."
        case .notHTTPS: "The control server must use https."
        case .missingHost: "Enter the control server's host name after https://."
        }
    }
}
