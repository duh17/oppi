import Foundation
import Network
import UIKit

/// The key's home: one Keychain item for this device only, never synced or backed up.
struct DictationServerKeyStorage {
    var load: () throws -> String?
    var save: (String) throws -> Void
    var delete: () throws -> Void

    static func keychain(service: String = "\(SharedConstants.keychainService).dictation-server") -> Self {
        let scope = KeychainService.GenericPasswordScope(
            service: service,
            accessGroup: nil,
            accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
        return Self(
            load: {
                try KeychainService.readGenericPassword(account: "key", in: scope)
                    .map { String(decoding: $0, as: UTF8.self) }
            },
            save: { try KeychainService.upsertGenericPassword(Data($0.utf8), account: "key", in: scope) },
            delete: { try KeychainService.deleteGenericPassword(account: "key", in: scope) }
        )
    }
}

/// The one dictation server this device uses, and whether it works. A mic tap reads the
/// remembered answer and never waits for a check. While the server is the chosen engine, checks
/// run when the app becomes active, when the network changes, after a change to it, and beside a
/// take that could not use it.
@MainActor @Observable
final class DictationServerStore {
    static let shared = DictationServerStore()

    enum Status: Equatable, Sendable {
        /// Not asked yet: a take tries it.
        case unknown
        case works
        case failed(DictationServerProblem)
    }

    private(set) var server: DictationServer?
    private(set) var status: Status = .unknown
    /// What the server lists, as last read since launch.
    private(set) var models: [String] = []
    /// Why it did not take the last whole recording sent to it.
    private(set) var recordingProblem: DictationServerProblem?
    /// It took a request only without this device's Words, so takes leave them out.
    private(set) var refusesKeywords = false
    private var runningChecks = 0
    var isChecking: Bool { runningChecks > 0 }

    // What the running take learned, for its notice.
    @ObservationIgnored private var takeProblem: DictationServerProblem?
    /// Set once the take sent its whole recording; the inner value is why the server refused it.
    @ObservationIgnored private var takeRecording: DictationServerProblem??
    /// This device transcribed the take, from its start or at Stop.
    @ObservationIgnored private var deviceTookOver = false
    /// A pass over the whole recording worked and heard nothing.
    @ObservationIgnored private var heardNothing = false
    /// The recording passed the package's limit, so its pass missed the end.
    @ObservationIgnored private var recordingWasCut = false
    /// The problem a notice already told, until it is over: known, it is not repeated every take.
    @ObservationIgnored private var toldProblem: DictationServerProblem?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keys: DictationServerKeyStorage
    @ObservationIgnored private let consent: AISharingConsent
    @ObservationIgnored private let words: DictationWordsStore
    @ObservationIgnored private let tailnet: RexTailnetGate
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPath: String?

    private static let serverKey = "\(AppIdentifiers.subsystem).voice.dictationServer"

    init(
        defaults: UserDefaults = .standard,
        keys: DictationServerKeyStorage = .keychain(),
        consent: AISharingConsent = .device,
        words: DictationWordsStore = .shared,
        tailnet: RexTailnetGate = .device
    ) {
        self.defaults = defaults
        self.keys = keys
        self.consent = consent
        self.words = words
        self.tailnet = tailnet
        load()
    }

    private func load() {
        server = defaults.data(forKey: Self.serverKey)
            .flatMap { try? JSONDecoder().decode(DictationServer.self, from: $0) }
    }

    // MARK: - Setting it

    /// Keeps `entry` in place of any other server, makes it the dictation engine, since people add
    /// one to dictate with it, and checks it. At the same address, no key keeps the one it has.
    func save(_ entry: DictationServerEntry, model: String? = nil, recordingModel: String? = nil) throws {
        let sameAddress = server?.url == entry.url
        let keepsKey = sameAddress && entry.key == nil
        var selection = AppPreferenceStore.Voice.engineSelection(in: defaults)
        let saved = DictationServer(
            id: UUID(), url: entry.url,
            hasKey: entry.key != nil || (keepsKey && server?.hasKey == true),
            model: Self.nonBlank(model), recordingModel: Self.nonBlank(recordingModel),
            replacedEngine: selection.mode == .customServer ? server?.replacedEngine : selection.mode.rawValue
        )
        let record = try JSONEncoder().encode(saved)
        if let key = entry.key {
            try keys.save(key)
        } else if !keepsKey {
            try keys.delete()
        }
        if !sameAddress {
            withdrawConsent()
            models = []
        }
        defaults.set(record, forKey: Self.serverKey)
        server = saved
        settingsChanged()
        selection.mode = .customServer
        AppPreferenceStore.Voice.setEngineSelection(selection, in: defaults)
        watchNetwork()
        refresh()
    }

    func setModel(_ model: String?) {
        update { $0.model = Self.nonBlank(model) }
    }

    func setRecordingModel(_ model: String?) {
        update { $0.recordingModel = Self.nonBlank(model) }
    }

    private func update(_ change: (inout DictationServer) -> Void) {
        guard var changed = server else { return }
        change(&changed)
        guard changed != server, let record = try? JSONEncoder().encode(changed) else { return }
        defaults.set(record, forKey: Self.serverKey)
        server = changed
        settingsChanged()
        refresh()
    }

    /// What was wrong before says nothing about the new settings.
    private func settingsChanged() {
        status = .unknown
        recordingProblem = nil
        refusesKeywords = false
        toldProblem = nil
    }

    /// The engine dictation goes back to without this server, while it is the engine.
    var engineAfterRemoval: AppPreferenceStore.Voice.EngineMode {
        server?.replacedEngine.flatMap(AppPreferenceStore.Voice.EngineMode.init(rawValue:)) ?? .onDevice
    }

    /// Forgets the server: its address, key and permission, and it as the dictation engine.
    func remove() throws {
        try keys.delete()
        let engine = engineAfterRemoval
        withdrawConsent()
        refreshTask?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPath = nil
        defaults.removeObject(forKey: Self.serverKey)
        server = nil
        models = []
        settingsChanged()
        var selection = AppPreferenceStore.Voice.engineSelection(in: defaults)
        if selection.mode == .customServer {
            selection.mode = engine
            AppPreferenceStore.Voice.setEngineSelection(selection, in: defaults)
        }
    }

    private func withdrawConsent() {
        guard let server else { return }
        consent.withdraw(server.consentRecipient, serverId: DictationServer.consentScope)
    }

    private static func nonBlank(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Checking it

    /// Whether a take that starts now goes to the server.
    var takesDictation: Bool {
        guard server != nil else { return false }
        if case .failed = status { return false }
        return true
    }

    private var isChosen: Bool {
        AppPreferenceStore.Voice.engineSelection(in: defaults).mode == .customServer
    }

    func sceneDidBecomeActive() {
        // Preferences could not be read when the system launched the app before the first unlock.
        if server == nil { load() }
        watchNetwork()
        if isChosen { refresh() }
    }

    /// Checks in the background, in place of a check under way, whose answer is dropped.
    func refresh() {
        guard server != nil else { return }
        refreshTask?.cancel()
        refreshTask = Task { await ask() }
    }

    /// The same, for a page that waits for it.
    func check() async {
        refresh()
        await refreshTask?.value
    }

    private func ask() async {
        guard let asked = server else { return }
        runningChecks += 1
        defer { runningChecks -= 1 }
        do {
            // Words go to a server only once the person allowed it. They go also when it refused
            // them before: this is how that is found over.
            let keywords = consent.isGranted(asked.consentRecipient, serverId: DictationServer.consentScope)
                ? words.words : []
            let answer = try await target(keywords: keywords).check()
            guard !Task.isCancelled, server == asked else { return }
            models = answer.models
            if let problem = answer.problem {
                status = .failed(problem)
                return
            }
            if !keywords.isEmpty { refusesKeywords = answer.refusesKeywords }
            status = .works
            toldProblem = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), server == asked else { return }
            status = .failed(DictationServerProblem(error))
        }
    }

    /// The server, its key and this device's Words for a take.
    func takeTarget() throws -> DictationServerTarget {
        try target(keywords: refusesKeywords ? [] : words.words)
    }

    private func target(keywords: [String]) throws -> DictationServerTarget {
        guard let server else { throw VoiceInputError.serverNotConnected }
        let key = server.hasKey ? try keys.load() : nil
        if server.hasKey, key == nil { throw DictationServerProblem.keyMissing }
        return DictationServerTarget(server: server, key: key, keywords: keywords, tailnet: tailnet)
    }

    private func watchNetwork() {
        guard server != nil, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status) \(ConnectionCoordinator.interfaceSignature(path))"
            Task { @MainActor in self?.networkChanged(to: signature) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func networkChanged(to signature: String) {
        defer { lastPath = signature }
        // The first report is the network the app already has.
        guard let lastPath, lastPath != signature, isChosen,
              UIApplication.shared.applicationState != .background else { return }
        refresh()
    }

    // MARK: - Takes

    /// A take starts. With the server chosen but known not to work, this device dictates, and the
    /// server is asked again meanwhile, for the next take.
    func beginTake(chosen: Bool) {
        takeProblem = nil
        takeRecording = nil
        deviceTookOver = false
        heardNothing = false
        recordingWasCut = false
        guard chosen, server != nil, case .failed(let problem) = status else { return }
        takeProblem = problem
        deviceTookOver = true
        refresh()
    }

    /// The running take could not use the server, or lost it. Asks again at once, so a server
    /// that is back takes the next one.
    func noteTakeFailure(_ error: any Error) {
        guard server != nil, !(error is CancellationError) else { return }
        let problem = DictationServerProblem(error)
        takeProblem = problem
        status = .failed(problem)
        refresh()
    }

    /// The running take sent its whole recording: nil when the server transcribed it. The live
    /// session was lost before that, perhaps only at Stop, so the server is asked again.
    func noteRecording(_ problem: DictationServerProblem?) {
        guard server != nil else { return }
        takeRecording = .some(problem)
        recordingProblem = problem
        refresh()
    }

    /// This device has the running take, or transcribed it.
    func noteDeviceTookOver() { deviceTookOver = true }

    /// What the pass over the take's recording had to work with, and whether it heard anything.
    func noteRecordingPass(cut: Bool, heard: Bool) {
        recordingWasCut = cut
        heardNothing = !heard
    }

    /// The text of a take that lost its live session: `final`, but a recording that was cut never
    /// takes the place of live text that holds more.
    func takeText(final: String, live: String) -> String {
        recordingWasCut && live.count > final.count ? live : final
    }

    /// Whether that take can miss words: nothing transcribed what came after the live text, or the
    /// recording was cut. Silence misses none.
    func takeMissesWords(keptLiveText: Bool, text: String) -> Bool {
        recordingWasCut || (keptLiveText && !(heardNothing && text.isEmpty))
    }

    /// The running take went on without this device's Words, which the server refused.
    func noteKeywordsRefused() {
        refusesKeywords = server != nil
    }

    /// What the person should know about the take that just finished: why the server did not
    /// transcribe it, when that is something to fix. Out of reach is not, and the mic shows it.
    func takeNotice(device: String = ThisDevice.kind) -> (message: String, summary: String)? {
        guard let server else { return nil }
        let tookOver = deviceTookOver ? " " + String(localized: "This \(device) took over.") : ""
        func summary(_ problem: DictationServerProblem) -> String {
            String(localized: "Dictation server: \(problem.title)")
        }
        let transcribed = takeRecording == .some(.none)
        if let takeProblem, takeProblem != .unreachable, takeProblem != toldProblem {
            toldProblem = takeProblem
            return (takeProblem.explanation(host: server.name, device: device) + (transcribed
                ? " " + String(localized: "There was no live text, but it transcribed the whole recording.")
                : tookOver), summary(takeProblem))
        }
        if case .some(.some(let problem)) = takeRecording, problem != .unreachable, takeProblem == nil || takeProblem == .unreachable {
            return (String(localized: "The live text was lost.") + " "
                + problem.recordingExplanation(host: server.name, device: device) + tookOver, summary(problem))
        }
        return nil
    }
}
