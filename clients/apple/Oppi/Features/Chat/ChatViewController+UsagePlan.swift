import UIKit

// The plan paying for this chat's model: a usage-limit error offers its usage page ("Manage usage"), as the
// plan's sign-in program asks. Which plans exist and which errors mean their limit are the server's
// `oauth.presentation`; the chat matches on neither provider nor code itself.

extension ChatViewController {
    /// The sign-in program of the plan paying for the session's model, once the server's plans are read.
    var usagePlan: ProviderSignInPresentation? {
        guard let model = session?.model, let provider = providerFromModel(model) else { return nil }
        return self.model.providerPlans?[provider]
    }

    /// Reads which providers this chat's server pays with a plan, once, when the chat first shows a coded error. A
    /// failed read is remembered until the chat is reopened, leaving error rows as they were.
    func loadProviderPlansIfNeeded() {
        guard model.providerPlans == nil, !model.providerPlansLoadFailed, model.providerPlansTask == nil,
              let api = apiClient else { return }
        model.providerPlansTask = Task { [weak self] in
            let statuses = try? await api.listProviderAuthStatus()
            guard let self else { return }
            self.model.providerPlansTask = nil
            guard !Task.isCancelled else { return }
            guard let statuses else {
                self.model.providerPlansLoadFailed = true
                return
            }
            self.model.providerPlans = Dictionary(
                statuses.compactMap { status in
                    guard status.credentialType == .oauth, let presentation = status.oauth?.presentation else { return nil }
                    return (status.id, presentation)
                },
                uniquingKeysWith: { first, _ in first }
            )
            self.setNeedsUpdateProperties()
        }
    }
}
