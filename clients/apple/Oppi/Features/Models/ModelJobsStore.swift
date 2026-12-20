import Foundation
import Observation

/// The Models page's jobs on one host, as its last read and its saves left them: the page and the
/// pickers it pushes read the same store. A save shows as pending until the host answers; the job
/// then reads the host's answer, and a refusal leaves it as it was with the host's reason, which
/// the page shows under the job even after its picker has closed.
@MainActor @Observable
final class ModelJobsStore {
    /// A read of the host's jobs, begun at a point among this store's saves.
    struct Read {
        fileprivate let mark: Int
    }

    /// The host's sections in its order; nil until a read arrives.
    private(set) var sections: [ModelJobSection]?
    /// Jobs with a save in flight, with the value last asked for: the one being sent, or the one
    /// that goes when the host answers it.
    private(set) var pending: [String: ModelJobValue] = [:]
    /// The host's reason for each job's last refused save, until the job is saved again.
    private(set) var refusals: [String: String] = [:]
    /// Bumped by `reset()`, so a save that answers for the host before a switch changes nothing.
    @ObservationIgnored private var generation = 0
    /// Counts read starts and save answers, so a read knows which answers came after it began.
    @ObservationIgnored private var clock = 0
    /// Each job's last save answer, on `clock`.
    @ObservationIgnored private var answeredAt: [String: Int] = [:]

    func job(_ id: String) -> ModelJob? {
        sections?.lazy.flatMap(\.jobs).first { $0.id == id }
    }

    /// Marks a read of `GET /model-jobs` starting, for `replace(with:from:)`.
    func beginRead() -> Read {
        clock += 1
        return Read(mark: clock)
    }

    /// The host's jobs from `read`, except a job with a save in flight or answered since the read
    /// began: the read may predate that save, so the job keeps the save's state.
    func replace(with response: ModelJobsResponse, from read: Read) {
        let kept = sections.map { current in
            Dictionary(current.flatMap(\.jobs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]
        sections = response.sections.map { section in
            ModelJobSection(id: section.id, title: section.title, jobs: section.jobs.map { job in
                guard pending[job.id] != nil || answeredAt[job.id, default: 0] > read.mark,
                      let mine = kept[job.id] else { return job }
                return mine
            })
        }
    }

    /// Back to nothing read, for another host.
    func reset() {
        generation += 1
        sections = nil
        pending = [:]
        refusals = [:]
    }

    /// Saves `value` for job `jobId` through `write` (the host's `PUT /model-jobs/{id}`). The job
    /// is pending until `write` returns, then reads the job it returned. A save asked for while
    /// one is in flight returns at once and goes when the host answers, the latest asked for
    /// winning, so no change is lost. A throw is the host's refusal: the job keeps its value, a
    /// save waiting behind it is dropped, and `refusals` holds the reason.
    func save(
        _ value: ModelJobValue,
        for jobId: String,
        using write: (ModelJobValue) async throws -> ModelJob
    ) async throws {
        let inFlight = pending[jobId] != nil
        pending[jobId] = value
        refusals[jobId] = nil
        guard !inFlight else { return }
        let started = generation
        defer { if generation == started { pending[jobId] = nil } }
        var sending = value
        while true {
            let saved: ModelJob
            do {
                saved = try await write(sending)
            } catch {
                if generation == started { refusals[jobId] = error.localizedDescription }
                throw error
            }
            guard generation == started else { return }
            apply(saved)
            guard let next = pending[jobId], next != sending else { return }
            sending = next
        }
    }

    private func apply(_ saved: ModelJob) {
        clock += 1
        answeredAt[saved.id] = clock
        sections = sections?.map { section in
            ModelJobSection(
                id: section.id,
                title: section.title,
                jobs: section.jobs.map { $0.id == saved.id ? saved : $0 }
            )
        }
    }
}

extension ModelJobValue {
    /// A `multi` job's value after a tap: on an option, the chosen list with it added or taken
    /// out; on the job's "all" (nil), the empty list, which the protocol reads as every option.
    /// Taking out the last option leaves the empty list too.
    func toggling(_ option: String?) -> ModelJobValue {
        guard let option else { return .many([]) }
        var values = if case .many(let current) = self { current } else { [String]() }
        if let index = values.firstIndex(of: option) { values.remove(at: index) } else { values.append(option) }
        return .many(values)
    }
}

/// A job's options under their headings (`ModelJobOption.group`), headings in the order their
/// first option comes, and options in the host's order within each. Options without a heading
/// form a group of their own.
struct ModelJobOptionGroup: Hashable {
    let title: String?
    let options: [ModelJobOption]

    static func groups(_ options: [ModelJobOption]) -> [Self] {
        var order: [String?] = []
        var byTitle: [String?: [ModelJobOption]] = [:]
        for option in options {
            if byTitle[option.group] == nil { order.append(option.group) }
            byTitle[option.group, default: []].append(option)
        }
        return order.map { Self(title: $0, options: byTitle[$0] ?? []) }
    }
}
