import CryptoKit
import Darwin
import Foundation

enum LocalSocketPathError: Error, Equatable, LocalizedError {
    case emptyDataDirectory
    case pathTooLong(Int)

    var errorDescription: String? {
        switch self {
        case .emptyDataDirectory:
            "Local server data directory path is empty"
        case .pathTooLong(let length):
            "Local server socket path is too long (\(length) bytes)"
        }
    }
}

enum LocalSocketTrustError: Error, Equatable, LocalizedError {
    case notRunning
    case directoryIsNotDirectory(String)
    case directoryNotOwnedByUser(expected: uid_t, actual: uid_t)
    case directoryPermissionsTooBroad(mode: mode_t)
    case socketIsNotSocket(String)
    case socketNotOwnedByUser(expected: uid_t, actual: uid_t)
    case connectFailed(Int32)
    case peerCredentialsUnavailable(Int32)
    case peerUIDMismatch(expected: uid_t, actual: uid_t)

    /// True when the failure is a trust/ownership violation rather than the server simply being stopped.
    var isSecurityViolation: Bool {
        switch self {
        case .notRunning, .connectFailed:
            false
        case .directoryIsNotDirectory,
             .directoryNotOwnedByUser,
             .directoryPermissionsTooBroad,
             .socketIsNotSocket,
             .socketNotOwnedByUser,
             .peerCredentialsUnavailable,
             .peerUIDMismatch:
            true
        }
    }

    var errorDescription: String? {
        switch self {
        case .notRunning:
            "Local server socket is not running"
        case .directoryIsNotDirectory(let path):
            "Local server runtime path is not a directory: \(path)"
        case .directoryNotOwnedByUser(let expected, let actual):
            "Local server directory is owned by uid \(actual), expected \(expected)"
        case .directoryPermissionsTooBroad(let mode):
            "Local server directory has unsafe permissions (\(String(mode & 0o777, radix: 8)))"
        case .socketIsNotSocket(let path):
            "Local server path is not a Unix socket: \(path)"
        case .socketNotOwnedByUser(let expected, let actual):
            "Local server socket is owned by uid \(actual), expected \(expected)"
        case .connectFailed(let code):
            "Local server socket connect failed (errno \(code))"
        case .peerCredentialsUnavailable(let code):
            "Could not verify local server peer credentials (errno \(code))"
        case .peerUIDMismatch(let expected, let actual):
            "Local server peer uid \(actual) does not match current user \(expected)"
        }
    }
}

/// Resolves the owner Unix socket path for a same-Mac Oppi server using the
/// exact rules in `server/src/local-api-socket.ts`.
enum LocalServerSocketPath {
    static let maxPortableUnixSocketPathBytes = 100
    static let runtimeDirectoryName = "run"
    static let socketFileName = "oppi.sock"
    static let configFileName = "config.json"
    static let identityPublicKeyFileName = "identity_ed25519.pub"

    /// The default server data directory (`~/.config/oppi`), with a DEBUG-only
    /// override (`OPPI_LOCAL_DATA_DIR` env var or `-OPPI_LOCAL_DATA_DIR` arg)
    /// so tests and QA can target a throwaway server without touching live data.
    static func defaultDataDir(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> String {
        #if DEBUG
        if let override = debugDataDirOverride(environment: environment, arguments: arguments) {
            return override
        }
        #endif
        return (homeDirectory() as NSString).appendingPathComponent(".config/oppi")
    }

    #if DEBUG
    static func debugDataDirOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> String? {
        UnixSocketURL.debugDataDirOverride(environment: environment, arguments: arguments)
    }
    #endif

    /// Resolve `<dataDir>/run/oppi.sock`, falling back to
    /// `/tmp/oppi-<uid>/<sha256(resolve(dataDir))[0..<16]>.sock` when the
    /// preferred path exceeds `maxPortableUnixSocketPathBytes` (100 UTF-8 bytes).
    static func resolve(
        dataDir: String,
        uid: uid_t = getuid()
    ) throws -> String {
        let trimmed = dataDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalSocketPathError.emptyDataDirectory }

        let resolvedDataDir = normalizeLexicalPath(trimmed)
        let preferredPath = (resolvedDataDir as NSString)
            .appendingPathComponent(runtimeDirectoryName)
        let preferredSocket = (preferredPath as NSString)
            .appendingPathComponent(socketFileName)

        if preferredSocket.utf8.count <= maxPortableUnixSocketPathBytes {
            return preferredSocket
        }

        let digest = SHA256.hash(data: Data(resolvedDataDir.utf8))
        let hexPrefix = digest.prefix(8).map { byte in
            String(format: "%02x", byte)
        }.joined()
        let fallbackPath = "/tmp/oppi-\(uid)/\(hexPrefix).sock"
        guard fallbackPath.utf8.count <= maxPortableUnixSocketPathBytes else {
            throw LocalSocketPathError.pathTooLong(fallbackPath.utf8.count)
        }
        return fallbackPath
    }

    static func configFilePath(dataDir: String) -> String {
        (normalizeLexicalPath(dataDir) as NSString).appendingPathComponent(configFileName)
    }

    static func identityPublicKeyPath(dataDir: String) -> String {
        (normalizeLexicalPath(dataDir) as NSString).appendingPathComponent(identityPublicKeyFileName)
    }

    /// Lexical path normalization matching Node's `path.resolve` without
    /// following symlinks (so `/var` stays `/var` if passed as `/var/...`).
    private static func normalizeLexicalPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardized
        let standardized = url.path
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    /// The user's own home directory, matching `BundledServerAgent.homeDirectory()`.
    static func homeDirectory() -> String {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }
}

/// Verifies local Unix socket ownership, permissions, and peer credentials
/// before any client sends data over the socket.
enum LocalSocketTrust {
    /// Verify folder ownership/permissions, socket ownership, and connected peer UID.
    static func verify(socketPath: String, expectedUID: uid_t = getuid()) throws {
        try verifyOwnership(socketPath: socketPath, expectedUID: expectedUID)
        try verifyPeerUID(socketPath: socketPath, expectedUID: expectedUID)
    }

    /// Verify via `lstat` (refusing symlinks) that:
    /// 1. The parent folder is a directory owned by `expectedUID` with no group/other access (`mode & 0o077 == 0`).
    /// 2. The socket entry is a Unix socket owned by `expectedUID`.
    static func verifyOwnership(socketPath: String, expectedUID: uid_t = getuid()) throws {
        let directoryPath = (socketPath as NSString).deletingLastPathComponent
        var dirStat = stat()
        if lstat(directoryPath, &dirStat) != 0 {
            if errno == ENOENT { throw LocalSocketTrustError.notRunning }
            throw LocalSocketTrustError.directoryIsNotDirectory(directoryPath)
        }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw LocalSocketTrustError.directoryIsNotDirectory(directoryPath)
        }
        guard dirStat.st_uid == expectedUID else {
            throw LocalSocketTrustError.directoryNotOwnedByUser(expected: expectedUID, actual: dirStat.st_uid)
        }
        guard (dirStat.st_mode & 0o077) == 0 else {
            throw LocalSocketTrustError.directoryPermissionsTooBroad(mode: dirStat.st_mode)
        }

        var sockStat = stat()
        if lstat(socketPath, &sockStat) != 0 {
            if errno == ENOENT { throw LocalSocketTrustError.notRunning }
            throw LocalSocketTrustError.socketIsNotSocket(socketPath)
        }
        guard (sockStat.st_mode & S_IFMT) == S_IFSOCK else {
            throw LocalSocketTrustError.socketIsNotSocket(socketPath)
        }
        guard sockStat.st_uid == expectedUID else {
            throw LocalSocketTrustError.socketNotOwnedByUser(expected: expectedUID, actual: sockStat.st_uid)
        }
    }

    /// Connect a BSD Unix socket and check `LOCAL_PEERCRED` via `getsockopt` so
    /// the listening server process is proven to run as `expectedUID`.
    static func verifyPeerUID(socketPath: String, expectedUID: uid_t = getuid()) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalSocketTrustError.connectFailed(errno)
        }
        defer { _ = Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPathLen else {
            throw LocalSocketTrustError.connectFailed(ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
            buffer[pathBytes.count] = 0
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectResult != 0 {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw LocalSocketTrustError.notRunning
            }
            throw LocalSocketTrustError.connectFailed(code)
        }

        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let optResult = Darwin.getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        guard optResult == 0, cred.cr_version == XUCRED_VERSION else {
            throw LocalSocketTrustError.peerCredentialsUnavailable(optResult == 0 ? 0 : errno)
        }
        guard cred.cr_uid == expectedUID else {
            throw LocalSocketTrustError.peerUIDMismatch(expected: expectedUID, actual: cred.cr_uid)
        }
    }

    /// Verify that a regular file (such as `config.json`) is owned by `expectedUID`
    /// and is not a symlink before reading sensitive data from it.
    static func verifyOwnedFile(path: String, expectedUID: uid_t = getuid()) throws {
        var fileStat = stat()
        guard lstat(path, &fileStat) == 0 else {
            throw LocalSocketTrustError.notRunning
        }
        guard (fileStat.st_mode & S_IFMT) == S_IFREG else {
            throw LocalSocketTrustError.socketIsNotSocket(path)
        }
        guard fileStat.st_uid == expectedUID else {
            throw LocalSocketTrustError.socketNotOwnedByUser(expected: expectedUID, actual: fileStat.st_uid)
        }
    }
}

/// Reads the local server's Ed25519 public identity fingerprint directly from
/// `<dataDir>/identity_ed25519.pub` so the Mac app can identify a local server
/// and check declined/existing state BEFORE reading `config.json` and without
/// ever sending the owner token to `/server/info`.
enum LocalServerIdentity {
    /// RFC 8410 Ed25519 SubjectPublicKeyInfo (SPKI) DER prefix (12 bytes) before the 32-byte raw key.
    private static let ed25519SPKIPrefix = Data([
        0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00,
    ])

    static func readFingerprint(dataDir: String, expectedUID: uid_t = getuid()) throws -> String {
        let path = LocalServerSocketPath.identityPublicKeyPath(dataDir: dataDir)
        try LocalSocketTrust.verifyOwnedFile(path: path, expectedUID: expectedUID)
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        guard let fingerprint = parseEd25519SPKIFingerprint(pem: pem) else {
            throw LocalSocketTrustError.socketIsNotSocket(path)
        }
        return fingerprint
    }

    static func parseEd25519SPKIFingerprint(pem: String) -> String? {
        let body = pem
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
            .joined()
        guard let der = Data(base64Encoded: body),
              der.count == ed25519SPKIPrefix.count + 32,
              der.starts(with: ed25519SPKIPrefix) else {
            return nil
        }
        let rawKey = der.dropFirst(ed25519SPKIPrefix.count)
        let digest = Data(SHA256.hash(data: rawKey))
        let base64URL = digest.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "sha256:\(base64URL)"
    }
}
