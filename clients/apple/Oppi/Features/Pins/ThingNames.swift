import Foundation
import Observation

/// What a pin's row or a tile says of a server's thing: its name and its kind, once its server said where
/// it lives (`ThingHomes`) and while the lock there is open; nothing else, so the list says a generic word.
/// Asked anew after `refresh`, and once the thing's pin has another `rev`: it was renamed or moved. Until the
/// home has answered then it counts as unknown, locked while anything of the server may be; while the `rev`
/// is the same, what is known goes on showing. Kept in memory only, as the homes are.
@MainActor @Observable
final class ThingNames {
    static let shared = ThingNames()

    struct Shown: Equatable {
        var name: String?
        /// The server's word for what it is ("Board").
        var kind: String?
    }

    private struct Key: Hashable {
        let serverId: String
        let thingId: String
    }

    /// What an answer belongs to: one from before a rename, a move or a refresh no longer counts.
    private struct Round: Equatable {
        let refreshes: Int
        /// Nil without a pin that says it.
        let rev: String?
    }

    private struct Known {
        var shown: Shown
        /// When its home was last answered.
        let round: Round
    }

    private var refreshes = 0
    private var known: [Key: Known] = [:]
    @ObservationIgnored private var askedHomes: [Key: Round] = [:]
    @ObservationIgnored private var askedNames: [Key: Round] = [:]
    /// The names being asked for, in lanes one after the other: each is a page watch, and a server serves a
    /// device only so many at once.
    @ObservationIgnored private var lanes: [Int: Task<Void, Never>] = [:]
    static let laneCount = 8

    /// What may be said of the thing now, and asks its server for what is missing. A list calls it in each
    /// `updateProperties()`, so an answer, a lock and an unlock draw it again.
    func shown(_ thingId: String, on connection: ServerConnection) -> Shown {
        guard let serverId = connection.currentServerId, let api = connection.apiClient,
              connection.serverCapabilities?.offersThings == true else { return Shown() }
        let key = Key(serverId: serverId, thingId: thingId)
        let round = round(of: thingId, on: connection)
        if askedHomes[key] != round {
            askedHomes[key] = round
            askHome(key, in: round, on: connection, api: api)
        }
        guard let found = known[key] else { return Shown() }
        let isAnswered = found.round == round
        let isSame = isAnswered || (round.rev != nil && found.round.rev == round.rev)
        let lock = isSame ? ThingHomes.shared.lockTarget(thingId, on: serverId) : .unknownHome(serverId: serverId)
        guard !ScopedLockService.shared.isLocked(lock) else { return Shown() }
        // Only now: behind the lock the name isn't even asked for.
        if isAnswered, askedNames[key] != round {
            askedNames[key] = round
            askName(key, in: round, on: connection)
        }
        return found.shown
    }

    /// Everything shown is asked for again: a list appeared, or a server that was away is back.
    func refresh() {
        refreshes += 1
    }

    private func round(of thingId: String, on connection: ServerConnection) -> Round {
        Round(refreshes: refreshes, rev: connection.pins.pin(for: .thing(thingId))?.rev)
    }

    private func askHome(_ key: Key, in round: Round, on connection: ServerConnection, api: APIClient) {
        Task {
            do {
                let thing = try await api.thing(key.thingId)
                guard round == self.round(of: key.thingId, on: connection) else { return }
                ThingHomes.shared.learn(thing, id: key.thingId, on: key.serverId)
                known[key] = Known(shown: Shown(name: known[key]?.shown.name, kind: thing.kind), round: round)
            } catch where ServerConnection.isNotFoundError(error) {
                guard round == self.round(of: key.thingId, on: connection) else { return }
                if known[key] != nil { known[key] = nil }
            } catch {
                // Not the server's answer: the next pass asks again.
                if askedHomes[key] == round { askedHomes[key] = nil }
            }
        }
    }

    /// The thing's own page has its name. Asked for with nothing the app draws, it has no more than that.
    private func askName(_ key: Key, in round: Round, on connection: ServerConnection) {
        let lane = abs(key.hashValue % Self.laneCount)
        lanes[lane] = Task { [before = lanes[lane]] in
            await before?.value
            guard round == self.round(of: key.thingId, on: connection) else { return }
            let page = ScreenWatch<PlaceItemPage>(
                entry: ServerPlaces.itemEntry, page: key.thingId, draws: { _ in [] }, connection: connection
            )
            page.resume()
            // Nobody was asked, so nobody answers: the lane goes on, and a later pass asks again.
            guard page.isWatching else {
                if askedNames[key] == round { askedNames[key] = nil }
                return
            }
            for await isAnswered in Observations({ page.value != nil || page.end != nil }) where isAnswered { break }
            page.pause()
            guard round == self.round(of: key.thingId, on: connection) else { return }
            guard let title = page.value?.title else {
                if askedNames[key] == round { askedNames[key] = nil }
                return
            }
            if let found = known[key], found.shown.name != title { known[key]?.shown.name = title }
        }
    }
}
