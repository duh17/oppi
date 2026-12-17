import Foundation

/// A stored credential's provider id and pi-ai type (`api_key` or `oauth`), without its secret.
public struct PiCredentialInfo: Codable, Sendable, Equatable {
    public let providerId: String
    public let type: String

    public init(providerId: String, type: String) {
        self.providerId = providerId
        self.type = type
    }
}

/// Where the host keeps provider credentials: one pi-ai `Credential` JSON object per provider id, stored and returned
/// as given, so fields pi-ai adds (an OAuth client id, scopes, an account id) survive unchanged.
public protocol PiCredentialBacking: Sendable {
    func readCredential(providerId: String) async throws -> Data?
    func writeCredential(_ json: Data, providerId: String) async throws
    func deleteCredential(providerId: String) async throws
    func listCredentials() async throws -> [PiCredentialInfo]
}

/// What a credential update stores.
public enum PiCredentialUpdate: Sendable {
    case keep
    case set(Data)
    case delete
}

/// The credentials every `PiRuntime` of the app shares. Writes are serialized per provider id across all of them,
/// so pi-ai's OAuth refresh runs once per provider however many sessions need it (a refresh rotates the refresh
/// token; two at once would end the sign-in), and the new credential is stored before any waiter reads it.
public actor PiCredentialStore {
    private let backing: any PiCredentialBacking
    private var held: Set<String> = []
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var waiters: [String: [Waiter]] = [:]

    public init(backing: any PiCredentialBacking) {
        self.backing = backing
    }

    public func read(providerId: String) async throws -> Data? {
        try await backing.readCredential(providerId: providerId)
    }

    public func list() async throws -> [PiCredentialInfo] {
        try await backing.listCredentials()
    }

    /// Runs `update` with the current credential while holding `providerId`'s lock, stores its result, and returns
    /// the credential stored afterwards. Cancelling the task while it waits for the lock throws `CancellationError`
    /// and leaves the queue; once it holds the lock it finishes.
    public func modify(
        providerId: String,
        _ update: @Sendable (Data?) async throws -> PiCredentialUpdate
    ) async throws -> Data? {
        try await acquire(providerId)
        defer { release(providerId) }
        let current = try await backing.readCredential(providerId: providerId)
        switch try await update(current) {
        case .keep:
            return current
        case .set(let json):
            try await backing.writeCredential(json, providerId: providerId)
            return json
        case .delete:
            try await backing.deleteCredential(providerId: providerId)
            return nil
        }
    }

    public func delete(providerId: String) async throws {
        try await acquire(providerId)
        defer { release(providerId) }
        try await backing.deleteCredential(providerId: providerId)
    }

    private func acquire(_ providerId: String) async throws {
        guard held.contains(providerId) else {
            held.insert(providerId)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enqueue(Waiter(id: id, continuation: continuation), providerId: providerId)
            }
        } onCancel: {
            Task { await self.leaveQueue(id, providerId: providerId) }
        }
    }

    private func enqueue(_ waiter: Waiter, providerId: String) {
        if Task.isCancelled {
            waiter.continuation.resume(throwing: CancellationError())
        } else {
            waiters[providerId, default: []].append(waiter)
        }
    }

    private func leaveQueue(_ id: UUID, providerId: String) {
        guard var queue = waiters[providerId], let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[providerId] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// Hands the lock to the next waiter, if any, without releasing it in between.
    private func release(_ providerId: String) {
        if var queue = waiters[providerId], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[providerId] = queue.isEmpty ? nil : queue
            next.continuation.resume()
        } else {
            held.remove(providerId)
        }
    }
}

/// Credentials in memory, for a runtime that has none of its own (tests and the default configuration).
public final class PiMemoryCredentialBacking: PiCredentialBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data]

    public init(_ items: [String: Data] = [:]) {
        self.items = items
    }

    public func readCredential(providerId: String) throws -> Data? {
        lock.withLock { items[providerId] }
    }

    public func writeCredential(_ json: Data, providerId: String) throws {
        lock.withLock { items[providerId] = json }
    }

    public func deleteCredential(providerId: String) throws {
        _ = lock.withLock { items.removeValue(forKey: providerId) }
    }

    public func listCredentials() throws -> [PiCredentialInfo] {
        lock.withLock {
            items.keys.sorted().compactMap { providerId in
                guard let data = items[providerId],
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = object["type"] as? String else { return nil }
                return PiCredentialInfo(providerId: providerId, type: type)
            }
        }
    }
}
