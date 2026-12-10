import Foundation

struct DictationDictionaryList: Decodable, Sendable {
    let revision: Int
    let phrases: [String]
    let provider: String?
}

struct DictationTakeDictionarySnapshot: Sendable {
    let selected: [String]
    let sendToServer: Bool
    let provider: String?
}

@MainActor
private final class DictionaryFetchRaceState {
    let work: Task<DictationTakeDictionarySnapshot?, Never>
    var timeoutTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<DictationTakeDictionarySnapshot?, Never>?
    private var settled = false

    init(work: Task<DictationTakeDictionarySnapshot?, Never>) {
        self.work = work
    }

    func install(continuation: CheckedContinuation<DictationTakeDictionarySnapshot?, Never>) {
        if settled {
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
    }

    func finish(with result: DictationTakeDictionarySnapshot?, cancelWork: Bool) {
        guard !settled else { return }
        settled = true
        timeoutTask?.cancel()
        timeoutTask = nil
        if cancelWork { work.cancel() }
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: result)
        }
    }
}

extension APIClient {
    /// A take's phrases and the server's speech provider. The lists are edited on the server's
    /// Dictation Dictionary plugin page, never here.
    func dictationDictionary(
        workspaceId: String?,
        timeoutInterval: TimeInterval? = nil,
        reportsAvailability: Bool = true
    ) async throws -> DictationDictionaryList {
        let (data, response) = try await request(
            "GET",
            path: dictionaryPath(workspaceId),
            timeoutInterval: timeoutInterval,
            reportsAvailability: reportsAvailability
        )
        try checkStatus(response, data: data)
        return try JSONDecoder().decode(DictationDictionaryList.self, from: data)
    }

    /// Bounded per-take dictionary read for dictation startup. Times out cleanly without
    /// tripping endpoint availability probes or stalling microphone startup on a sleeping server.
    @MainActor
    func fetchDictationTakeDictionary(
        workspaceId: String?,
        serverId: String?,
        timeout: Duration
    ) async -> DictationTakeDictionarySnapshot? {
        guard !Task.isCancelled else { return nil }
        let timeoutSeconds = max(
            0.05,
            Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        )
        let work = Task<DictationTakeDictionarySnapshot?, Never> {
            do {
                async let global = self.dictationDictionary(
                    workspaceId: nil,
                    timeoutInterval: timeoutSeconds,
                    reportsAvailability: false
                )
                if let workspaceId {
                    let workspace = try await self.dictationDictionary(
                        workspaceId: workspaceId,
                        timeoutInterval: timeoutSeconds,
                        reportsAvailability: false
                    )
                    let all = try await global
                    let selected = DictationDictionarySelection.make(
                        workspace: workspace.phrases, global: all.phrases
                    ).selected
                    var sendToServer = false
                    var provider: String?
                    if let serverId, let configuredProvider = all.provider,
                       configuredProvider == workspace.provider {
                        provider = configuredProvider
                        sendToServer = DictationDictionaryConsent.isEnabled(
                            serverId: serverId, provider: configuredProvider
                        )
                    }
                    return DictationTakeDictionarySnapshot(
                        selected: selected, sendToServer: sendToServer, provider: provider
                    )
                } else {
                    let all = try await global
                    let selected = DictationDictionarySelection.make(
                        workspace: [], global: all.phrases
                    ).selected
                    var sendToServer = false
                    var provider: String?
                    if let serverId, let configuredProvider = all.provider {
                        provider = configuredProvider
                        sendToServer = DictationDictionaryConsent.isEnabled(
                            serverId: serverId, provider: configuredProvider
                        )
                    }
                    return DictationTakeDictionarySnapshot(
                        selected: selected, sendToServer: sendToServer, provider: provider
                    )
                }
            } catch {
                // Failed/corrupt/timed-out store never revives an earlier snapshot.
                return nil
            }
        }

        let state = DictionaryFetchRaceState(work: work)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    work.cancel()
                    continuation.resume(returning: nil)
                    return
                }
                state.install(continuation: continuation)
                state.timeoutTask = Task { @MainActor in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    state.finish(with: nil, cancelWork: true)
                }
                Task { @MainActor in
                    let result = await work.value
                    state.finish(with: result, cancelWork: false)
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.finish(with: nil, cancelWork: true)
            }
        }
    }

    private func dictionaryPath(_ workspaceId: String?) -> String {
        guard let workspaceId else { return "/dictation/dictionary/global" }
        let escaped = workspaceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        return "/dictation/dictionary/workspaces/\(escaped)"
    }
}
