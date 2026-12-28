import Foundation
import OSLog

private let storeLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "PhoneTools")

/// Who calls a phone tool: a paired server's session, or a local MCP client on a
/// paired server's machine (`oppi mcp phone`). Always Allow is kept per tool and per kind, so one never covers another.
enum PhoneToolCallerKind: String, Codable, Sendable, CaseIterable {
    case server
    case localClient
}

/// Where phone tools keep what the owner decided: `PhoneTools/` in the app's Application Support folder.
enum PhoneToolsStorage {
    static func appDefault(fileManager: FileManager = .default) -> URL {
        AppLibrary.applicationSupport(fileManager: fileManager).appendingPathComponent("PhoneTools", isDirectory: true)
    }
}

/// The tools the owner chose Always Allow for, per caller kind. Revoked on the Phone page (MCP Servers › Phone, or Settings › Privacy & Security › Phone Tools).
@MainActor @Observable
final class PhoneToolsGrantStore {
    struct Grant: Codable, Hashable, Sendable {
        let tool: PhoneTool
        let caller: PhoneToolCallerKind
    }

    private(set) var grants: Set<Grant>
    @ObservationIgnored private let fileURL: URL

    /// One stored grant, or nil for a caller kind this build does not know: decoding
    /// drops that entry alone, so the owner's other Always Allow choices survive.
    private struct StoredGrant: Decodable {
        let grant: Grant?

        init(from decoder: Decoder) throws {
            grant = try? Grant(from: decoder)
        }
    }

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("approvals.json")
        let stored = (try? Data(contentsOf: fileURL)).flatMap {
            try? JSONDecoder().decode([StoredGrant].self, from: $0)
        } ?? []
        grants = Set(stored.compactMap(\.grant))
    }

    func allows(_ tool: PhoneTool, for caller: PhoneToolCallerKind) -> Bool {
        grants.contains(Grant(tool: tool, caller: caller))
    }

    func allowAlways(_ tool: PhoneTool, for caller: PhoneToolCallerKind) {
        guard grants.insert(Grant(tool: tool, caller: caller)).inserted else { return }
        save()
    }

    func revoke(_ grant: Grant) {
        guard grants.remove(grant) != nil else { return }
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(grants).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            storeLogger.error("Saving phone tool approvals failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// The events `calendar_create_event` added under an idempotency key, per scope (one paired server:
/// `PhoneToolCaller.idempotencyScope`), for 30 days and at most 500: a repeat with the same key returns the first
/// event instead of adding another.
@MainActor
final class PhoneToolsIdempotencyStore {
    static let lifetime: TimeInterval = 30 * 86_400
    static let capacity = 500

    struct Record: Codable, Equatable {
        let fingerprint: String
        let event: PhoneCalendarEvent
        let createdAt: Date
    }

    enum Lookup: Equatable {
        case new
        case duplicate(PhoneCalendarEvent)
        /// The key was used for an event with other fields.
        case conflict
    }

    private var records: [String: Record]
    private let fileURL: URL
    private let now: () -> Date

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        fileURL = directory.appendingPathComponent("created-events.json")
        self.now = now
        records = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
        prune()
    }

    func lookup(key: String, scope: String, fingerprint: String) -> Lookup {
        guard let record = records[Self.scoped(key, scope)], now().timeIntervalSince(record.createdAt) < Self.lifetime else {
            return .new
        }
        return record.fingerprint == fingerprint ? .duplicate(record.event) : .conflict
    }

    func remember(key: String, scope: String, fingerprint: String, event: PhoneCalendarEvent) {
        records[Self.scoped(key, scope)] = Record(fingerprint: fingerprint, event: event, createdAt: now())
        prune()
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            storeLogger.error("Saving created events failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        records = records.filter { $0.value.createdAt > cutoff }
        if records.count > Self.capacity {
            let newest = records.sorted { $0.value.createdAt > $1.value.createdAt }.prefix(Self.capacity)
            records = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    static func scoped(_ key: String, _ scope: String) -> String {
        "\(scope)|\(key)"
    }
}
