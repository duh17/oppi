import Foundation

/// Encodes and decodes a local Unix domain socket path as a synthetic
/// non-routable URL (`http://<hex-labels>.unix.oppi.invalid`).
///
/// Using an `http` / `ws` synthetic host under RFC 6761 `.invalid` lets every
/// existing URL builder (`APIClient.makeURL`, focused session stream, app-event
/// stream, dictation stream, plugin screen stream, live stream) keep its normal
/// path/query composition without branching on local servers, while
/// `UnixSocketURLProtocol` and `UnixSocketWebSocketTransport` intercept only
/// URLs whose host ends with `.unix.oppi.invalid` (and anything that bypasses
/// them fails closed instead of triggering mDNS lookups).
enum UnixSocketURL {
    static let hostSuffix = ".unix.oppi.invalid"
    /// macOS `sockaddr_un.sun_path` limit (104 bytes including NUL -> 103 usable).
    static let maxSocketPathUTF8Bytes = 103
    private static let labelChunkLength = 50

    /// Build a synthetic `http://` base URL representing `socketPath`.
    static func baseURL(socketPath: String) -> URL? {
        guard socketPath.hasPrefix("/") else { return nil }
        let bytes = Array(socketPath.utf8)
        guard !bytes.isEmpty, bytes.count <= maxSocketPathUTF8Bytes else { return nil }

        let hex = bytes.map { byte in
            let hi = hexDigit(byte >> 4)
            let lo = hexDigit(byte & 0x0F)
            return String([hi, lo])
        }.joined()

        var labels: [String] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: labelChunkLength, limitedBy: hex.endIndex) ?? hex.endIndex
            labels.append(String(hex[index..<next]))
            index = next
        }

        let host = labels.joined(separator: ".") + hostSuffix
        return URL(string: "http://\(host)")
    }

    /// Extract the Unix domain socket path from a synthetic URL, or nil for normal network URLs.
    static func socketPath(from url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "ws",
              let host = url.host?.lowercased(),
              host.hasSuffix(hostSuffix) else {
            return nil
        }

        let prefix = String(host.dropLast(hostSuffix.count))
        let hex = prefix.replacingOccurrences(of: ".", with: "")
        guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let value = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(value)
            index = next
        }

        guard !bytes.isEmpty, bytes.count <= maxSocketPathUTF8Bytes,
              let decoded = String(bytes: bytes, encoding: .utf8),
              decoded.hasPrefix("/") else {
            return nil
        }
        return decoded
    }

    static func isUnixURL(_ url: URL?) -> Bool {
        socketPath(from: url) != nil
    }

    #if DEBUG
    /// DEBUG-only local server data-dir override (`OPPI_LOCAL_DATA_DIR` env var
    /// or `-OPPI_LOCAL_DATA_DIR` launch argument), shared between the app and
    /// extension targets so tests and QA can target a throwaway server.
    static func debugDataDirOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> String? {
        if let env = environment["OPPI_LOCAL_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        if let idx = arguments.firstIndex(of: "-OPPI_LOCAL_DATA_DIR"), idx + 1 < arguments.count {
            let value = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                return (value as NSString).expandingTildeInPath
            }
        }
        return nil
    }
    #endif

    private static func hexDigit(_ nibble: UInt8) -> Character {
        switch nibble {
        case 0: "0"
        case 1: "1"
        case 2: "2"
        case 3: "3"
        case 4: "4"
        case 5: "5"
        case 6: "6"
        case 7: "7"
        case 8: "8"
        case 9: "9"
        case 10: "a"
        case 11: "b"
        case 12: "c"
        case 13: "d"
        case 14: "e"
        default: "f"
        }
    }
}
