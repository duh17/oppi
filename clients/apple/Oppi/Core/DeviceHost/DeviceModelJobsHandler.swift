import Foundation

/// Mountable `/model-jobs` handler for the on-device host, the Models page of This iPhone:
/// - `GET /model-jobs`
/// - `PUT /model-jobs/{id}`
///
/// It lists only the jobs that have a home on the device, with the server's section and job ids so
/// a section folded on one host stays folded on the other: Default Model (Sessions), kept in
/// `DeviceHost/default-model.json` and chosen from the device's own catalog; and Titles &
/// Suggestions (Background), which Apple's on-device model always does here, so it only says so.
/// The device has no Agents, picker list or thinking default of its own, so those jobs are left out.
struct DeviceModelJobsHandler: Sendable {
    /// Why a save was refused, as the host answers it.
    struct Refusal: Error, Equatable {
        let status: Int
        let message: String
    }

    static let defaultModelJobId = "defaultModel"
    static let titlesJobId = "titlesAndSuggestions"

    /// "On this iPhone": where a model on the device itself sends data.
    let localDestination: String
    /// The device's catalog now (`GET /models`), its default marked.
    let models: @Sendable () async throws -> [ModelInfo]
    /// The saved default's full id (`provider/model`), nil when none is saved.
    let savedDefaultModel: @Sendable () -> String?
    /// Checks a model against the catalog and saves it as the default, as
    /// `PUT /server/resources/pi/default-model` does.
    let saveDefaultModel: @Sendable (String) async -> Result<String, Refusal>
    /// Custom endpoints' names by provider id, for headings.
    let providerNames: @Sendable () -> [String: String]
    /// Whether Apple's on-device model can run now.
    let onDeviceModel: @Sendable () -> LocalAssistAvailability

    func handle(method: String, path: String, body: Data?) async -> DeviceHostRouteResponse? {
        let cleanPath = DeviceHostRoutePath.stripQuery(from: path)
        let upperMethod = method.uppercased()
        if cleanPath == "/model-jobs" {
            guard upperMethod == "GET" else { return .error(statusCode: 405, message: "Method not allowed") }
            do {
                return .json(try await response())
            } catch {
                return .error(statusCode: 500, message: error.localizedDescription)
            }
        }
        guard cleanPath.hasPrefix("/model-jobs/") else { return nil }
        let rawId = String(cleanPath.dropFirst("/model-jobs/".count))
        let jobId = rawId.removingPercentEncoding ?? rawId
        guard upperMethod == "PUT" else { return .error(statusCode: 405, message: "Method not allowed") }
        switch await save(jobId: jobId, body: body) {
        case .success(let job): return .json(job)
        case .failure(let refusal): return .error(statusCode: refusal.status, message: refusal.message)
        }
    }

    // MARK: - Jobs

    func response() async throws -> ModelJobsResponse {
        ModelJobsResponse(sections: [
            ModelJobSection(id: "sessions", title: String(localized: "Sessions"), jobs: [try await defaultModelJob()]),
            ModelJobSection(id: "background", title: String(localized: "Background"), jobs: [titlesJob()]),
        ])
    }

    private func save(jobId: String, body: Data?) async -> Result<ModelJob, Refusal> {
        switch jobId {
        case Self.defaultModelJobId:
            guard let body, let request = try? JSONDecoder().decode(PutModelJobRequest.self, from: body),
                  case .one(let model) = request.value else {
                return .failure(Refusal(status: 400, message: "Request body must be { value: string }"))
            }
            switch await saveDefaultModel(model) {
            case .success:
                do {
                    return .success(try await defaultModelJob())
                } catch {
                    return .failure(Refusal(status: 500, message: error.localizedDescription))
                }
            case .failure(let refusal):
                return .failure(refusal)
            }
        case Self.titlesJobId:
            return .failure(Refusal(status: 400, message: "Titles & Suggestions always use Apple\u{2019}s on-device model here."))
        default:
            return .failure(Refusal(status: 404, message: "No model job \(jobId) on this device"))
        }
    }

    private func defaultModelJob() async throws -> ModelJob {
        let models = try await models()
        let names = providerNames()
        let options = models.map { option(for: $0, names: names) }
        let detail = String(localized: "The model a new session starts on.")
        // The saved default, or the catalog's own default when none is saved.
        guard let value = savedDefaultModel() ?? models.first(where: \.isDefault)?.id else {
            return ModelJob(
                id: Self.defaultModelJobId, title: String(localized: "Default Model"), detail: detail,
                kind: .single, value: .none, valueLabel: String(localized: "None"),
                options: options, writable: true
            )
        }
        let chosen = options.first { $0.value == value }
        return ModelJob(
            id: Self.defaultModelJobId,
            title: String(localized: "Default Model"),
            detail: detail,
            kind: .single,
            value: .one(value),
            valueLabel: chosen?.title ?? value,
            destination: chosen?.destination,
            options: options,
            writable: true,
            note: chosen == nil
                ? String(localized: "This model is not connected: connect its provider or choose another.")
                : nil
        )
    }

    private func titlesJob() -> ModelJob {
        ModelJob(
            id: Self.titlesJobId,
            title: String(localized: "Titles & Suggestions"),
            detail: String(localized: "Apple\u{2019}s on-device model names sessions and suggests what to type next; turn each on in Extensions."),
            kind: .info,
            value: .none,
            valueLabel: String(localized: "Apple on-device model"),
            destination: localDestination,
            options: [],
            writable: false,
            note: onDeviceModel().unavailableReason?.displayText
        )
    }

    /// A catalog model as a choice: its provider's name as the heading, and where it sends data.
    private func option(for model: ModelInfo, names: [String: String]) -> ModelJobOption {
        let destination: String? = model.destination.map {
            switch $0.kind {
            case .host: localDestination
            case .network, .cloud, .unknown: $0.name
            }
        }
        let group = names[model.provider]
            ?? (model.destination?.kind == .cloud ? model.destination?.name : nil)
            ?? model.provider
        return ModelJobOption(value: model.id, title: model.name, destination: destination, group: group)
    }
}
