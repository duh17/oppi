import UIKit

/// Quick Session feeds the chat's composer owner the way the chat does: its
/// draft and launch state, the Agent, model, and thinking pills (in the action
/// row unless the accessibility-size panel holds them), and the expanded
/// composer. It has no turn to stop and no Ask to answer.
extension QuickSessionViewController: ChatComposerSource {
    var composerContent: ComposerBarContent {
        let colors = colors
        return ComposerBarContent(
            text: model.text,
            textBeforeRecording: model.textBeforeRecording,
            pendingAttachments: model.pendingAttachments,
            pendingRepoPointers: model.pendingRepoPointers,
            isBusy: false,
            busyStreamingBehavior: model.busyStreamingBehavior,
            isSending: model.isCreating,
            pendingReviewCommentCount: 0,
            placeholderOverride: nil,
            allowsEmptySubmit: model.allowsEmptySubmit,
            sendProgressText: nil,
            isStopping: false,
            voiceInputManager: model.voiceInputManager,
            onLiveVoiceSelected: model.liveVoiceEntry,
            askRequest: nil,
            slashCommands: model.slashCommands,
            fileSuggestions: model.selectedChatState.fileSuggestions,
            appliesOuterPadding: true,
            alwaysShowActionRow: true,
            allowsExpansion: true,
            allowsAttachments: model.acceptsAttachments,
            attachmentButtonPlacement: .leading,
            actionRowMinimumHeight: 0,
            showsAccessoryRow: true,
            autocorrectionEnabled: true,
            inputAccessibilityIdentifier: "chat.input",
            sendAccessibilityIdentifier: "chat.send",
            actionRow: stacksActionControls ? ComposerActionRow() : composerActionRow(colors: colors),
            colors: colors,
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            // The owner replaces these with its own.
            suppressKeyboard: false,
            focusRequestID: 0,
            keyboardLanguage: nil,
            mediaImportEpoch: 0
        )
    }

    private func composerActionRow(colors: ComposerThemeColors) -> ComposerActionRow {
        let presentation = model.modelPresentation
        let wide = usesWideLayout
        let displayed = model.displayedModelId
        let catalogModel = ModelCatalogLookup.model(matching: displayed, in: model.selectedChatState.cachedModels)
        let toolbar = ComposerActionRow.sessionToolbar(
            modelTitle: shortModelName(model.effectiveModelId ?? presentation.pillText),
            modelProvider: presentation.pillProvider,
            modelID: displayed,
            modelProviderName: catalogModel?.providerName,
            thinkingLevel: model.effectiveThinkingLevel,
            thinkingTint: thinkingTint,
            supportedThinkingLevels: model.supportedThinkingLevels,
            colors: colors,
            chrome: wide ? .popUp : .toolbar,
            onModelTap: { [weak self] in self?.model.openModelPicker(from: $0) },
            onThinkingSelect: { [weak self] in self?.model.selectThinkingLevel($0) },
            onSaveThinkingAsDefault: nil
        )
        guard model.offersAgents else { return toolbar }
        let agent = model.selectedAgent
        let agentAction = ComposerAction.agent(
            agentName: agent?.name,
            icon: EntityIcon.image(
                agent.map { IconEntity.agent($0.icon) } ?? .pi,
                size: wide ? 18 : 16,
                assets: model.selectedServerIconAssetCache
            ),
            colors: colors,
            chrome: wide ? .popUp : .toolbar,
            rows: agentPickerRows,
            isLoading: model.isLoadingAgents,
            onSelect: { [weak self] in self?.model.selectAgent($0) }
        )
        // Regular width groups who runs the launch at the bottom right:
        // Agent, model, thinking. Compact keeps the Agent at the leading end.
        if wide { return ComposerActionRow(trailing: [agentAction] + toolbar.trailing) }
        return ComposerActionRow(leading: [agentAction], trailing: toolbar.trailing)
    }

    /// Pi's and every Agent's tile in the Agent list: one size, so the rows line up.
    private static let agentPickerIconSide: CGFloat = 28

    /// The action row's Agent list: Pi, then the server's saved Agents.
    private var agentPickerRows: [ComposerOptionRow] {
        let assets = model.selectedServerIconAssetCache
        var rows: [ComposerOptionRow] = [
            ComposerOptionRow(
                id: Self.piRowID,
                title: "Pi",
                subtitle: nil,
                icon: EntityIcon.image(.pi, size: Self.agentPickerIconSide),
                isSelected: model.selectedAgentId == nil,
                accessibilityIdentifier: "quickSession.agent.pi",
                accessibilityLabel: "Pi"
            ),
        ]
        for agent in model.availableAgents {
            rows.append(
                ComposerOptionRow(
                    id: agent.id,
                    title: agent.name,
                    subtitle: agent.description,
                    icon: EntityIcon.image(.agent(agent.icon), size: Self.agentPickerIconSide, assets: assets),
                    isSelected: model.selectedAgentId == agent.id,
                    accessibilityIdentifier: "quickSession.agent.\(agent.id)",
                    accessibilityLabel: agent.name
                )
            )
        }
        return rows
    }

    var composerDraftStore: ComposerDraftStore? { model.composerDraftStore }
    var composerMediaImportGate: ComposerMediaImportGate? { nil }

    // Every draft edit, dictation's transcript included, arrives here and saves.
    func composerSetText(_ text: String) { model.editText(text) }
    func composerSetTextBeforeRecording(_ value: String?) { model.textBeforeRecording = value }
    func composerSetPendingAttachments(_ value: [PendingAttachment]) { model.editAttachments(value) }
    func composerSetPendingRepoPointers(_ value: [PendingFileReference]) { model.editRepoPointers(value) }
    func composerSetBusyStreamingBehavior(_ value: StreamingBehavior) { model.busyStreamingBehavior = value }

    func composerSend() { model.handleSend() }
    func composerStop() {}
    func composerExpand() { model.showExpandedComposer = true }
    func composerSubmitAsk(
        _ request: AskRequest,
        answers: [String: AskAnswer],
        completion: @escaping AskResponseSubmission.Completion
    ) {
        completion(.completed)
    }
    func composerIgnoreAsk(_ request: AskRequest, completion: @escaping AskResponseSubmission.Completion) {
        completion(.completed)
    }
    func composerFileSuggestionQuery(_ query: String?) { model.updateFileSuggestions(query) }
    func composerPrepareVoiceInput(_ manager: VoiceInputManager) async throws {
        model.configureVoiceInputForSelectedServer(manager)
    }

    var isComposerExpanded: Bool { model.showExpandedComposer }
    func composerExpandedDidClose() { model.showExpandedComposer = false }

    func makeExpandedComposer() -> ExpandedComposerViewController {
        let model = model
        let configuration = ExpandedComposerConfiguration(
            voiceInputManager: model.voiceInputManager,
            onPrepareVoiceInput: { [weak model] in model?.configureVoiceInputForSelectedServer($0) },
            onLiveVoiceSelected: model.liveVoiceEntry,
            onSend: { [weak model] in model?.handleSend() },
            onModelTap: { [weak model] in model?.openModelPicker(from: $0) },
            onThinkingSelect: { [weak model] in model?.selectThinkingLevel($0) },
            onFileSuggestionQuery: { [weak model] in model?.updateFileSuggestions($0) },
            onTextChange: { [weak model] in model?.editText($0) },
            onTextBeforeRecordingChange: { [weak model] in model?.textBeforeRecording = $0 },
            onAttachmentsChange: { [weak model] in model?.editAttachments($0) },
            onRepoPointersChange: { [weak model] in model?.editRepoPointers($0) },
            composerDraftStore: model.composerDraftStore,
            offersAttach: model.acceptsAttachments
        )
        return ExpandedComposerViewController(configuration: configuration, live: expandedComposerLiveState)
    }

    /// Quick Session's draft, model, and thinking level for the open expanded composer.
    var expandedComposerLiveState: ExpandedComposerLiveState {
        let colors = colors
        let presentation = model.modelPresentation
        return ExpandedComposerLiveState(
            text: model.text,
            textBeforeRecording: model.textBeforeRecording,
            pendingAttachments: model.pendingAttachments,
            pendingRepoPointers: model.pendingRepoPointers,
            isBusy: false,
            busyStreamingBehavior: .followUp,
            slashCommands: model.slashCommands,
            fileSuggestions: model.selectedChatState.fileSuggestions,
            modelOverride: model.effectiveModelId ?? presentation.pillText,
            providerOverride: presentation.pillProvider,
            thinkingLevel: model.effectiveThinkingLevel,
            supportedThinkingLevels: model.supportedThinkingLevels,
            allowsEmptySubmit: model.allowsEmptySubmit,
            colors: colors,
            thinkingTint: thinkingTint
        )
    }
}
