#if DEBUG
import Foundation

/// The Models page's host for the settings sweep (`models`, `models-refused`): `GET /model-jobs`
/// in the shape of `protocol/model-jobs.json`, over a server with Anthropic, OpenRouter and a model
/// on its own Mac with the Voice jobs, and `PUT /model-jobs/{id}` answered as the server does, with the job as it then
/// reads. `models-refused` refuses every save with the server's reason, as a disconnected model is.
enum ModelJobsPreviewFixture {
    static func covers(_ page: String) -> Bool { page == "models" || page == "models-refused" }

    static let refusal = "Claude Haiku 5.5 is not connected on this server: connect Anthropic or choose another model."

    private static let sonnet = ModelJobOption(value: "anthropic/claude-sonnet-5-5", title: "Claude Sonnet 5.5", destination: "Anthropic", group: "Anthropic")
    private static let opus = ModelJobOption(value: "anthropic/claude-opus-5-5", title: "Claude Opus 5.5", destination: "Anthropic", group: "Anthropic")
    private static let haiku = ModelJobOption(value: "anthropic/claude-haiku-5-5", title: "Claude Haiku 5.5", destination: "Anthropic", group: "Anthropic")
    private static let gemini = ModelJobOption(value: "openrouter/google/gemini-3-flash", title: "Google: Gemini 3 Flash", destination: "OpenRouter → Google", group: "OpenRouter")
    private static let qwen = ModelJobOption(value: "omlx/qwen4-35b-a3b", title: "Qwen4 35B A3B", destination: "On this Mac", group: "oMLX")
    private static let chatModels = [opus, sonnet, haiku, gemini, qwen]
    private static let yuwp = ModelJobOption(value: "yuwp", title: "Yuwp", destination: "On this Mac", group: "Yuwp")
    private static let harper = ModelJobOption(value: "openrouter/microsoft/mai-voice-2.1-flash|en-US-Harper:MAI-Voice-2.1-Flash", title: "MAI-Voice-2.1-Flash: Harper", destination: "OpenRouter → Microsoft", group: "OpenRouter")

    private static let thinking = [
        ("off", "Off"), ("minimal", "Minimal"), ("low", "Low"), ("medium", "Medium"),
        ("high", "High"), ("xhigh", "Extra High"), ("max", "Max"),
    ].map { ModelJobOption(value: $0.0, title: $0.1) }

    /// The jobs as the last save left them.
    nonisolated(unsafe) private static var sections: [ModelJobSection] = initialSections

    private static let initialSections: [ModelJobSection] = [
        ModelJobSection(id: "sessions", title: "Sessions", jobs: [
            ModelJob(
                id: "defaultModel", title: "Default Model", detail: "The model a new session starts on.",
                kind: .single, value: .one(opus.value), valueLabel: opus.title, destination: opus.destination,
                options: chatModels, writable: true
            ),
            ModelJob(
                id: "defaultThinking", title: "Default Thinking",
                detail: "How hard a new session's model thinks; a model that cannot uses its closest level.",
                kind: .single, value: .one("medium"), valueLabel: "Medium", options: thinking, writable: true
            ),
            ModelJob(
                id: "pickerModels", title: "Shown in Picker",
                detail: "The models the session picker offers. None chosen offers every connected model, and a provider with none chosen offers all of its models.",
                kind: .multi, value: .many([opus.value, sonnet.value, qwen.value]), valueLabel: "3 models",
                options: chatModels, writable: true
            ),
        ]),
        ModelJobSection(id: "background", title: "Background", jobs: [
            ModelJob(
                id: "titlesAndSuggestions", title: "Titles & Suggestions",
                detail: "The model that names sessions and suggests what to type next.",
                kind: .single, value: .one(qwen.value), valueLabel: qwen.title, destination: qwen.destination,
                options: [ModelJobOption(value: "automatic", title: "Automatic", subtitle: "A small model of each session's own provider")] + chatModels,
                writable: true
            ),
        ]),
        ModelJobSection(id: "voice", title: "Voice", jobs: [
            ModelJob(
                id: "speechToText", title: "Speech to Text",
                detail: "Server dictation, and what OpenRouter Live Voice listens with.",
                kind: .single, value: .one(yuwp.value), valueLabel: yuwp.title, destination: yuwp.destination,
                options: [
                    yuwp,
                    ModelJobOption(value: "xai", title: "Grok STT", destination: "xAI", group: "xAI"),
                    ModelJobOption(value: "openrouter/openai/whisper-large-v3-turbo", title: "Whisper Large V3 Turbo", destination: "OpenRouter → OpenAI", group: "OpenRouter"),
                    ModelJobOption(value: "openrouter/openai/whisper-large-v3", title: "Whisper Large V3", destination: "OpenRouter → OpenAI", group: "OpenRouter"),
                ],
                writable: true
            ),
            ModelJob(
                id: "readAloud", title: "Read Aloud",
                detail: "The voice that reads replies, and speaks in Live Voice on Yuwp or OpenRouter.",
                kind: .single, value: .one(harper.value), valueLabel: harper.title, destination: harper.destination,
                options: ["Eve", "Ara", "Leo", "Rex", "Sal"].map {
                    ModelJobOption(value: "xai/\($0.lowercased())", title: $0, destination: "xAI", group: "xAI")
                } + [harper],
                writable: true
            ),
            ModelJob(
                id: "liveVoice", title: "Live Voice", detail: "How a Live Voice call hears you and speaks.",
                kind: .single, value: .one("yuwp"), valueLabel: "Yuwp",
                destination: "On this Mac · speaks via OpenRouter → Microsoft",
                options: [
                    ModelJobOption(value: "yuwp", title: "Yuwp", subtitle: "Listens with Yuwp; speaks with Read Aloud", destination: "On this Mac · speaks via OpenRouter → Microsoft"),
                    ModelJobOption(value: "grok-voice", title: "Grok Voice", subtitle: "xAI's realtime voice model", destination: "xAI"),
                    ModelJobOption(value: "openrouter", title: "OpenRouter", subtitle: "Uses Speech to Text and Read Aloud when they are on OpenRouter", destination: "OpenRouter"),
                ],
                writable: true
            ),
        ]),
        ModelJobSection(id: "agentTools", title: "Agent Tools", jobs: [
            ModelJob(
                id: "imageGeneration", title: "Image Generation",
                detail: "Image models agents can call. Each call names its model; there is no default.",
                kind: .info, value: .none, valueLabel: "2 models",
                options: [
                    ModelJobOption(value: "openai/gpt-image-2", title: "GPT Image 2", destination: "OpenAI", group: "OpenAI"),
                    ModelJobOption(value: "openrouter/google/gemini-3-pro-image", title: "Google: Gemini 3 Pro Image", destination: "OpenRouter → Google", group: "OpenRouter"),
                ],
                writable: false
            ),
            ModelJob(
                id: "classifier", title: "Classifier",
                detail: "Classifier models agents can call. Each call names its model; there is no default.",
                kind: .info, value: .none, valueLabel: "None available", options: [], writable: false
            ),
        ]),
    ]

    /// Routes for `page`: the jobs, and the refusal `models-refused` answers every save with.
    static func install(page: String, routes: inout [String: Data], statusCodes: inout [String: Int]) {
        sections = initialSections
        routes["/model-jobs"] = encode(ModelJobsResponse(sections: sections))
        if page == "models-refused" {
            for job in sections.flatMap(\.jobs) where job.writable {
                routes["PUT /model-jobs/\(job.id)"] = Data(#"{"error":"\#(refusal)"}"#.utf8)
                statusCodes["PUT /model-jobs/\(job.id)"] = 400
            }
        }
    }

    /// A save on `models`: the job with its new value, which the next read shows too.
    static func answer(method: String, path: String, body: Data) -> Data? {
        guard method == "PUT", path.hasPrefix("/model-jobs/"),
              let request = try? JSONDecoder().decode(PutModelJobRequest.self, from: body) else { return nil }
        let id = String(path.dropFirst("/model-jobs/".count))
        var saved: ModelJob?
        sections = sections.map { section in
            ModelJobSection(id: section.id, title: section.title, jobs: section.jobs.map { job in
                guard job.id == id else { return job }
                let chosen = job.options.filter { request.value.chosen.contains($0.value) }
                let label = switch request.value {
                case .many(let values): values.isEmpty ? "All models" : "\(values.count) models"
                default: chosen.first?.title ?? ""
                }
                let next = ModelJob(
                    id: job.id, title: job.title, detail: job.detail, kind: job.kind, value: request.value,
                    valueLabel: label, destination: job.kind == .single ? chosen.first?.destination : nil,
                    options: job.options, writable: job.writable
                )
                saved = next
                return next
            })
        }
        guard let saved else { return nil }
        SettingsSweepFixtureURLProtocol.routes["/model-jobs"] = encode(ModelJobsResponse(sections: sections))
        return encode(saved)
    }

    private static func encode(_ value: some Encodable) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }
}
#endif
