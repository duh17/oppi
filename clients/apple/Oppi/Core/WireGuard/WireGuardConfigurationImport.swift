import Foundation
import UniformTypeIdentifiers

/// Imports a WireGuard wg-quick `.conf` from a file or QR code payload before
/// handing its text to `WireGuardAddViewController` for review and saving.
enum WireGuardConfigurationImport {
    /// Upper bound for an imported `.conf` file (64 KB). Real wg-quick files
    /// are a few hundred bytes; capping reads protects memory against huge
    /// picks without copying the file elsewhere.
    static let maxFileBytes = 64 * 1024

    enum ImportError: LocalizedError, Equatable, Sendable {
        case fileTooLarge(maxBytes: Int)
        case invalidUTF8
        case empty
        case unreadable(String)
        case notAConfiguration

        var errorDescription: String? {
            switch self {
            case .fileTooLarge(let maxBytes):
                let kb = max(1, maxBytes / 1024)
                return String(localized: "This file is larger than \(kb) KB and can\u{2019}t be a WireGuard configuration.")
            case .invalidUTF8:
                return String(localized: "This file isn\u{2019}t UTF-8 text.")
            case .empty:
                return String(localized: "This file is empty.")
            case .unreadable(let reason):
                return String(localized: "Couldn\u{2019}t read this file. \(reason)")
            case .notAConfiguration:
                return String(localized: "That QR code isn\u{2019}t a WireGuard configuration.")
            }
        }
    }

    /// Content types accepted by the document picker: `.conf` (derived when the
    /// system has no registered type for it) and plain text.
    static var supportedContentTypes: [UTType] {
        var types: [UTType] = []
        if let conf = UTType(filenameExtension: "conf") {
            types.append(conf)
        }
        if let confText = UTType(filenameExtension: "conf", conformingTo: .plainText),
           !types.contains(confText) {
            types.append(confText)
        }
        types.append(.plainText)
        return types
    }

    /// Reads a picked `.conf` file in place using security-scoped access,
    /// without copying it anywhere. Refuses files larger than `maxBytes`,
    /// non-UTF-8 files, and empty files. A leading UTF-8 BOM is handled
    /// cleanly (stripped on decode and by `WireGuardConfigParser`).
    static func readFile(at url: URL, maxBytes: Int = maxFileBytes) throws(ImportError) -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            throw .unreadable(error.localizedDescription)
        }

        guard data.count <= maxBytes else {
            throw .fileTooLarge(maxBytes: maxBytes)
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw .invalidUTF8
        }
        let trimmed = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .empty
        }
        return text
    }

    /// Accepts any QR payload that looks like wg-quick text (contains an
    /// `[Interface]` or `[Peer]` section header line) so the review/paste page
    /// opens pre-filled and reports any real parser error (missing Endpoint,
    /// unsupported key, etc.). Rejects everything else, including `oppi://`
    /// pairing invites.
    static func validateQRPayload(_ payload: String) throws(ImportError) -> String {
        let unmarked = payload.hasPrefix("\u{FEFF}") ? payload.dropFirst() : Substring(payload)
        let normalized = unmarked
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let uncommented = rawLine.firstIndex { $0 == "#" || $0 == ";" }.map { rawLine[..<$0] } ?? rawLine
            let line = uncommented.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), line.hasSuffix("]") else { continue }
            let section = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased()
            if section == "interface" || section == "peer" {
                return payload
            }
        }
        throw .notAConfiguration
    }
}
