import Foundation

/// What the chat shows for a command the server refused with a code it names
/// (`command_result.code`): the app's own words and one action, never the runtime's text,
/// which is written for a terminal (Pi's names `/login` and paths on the host). A code this
/// build does not know has no notice, and the chat shows the server's text as before.
struct TurnRefusalNotice: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        /// Server Settings → Model Providers, for the chat's server.
        case modelProviders
    }

    let message: String
    let actionTitle: String
    let action: Action

    init?(code: String?) {
        switch code {
        case "model_provider_required":
            message = String(localized: "Connect a model provider to start chatting.")
            actionTitle = String(localized: "Model Providers")
            action = .modelProviders
        default:
            return nil
        }
    }
}
