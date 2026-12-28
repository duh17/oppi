import UIKit

extension QuickSessionModel {
    /// The model picker for Quick Session's launch, given the selected
    /// server's API client and model catalog. Its star saves Pi's or the
    /// selected Agent's default; its current model follows the model while it
    /// is up.
    func modelPickerScreen() -> RouterScreen {
        let current = displayedModelId
        let chatState = selectedChatState
        let connection = selectedServerConnection()
        let hostDisplayName = connection?.shownServerName
        let agentId = selectedAgentId
        let savesDefault = connection?.offersServerSettings ?? true
        return .liveController({ [weak self] in
            ModelPickerViewController(
                currentModel: current,
                chatState: chatState,
                apiClient: { [weak self] in self?.selectedServerConnection()?.apiClient },
                hostDisplayName: hostDisplayName,
                defaultAgentId: agentId,
                onSelect: { self?.selectModel($0) },
                onSetDefault: savesDefault ? { model in try await self?.saveModelAsDefault(model) } : nil,
                canEditModelList: connection?.keepsModelList ?? false
            )
        }, update: { $0.currentModel = current })
    }
}
