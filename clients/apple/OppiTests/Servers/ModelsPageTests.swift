import Foundation
import Testing
import UIKit
@testable import Oppi

/// The Models page: the host's sections and jobs as it sends them, sections that fold and stay
/// folded on this device, and saves that show the host's answer or its refusal.
@Suite("Models page")
@MainActor
struct ModelsPageTests {
    private let serverId = "models-server"
    private let host = "models-server.test"

    private struct Fixture: Decodable {
        let response: ModelJobsResponse
    }

    private static func fixtureResponse() throws -> ModelJobsResponse {
        try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("model-jobs.json")).response
    }

    private static func freshDefaults() throws -> UserDefaults {
        let name = "ModelsPageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private static func json(_ data: Data, _ request: URLRequest, status: Int = 200) -> (Data, HTTPURLResponse) {
        (data, HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!)
    }

    private func show(_ screen: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func hide(_ window: UIWindow) {
        hideTestWindow(window)
        window.rootViewController = nil
    }

    @Test("the page lists every section and job in the host's order, then this device's Dictation, and a fold stays folded")
    func rendersPayloadAndRemembersFolds() async throws {
        let response = try Self.fixtureResponse()
        let body = try JSONEncoder().encode(response)
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            request.url?.path == "/model-jobs" ? Self.json(body, request) : nil
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: host),
            serverInfo: makeTestServerInfo(modelJobs: true)
        )
        let defaults = try Self.freshDefaults()
        let target = ModelsNavTarget(serverId: serverId)
        let page = ModelsViewController(target: target, root: root, folds: ListFoldMemory(page: "models", defaults: defaults))
        let window = try show(page)
        defer { hide(window) }

        let allJobs = response.sections.flatMap(\.jobs).map { ModelsViewController.Item.job($0.id) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.shownItems == allJobs + [.dictation]
        }, "every job shows, in the host's order, before the device's own row")
        let sectionIDs = page.sections().map(\.id)
        #expect(sectionIDs == [.state] + response.sections.map { .jobs($0.id) } + [.device])

        // Folding the first host section leaves its rows out, and a new page on this device
        // opens with it folded.
        let first = try #require(response.sections.first)
        let fold = try #require(page.sections().first { $0.id == .jobs(first.id) }?.fold)
        #expect(!fold.isFolded)
        fold.toggle()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !page.shownItems.contains(.job(first.jobs[0].id))
        })
        let reopened = ModelsViewController(target: target, root: root, folds: ListFoldMemory(page: "models", defaults: defaults))
        reopened.store.replace(with: response, from: reopened.store.beginRead())
        let reopenedSection = try #require(reopened.sections().first { $0.id == .jobs(first.id) })
        #expect(reopenedSection.fold?.isFolded == true)
        #expect(reopenedSection.items.isEmpty)
    }

    @Test("a save is pending until the host answers, then shows the job the host returned")
    func saveAppliesTheHostsJob() async throws {
        let (store, response) = try Self.loadedStore()
        let job = try #require(response.sections.flatMap(\.jobs).first { $0.kind == .single && $0.writable })
        let choice = try #require(job.options.last)
        let answered = ModelJob(
            id: job.id, title: job.title, kind: job.kind, value: .one(choice.value),
            valueLabel: choice.title, destination: choice.destination, options: job.options, writable: true
        )
        try await store.save(.one(choice.value), for: job.id) { value in
            #expect(store.pending[job.id] == value, "the job shows the save while it runs")
            #expect(store.job(job.id) == job, "the job keeps its value until the host answers")
            return answered
        }
        #expect(store.pending.isEmpty)
        #expect(store.job(job.id) == answered)
    }

    @Test("a refused save keeps the job and surfaces the host's reason")
    func refusedSaveKeepsTheJob() async throws {
        let reason = "Claude Opus 5.5 is not connected on this server."
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.httpMethod == "PUT", request.url?.path == "/model-jobs/defaultModel" else { return nil }
            return Self.json(Data(#"{"error":"\#(reason)"}"#.utf8), request, status: 400)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: host)
        let (store, _) = try Self.loadedStore()
        let before = store.job("defaultModel")

        do {
            try await store.save(.one("anthropic/claude-opus-5-5"), for: "defaultModel") {
                try await client.setModelJob(id: "defaultModel", value: $0)
            }
            Issue.record("the host refused the save")
        } catch {
            #expect(error.localizedDescription == reason)
        }
        #expect(store.pending.isEmpty)
        #expect(store.job("defaultModel") == before)
        #expect(store.refusals["defaultModel"] == reason, "the page shows the reason under the job")

        // The next save of the job clears the reason.
        try await store.save(.one("x"), for: "defaultModel") { _ in
            #expect(store.refusals["defaultModel"] == nil)
            return try #require(before)
        }
        #expect(store.refusals.isEmpty)
    }

    @Test("a save that answers after a host switch changes nothing on the new host")
    func saveAfterResetIsDropped() async throws {
        let (store, response) = try Self.loadedStore()
        let job = try #require(response.sections.first?.jobs.first)
        try await store.save(.one("x"), for: job.id) { _ in
            store.reset()
            store.replace(with: response, from: store.beginRead())
            return ModelJob(id: job.id, title: job.title, kind: job.kind, value: .one("x"), valueLabel: "X", options: [], writable: true)
        }
        #expect(store.job(job.id) == job)
        #expect(store.pending.isEmpty)
    }

    @Test("options list under their headings in the order each heading first comes")
    func optionGroups() throws {
        let job = try #require(try Self.fixtureResponse().sections.flatMap(\.jobs).first { $0.id == "titlesAndSuggestions" })
        let groups = ModelJobOptionGroup.groups(job.options)
        #expect(groups.map(\.title) == [nil, "Anthropic", "OpenRouter", "oMLX"])
        #expect(groups.flatMap(\.options) == job.options)
        #expect(groups[1].options.count == 3)
    }

    @Test("a fold is kept per page on this device and reads unfolded until someone folds it")
    func foldMemory() throws {
        let defaults = try Self.freshDefaults()
        let models = ListFoldMemory(page: "models", defaults: defaults)
        #expect(!models.isFolded("sessions"))
        models.setFolded(true, for: "sessions")
        #expect(ListFoldMemory(page: "models", defaults: defaults).isFolded("sessions"))
        #expect(!ListFoldMemory(page: "providers", defaults: defaults).isFolded("sessions"))
        models.setFolded(false, for: "sessions")
        #expect(!ListFoldMemory(page: "models", defaults: defaults).isFolded("sessions"))
    }

    @Test("a row says where its data goes, what it is when nothing opens, the host's note, a restart wait, and a refusal")
    func rowDetailLines() {
        let job = ModelJob(
            id: "job", title: "Job", detail: "What the job is.", kind: .single, value: .one("a"), valueLabel: "A",
            destination: "On this Mac", options: [], writable: true, restartRequired: true, note: "Note"
        )
        #expect(ModelsViewController.detailLines(of: job, opens: true, refusal: nil) == ["On this Mac", "Note", "Applies after a restart."])
        #expect(ModelsViewController.detailLines(of: job, opens: false, refusal: "Not connected.") == [
            "On this Mac", "What the job is.", "Note", "Applies after a restart.", "Couldn\u{2019}t save: Not connected.",
        ])
    }

    @Test("an option's subtitle leaves out a destination its heading already names")
    func optionSubtitle() {
        let sameAsHeading = ModelJobOption(value: "a", title: "A", destination: "Anthropic", group: "Anthropic")
        let routed = ModelJobOption(value: "g", title: "G", subtitle: "Fast", destination: "OpenRouter \u{2192} Google", group: "OpenRouter")
        let sameAsTitle = ModelJobOption(value: "o", title: "OpenRouter", subtitle: "Cloud", destination: "OpenRouter", group: "Cloud")
        #expect(ModelJobPickerViewController.subtitle(of: sameAsHeading) == nil)
        #expect(ModelJobPickerViewController.subtitle(of: sameAsTitle) == "Cloud")
        #expect(ModelJobPickerViewController.subtitle(of: routed) == "Fast \u{b7} OpenRouter \u{2192} Google")
    }

    @Test("a multi tap adds or takes out an option, and All models or the last option out is the empty list")
    func multiToggling() {
        let value = ModelJobValue.many(["a", "b"])
        #expect(value.toggling("c") == .many(["a", "b", "c"]))
        #expect(value.toggling("a") == .many(["b"]))
        #expect(ModelJobValue.many(["a"]).toggling("a") == .many([]))
        #expect(ModelJobValue.many([]).toggling("a") == .many(["a"]), "a tap on all models narrows to that one")
        #expect(ModelJobValue.none.toggling("a") == .many(["a"]))
        #expect(value.toggling(nil) == .many([]))
    }

    @Test("saves asked for while one is in flight go once it answers, the latest winning")
    func savesCoalesce() async throws {
        let (store, response) = try Self.loadedStore()
        let job = try #require(response.sections.flatMap(\.jobs).first { $0.kind == .multi })
        let host = HeldWrites(job: job)
        let first = Task { try await store.save(.many(["a"]), for: job.id, using: host.write) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.sent.count == 1 })

        // Two more taps while the host holds the first: both return at once.
        try await store.save(.many(["a", "b"]), for: job.id, using: host.write)
        try await store.save(.many(["a", "b", "c"]), for: job.id, using: host.write)
        #expect(store.pending[job.id] == .many(["a", "b", "c"]), "the job shows the latest asked for")
        #expect(host.sent.count == 1)

        host.answerNext()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.sent.count == 2 })
        host.answerNext()
        try await first.value
        #expect(host.sent == [.many(["a"]), .many(["a", "b", "c"])], "the middle tap is folded into the latest")
        #expect(store.pending.isEmpty)
        #expect(store.job(job.id)?.value == .many(["a", "b", "c"]))
    }

    @Test("a read that may predate a save keeps the save's job; a read begun after it takes the host's")
    func readsKeepSaves() async throws {
        let (store, response) = try Self.loadedStore()
        let job = try #require(response.sections.flatMap(\.jobs).first { $0.kind == .multi })
        let host = HeldWrites(job: job)
        // The host's read, with the job at a value neither the store nor the save has.
        let elsewhere = ModelJob(
            id: job.id, title: job.title, kind: job.kind, value: .many(["z"]),
            valueLabel: "Z", options: job.options, writable: job.writable
        )
        let read = ModelJobsResponse(sections: response.sections.map { section in
            ModelJobSection(id: section.id, title: section.title, jobs: section.jobs.map { $0.id == job.id ? elsewhere : $0 })
        })

        // A read arrives while the save is in flight: the job stays as the store has it.
        let early = store.beginRead()
        let save = Task { try await store.save(.many(["a"]), for: job.id, using: host.write) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.sent.count == 1 })
        store.replace(with: read, from: early)
        #expect(store.job(job.id) == job)
        #expect(store.pending[job.id] == .many(["a"]))
        host.answerNext()
        try await save.value
        #expect(store.job(job.id)?.value == .many(["a"]))

        // The same read arriving after the answer may predate the save: the save stays.
        store.replace(with: read, from: early)
        #expect(store.job(job.id)?.value == .many(["a"]))

        // A read begun after the answer is the host's word.
        store.replace(with: read, from: store.beginRead())
        #expect(store.job(job.id) == elsewhere)
    }

    @Test("a picker left during its save neither closes nor alerts, and a refusal shows on the Models page")
    func pickerLeftMidSave() async throws {
        let (store, response) = try Self.loadedStore()
        let jobs = response.sections.flatMap(\.jobs)
        let single = try #require(jobs.first { $0.kind == .single && $0.writable })
        let multi = try #require(jobs.first { $0.kind == .multi && $0.writable })
        let root = UIViewController()
        let window = try show(root)
        defer { hide(window) }
        let navigation = try #require(root.navigationController)

        // A single choice the host takes after Back: the page stays on top.
        let singleHost = HeldWrites(job: single)
        let singlePicker = ModelJobPickerViewController(jobId: single.id, store: store) { value in
            try await store.save(value, for: single.id, using: singleHost.write)
        }
        navigation.pushViewController(singlePicker, animated: false)
        let choice = try #require(single.options.first { single.value != .one($0.value) })
        let singleSave = try #require(singlePicker.choose(.option(choice.value)))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { singleHost.sent.count == 1 })
        navigation.popViewController(animated: false)
        singleHost.answerNext()
        await singleSave.value
        #expect(navigation.viewControllers == [root])
        #expect(store.job(single.id)?.value == .one(choice.value))

        // A multi save the host refuses after Back: no alert from the closed picker, and the
        // reason waits under the job's row.
        let reason = "Not connected on this server."
        let multiHost = HeldWrites(job: multi)
        let multiPicker = ModelJobPickerViewController(jobId: multi.id, store: store) { value in
            try await store.save(value, for: multi.id, using: multiHost.write)
        }
        navigation.pushViewController(multiPicker, animated: false)
        let multiSave = try #require(multiPicker.choose(.all))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { multiHost.sent == [.many([])] })
        navigation.popViewController(animated: false)
        multiHost.refuseNext(reason)
        await multiSave.value
        #expect(navigation.viewControllers == [root])
        #expect(root.presentedViewController == nil)
        #expect(store.job(multi.id) == multi)
        #expect(store.refusals[multi.id] == reason)
    }

    @Test("a multi picker lists All models first, checked only for the empty list")
    func pickerAllModelsRow() throws {
        let (store, response) = try Self.loadedStore()
        let multi = try #require(response.sections.flatMap(\.jobs).first { $0.kind == .multi && $0.writable })
        let picker = ModelJobPickerViewController(jobId: multi.id, store: store) { _ in }
        #expect(picker.sections().first?.items == [.all])
        let single = try #require(response.sections.flatMap(\.jobs).first { $0.kind == .single && $0.writable })
        let singlePicker = ModelJobPickerViewController(jobId: single.id, store: store) { _ in }
        #expect(!singlePicker.sections().flatMap(\.items).contains(.all))
    }
}

/// A host that holds each `PUT /model-jobs/{id}` until the test answers or refuses it, and
/// answers with the job at the value it was sent.
@MainActor
private final class HeldWrites {
    let job: ModelJob
    private(set) var sent: [ModelJobValue] = []
    private var held: [CheckedContinuation<Result<Void, Error>, Never>] = []

    init(job: ModelJob) {
        self.job = job
    }

    func write(_ value: ModelJobValue) async throws -> ModelJob {
        sent.append(value)
        try await withCheckedContinuation { held.append($0) }.get()
        return ModelJob(
            id: job.id, title: job.title, detail: job.detail, kind: job.kind, value: value,
            valueLabel: job.valueLabel, options: job.options, writable: job.writable
        )
    }

    func answerNext() {
        held.removeFirst().resume(returning: .success(()))
    }

    func refuseNext(_ reason: String) {
        held.removeFirst().resume(returning: .failure(Refusal(reason: reason)))
    }

    private struct Refusal: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}

extension ModelsPageTests {
    /// A store holding the protocol fixture's jobs, as a page's first read leaves it.
    fileprivate static func loadedStore() throws -> (ModelJobsStore, ModelJobsResponse) {
        let store = ModelJobsStore()
        let response = try fixtureResponse()
        store.replace(with: response, from: store.beginRead())
        return (store, response)
    }
}
