#if canImport(FoundationModels)
import Foundation
import FoundationModels

/// Apple's on-device `SystemLanguageModel.default` with greedy sampling. A fresh session per
/// request, so no request sees another's text. Never uses Private Cloud Compute or any server.
/// On iOS 27 and later a model that reasons is held to `.light`, the least the API offers (it has
/// no off level), as the server plugins turn thinking off; and a reply that used the whole token cap is
/// flagged. iOS 26 reports no token use, so there it is never flagged.
struct AppleFoundationModelsBackend: LocalAssistBackend {
    var availability: LocalAssistAvailability {
        Self.availability(SystemLanguageModel.default.availability)
    }

    static func availability(_ availability: SystemLanguageModel.Availability) -> LocalAssistAvailability {
        switch availability {
        case .available:
            .ready
        case .unavailable(.appleIntelligenceNotEnabled):
            .unavailable(.appleIntelligenceOff)
        case .unavailable(.modelNotReady):
            .unavailable(.modelDownloading)
        case .unavailable:
            .unavailable(.deviceNotSupported)
        }
    }

    func respond(to request: LocalAssistRequest) async throws -> LocalAssistReply {
        if case .unavailable(let reason) = availability {
            throw LocalAssistError.unavailable(reason)
        }
        let session = LanguageModelSession(model: .default, instructions: request.instructions)
        let options = GenerationOptions(
            samplingMode: .greedy,
            maximumResponseTokens: request.maximumResponseTokens
        )
        if #available(iOS 27.0, macOS 27.0, *) {
            let response = try await session.respond(
                to: request.prompt,
                options: options,
                contextOptions: ContextOptions(
                    reasoningLevel: SystemLanguageModel.default.capabilities.contains(.reasoning) ? .light : nil
                )
            )
            return LocalAssistReply(
                text: response.content,
                hitTokenLimit: response.usage.output.totalTokenCount >= request.maximumResponseTokens
            )
        }
        let response = try await session.respond(to: request.prompt, options: options)
        return LocalAssistReply(text: response.content)
    }
}
#endif
