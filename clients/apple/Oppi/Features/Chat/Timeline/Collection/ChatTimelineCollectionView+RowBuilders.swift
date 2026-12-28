import UIKit

// MARK: - Row Configuration Builders

extension ChatTimelineController {
    func assistantRowConfiguration(itemID: String, item: ChatItem) -> AssistantTimelineRowConfiguration? {
        guard var rowConfiguration = assistantBaseRowConfiguration(itemID: itemID, item: item) else {
            return nil
        }
        let preparationRequest = makeTimelinePreparationRequest(
            itemID: itemID,
            text: rowConfiguration.renderedMarkdownSource,
            isStreaming: rowConfiguration.isStreaming,
            rowConfiguration: rowConfiguration
        )
        _ = preparationRunway.request(preparationRequest, demand: .visible)
        rowConfiguration.preparedBlocks = preparationRunway.preparedBlocks(
            for: preparationRequest
        )
        rowConfiguration.preparationRevision = preparationRunway.presentationRevision(
            for: preparationRequest
        )
        rowConfiguration.imagePreparationContext = preparationRunway.imagePreparationContext(
            for: preparationRequest
        )
        if !rowConfiguration.isStreaming {
            rowConfiguration.speech = assistantSpeech(itemID: itemID, text: rowConfiguration.text)
        }
        rowConfiguration.markdownWidth = assistantMarkdownWidth()
        return rowConfiguration
    }

    /// Read-aloud control for a finished assistant message. Nil when the server
    /// does not offer read aloud, except on the reply whose read just failed: a failure
    /// reloads capabilities, which can take the speaker away, and that reply keeps its
    /// reason (without the speaker) until the next attempt or until it leaves the screen.
    /// Playback state comes from the shared audio player; its state notifications
    /// reconfigure this row.
    private func assistantSpeech(itemID: String, text: String) -> AssistantMessageSpeech? {
        guard let audioPlayer else { return nil }
        let playbackID = AudioPlayerService.speechPlaybackItemID(forMessageID: itemID)
        let failure = audioPlayer.playbackFailure.flatMap { $0.itemID == playbackID ? $0.reason : nil }
        guard readAloudAvailable, let read = sessionContent?.speechReader() else {
            return failure.map { AssistantMessageSpeech(state: .idle, failure: $0, toggle: nil) }
        }
        let state: AssistantMessageSpeech.State = if audioPlayer.playingItemID == playbackID {
            .playing
        } else if audioPlayer.loadingItemID == playbackID {
            .loading
        } else {
            .idle
        }
        return AssistantMessageSpeech(state: state, failure: failure) { [weak audioPlayer] in
            audioPlayer?.toggleSpeech(messageID: itemID) { try await read(text) }
        }
    }

    /// Width every row is laid out at: the layout's row column. Rows hand
    /// it to blocks whose height depends on width (diagrams) before a new
    /// cell has bounds. Nil before the timeline has a width.
    func timelineRowWidth() -> CGFloat? {
        guard let collectionView, collectionView.bounds.width > 1 else { return nil }
        let width = ChatTimelineCachedHeightLayout.rowColumn(boundsWidth: collectionView.bounds.width).width
        return width > 0 ? width : nil
    }

    /// Width an assistant row lays its markdown out at: the row column
    /// inside the bubble's margins and padding. Nil before the timeline has
    /// a width.
    func assistantMarkdownWidth() -> CGFloat? {
        guard let rowWidth = timelineRowWidth() else { return nil }
        let card = chromeStyle.assistantBubble
        let width = rowWidth
            - card.margins.leading - card.margins.trailing
            - card.padding.leading - card.padding.trailing
        return width > 0 ? width : nil
    }

    func assistantBaseRowConfiguration(itemID: String, item: ChatItem) -> AssistantTimelineRowConfiguration? {
        guard case .assistantMessage(_, let text, _) = item else { return nil }

        let isStreaming = isAssistantStreamingPresentationActive
            && itemID == streamingAssistantID

        // Unified native markdown renderer — handles all content (plain
        // text, rich markdown, code blocks, tables) via
        // AssistantMarkdownContentView.
        return AssistantTimelineRowConfiguration(
            text: text,
            isStreaming: isStreaming,
            canFork: false,
            onFork: nil,
            itemID: itemID,
            interactionContext: interactionContext,
            resourceAccess: markdownResourceAccess(includesInlineMedia: true),
            resourcePressure: resourcePressure,
            chromeStyle: chromeStyle
        )
    }

    /// Tool-output capabilities for this timeline's session, resolved when asked. Nil while
    /// the content owner has no API client or the timeline has no route scope. Requests are
    /// built by the content adapter; the timeline only decides when to use them.
    var toolOutputAccess: SessionToolOutputAccess? {
        sessionContent?.toolOutputAccess(sessionId: sessionId, routeScope: routeScope)
    }

    /// The Markdown resource access for this timeline's own source. Identity is always the
    /// timeline's bound scope; providers come from the content adapter, which owns routing,
    /// readiness, and origin policy. Rows never build those closures.
    private func markdownResourceAccess(includesInlineMedia: Bool) -> MarkdownResourceAccess {
        guard let sessionContent else {
            return MarkdownResourceAccess(
                identity: MarkdownResourceAccess.Identity(
                    serverID: serverId,
                    workspaceID: workspaceId,
                    sessionID: sessionId
                )
            )
        }
        return sessionContent.markdownResourceAccess(
            serverID: serverId,
            workspaceID: workspaceId,
            sessionID: sessionId,
            audioPlayer: audioPlayer,
            includesInlineMedia: includesInlineMedia
        )
    }

    /// Stored-attachment and session-file media for this timeline's tool rows, bound to
    /// the timeline's session, workspace, and route scope. Unavailable without a content
    /// adapter.
    private func sessionMediaAccess() -> SessionMediaAccess {
        guard let sessionContent else { return .unavailable }
        return SessionMediaAccess(
            // Stored tool attachments belong to the session, not its workspace path.
            // Keep their fetchers available while workspace metadata is still resolving.
            fetchAttachment: { [sessionId] attachmentId in
                try await sessionContent.fetchSessionAttachment(sessionId: sessionId, attachmentId: attachmentId)
            },
            makeAttachmentMediaSource: { [sessionId] attachmentId, mimeType, sourceFileExtension in
                try await sessionContent.makeSessionAttachmentMediaSource(
                    sessionId: sessionId,
                    attachmentId: attachmentId,
                    contentTypeHint: mimeType,
                    sourceFileExtension: sourceFileExtension
                )
            },
            // Session-file rows can be created from cached trace data before the API client or
            // session workspace metadata is ready. Resolve both when the row actually fetches.
            fetchSessionFile: { [sessionId, workspaceId] path in
                try await sessionContent.fetchSessionFileData(
                    workspaceId: workspaceId,
                    sessionId: sessionId,
                    path: path
                )
            },
            makeSessionFileMediaSource: { [sessionId, workspaceId] path in
                let pathExtension = (path as NSString).pathExtension
                return try await sessionContent.makeSessionFileMediaSource(
                    workspaceId: workspaceId,
                    sessionId: sessionId,
                    path: path,
                    contentTypeHint: MediaMimeType.videoMimeType(forPathExtension: pathExtension),
                    sourceFileExtension: pathExtension
                )
            }
        )
    }

    func userRowConfiguration(itemID: String, item: ChatItem) -> UserTimelineRowConfiguration? {
        let text: String
        let images: [ImageAttachment]
        let context: [PromptContextItem]
        let agentMessage: AgentMessageCard?
        switch item {
        case .userMessage(_, let userText, let userImages, _, let userContext):
            (text, images, context, agentMessage) = (userText, userImages, userContext, nil)
        case .agentMessage(_, let agentText, let agentOrigin, _):
            (text, images, context, agentMessage) = (
                agentText,
                [],
                [],
                agentMessageCard(itemID: itemID, origin: agentOrigin, text: agentText)
            )
        default:
            return nil
        }

        // Fork/branch actions now live in Session Timeline sheet so review-comment
        // selection in row bubbles is never blocked by context-menu competition.
        // Keep row-level copy + review-comment selection only.
        let canFork = false
        let forkAction: (() -> Void)? = nil

        // Unified native user row — handles both text-only and image messages.
        // A committed message's images are stored session attachments: fetch their bytes by
        // id, keeping the fetcher available even while workspace metadata is still resolving.
        let attachmentFetcher: ((String, String?) async throws -> Data)? = sessionContent.map { content in
            { [sessionId] attachmentId, ownerSessionId in
                // A reference names the session that stores its bytes (a conversation can be
                // bound to more than one); without it, this timeline's session is the owner.
                try await content.fetchSessionAttachment(
                    sessionId: ownerSessionId ?? sessionId,
                    attachmentId: attachmentId
                )
            }
        }
        return UserTimelineRowConfiguration(
            text: text,
            images: images,
            fetchWorkspaceFileData: sessionContent?.sessionFileReader(
                workspaceId: workspaceId,
                sessionId: sessionId
            ),
            fetchSessionAttachment: attachmentFetcher,
            onOpenPathPill: { [weak self] pill, sourceView, placement in
                self?.openUserMessagePathPill(pill, from: sourceView, placement: placement)
            },
            context: context,
            onOpenContextItem: { [weak self] item, sourceView in
                self?.openContextItem(item, from: sourceView)
            },
            canFork: canFork,
            onFork: forkAction,
            itemID: itemID,
            interactionContext: interactionContext,
            increasedContrast: speakerIncreasedContrast,
            differentiateWithoutColor: speakerDifferentiateWithoutColor,
            chromeStyle: chromeStyle,
            iconAssetCache: iconAssetCache,
            agentMessage: agentMessage,
            askRecap: askAnswerRecap(itemID: itemID),
            origin: MarkdownResourceAccess.Identity(serverID: serverId, workspaceID: workspaceId, sessionID: sessionId)
        )
    }

    /// An answered ask in the chat style, folded to what was answered: its pairs, read
    /// from the interactive call's result, and the fold state. Nil in Full and for every
    /// other user row. The bubble's tap and the footer both toggle through selection.
    func askAnswerRecap(itemID: String) -> AskAnswerRecap? {
        guard chromeStyle == .conversation,
              let callID = TimelineReducer.askAnswerToolCallID(itemID: itemID) else { return nil }
        let pairs = ToolCallFormatting.askAnswerPairs(details: toolDetailsStore?.details(for: callID))
        guard !pairs.isEmpty else { return nil }
        return AskAnswerRecap(
            pairs: pairs,
            isExpanded: reducer?.expandedItemIDs.contains(itemID) == true,
            onToggle: { [weak self] in
                guard let self, let collectionView = self.collectionView,
                      let index = self.currentIDs.firstIndex(of: itemID) else { return }
                self.collectionView(collectionView, didSelectItemAt: IndexPath(item: index, section: 0))
            }
        )
    }

    /// The sender, fold state, and folded preview of an agent message. The sender's
    /// saved Agent (its emoji, symbol, or Genmoji icon) comes from the session store
    /// through `senderLaunch`, exactly as an assistant row reads its own; the preview
    /// is read and measured here, at the row's width, so the row and the fold agree
    /// before the cell is sized, and both actions resolve the row by item ID when
    /// they run. Reading stops at the card's own cap, so a long report never costs
    /// its whole text per configure.
    private func agentMessageCard(itemID: String, origin: MessageOrigin, text: String) -> AgentMessageCard {
        let preview = AgentMessageCard.preview(forMarkdown: text)
        // A view's or plugin's `sessionId` is this chat itself, so it has no sender link to another session.
        let openSender: (() -> Void)? = origin.isView
            ? nil
            : onOpenSession.map { open in
                { open(origin.sessionId) }
            }
        return AgentMessageCard(
            origin: origin,
            preview: preview.text,
            isExpanded: reducer?.expandedItemIDs.contains(itemID) == true,
            // In the chat style an open card always folds back to its line.
            canExpand: chromeStyle == .conversation || preview.isTruncated || AgentMessageCard.canExpand(
                preview: preview.text,
                width: agentMessageBodyWidth(),
                font: AppFont.messageBody
            ),
            onToggleExpand: { [weak self] in
                guard let self, let collectionView = self.collectionView,
                      let index = self.currentIDs.firstIndex(of: itemID) else { return }
                self.collectionView(
                    collectionView,
                    didSelectItemAt: IndexPath(item: index, section: 0)
                )
            },
            onOpenSender: openSender,
            sender: origin.isView ? nil : senderLaunch?(origin.sessionId)
        )
    }

    /// An agent message in the chat style while it is closed: one `ChatFoldLine` of its
    /// sender, then the plugin it is from or how the sender's run ended, and the message's first line
    /// ("Review \u{00B7} Done \u{00B7} Verdict: correct. \u{203A}"). A tap opens the card in
    /// place, whose sender name still opens the sender's chat. Nil in Full and once open.
    func agentMessageLine(itemID: String, item: ChatItem) -> QuietCardTimelineRowConfiguration? {
        guard chromeStyle == .conversation,
              case .agentMessage(_, let text, let origin, _) = item,
              reducer?.expandedItemIDs.contains(itemID) != true else { return nil }
        let firstLine = AgentMessageCard.preview(forMarkdown: text).text
            .split(separator: "\n", maxSplits: 1).first.map(String.init)
        let status = [origin.sourceTitle, origin.outcomeTitle, firstLine]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " \u{00B7} ")
        return QuietCardTimelineRowConfiguration(
            itemID: itemID,
            title: origin.senderName,
            status: status.isEmpty ? nil : status,
            accent: origin.outcomeAccent,
            onOpen: { [weak self] in
                guard let self, let collectionView = self.collectionView,
                      let index = self.currentIDs.firstIndex(of: itemID) else { return }
                self.toggleMessageFold(itemID: itemID, indexPath: IndexPath(item: index, section: 0), in: collectionView)
            }
        )
    }

    /// Width the folded preview is measured at: the row column inside the card's
    /// padding. The card spans the row in every style, so the conversation cap
    /// does not apply.
    private func agentMessageBodyWidth() -> CGFloat {
        let rowWidth = timelineRowWidth() ?? 375
        let padding = chromeStyle.userBubble.padding
        return max(1, rowWidth - padding.leading - padding.trailing)
    }

    /// Maps a pill tap to a typed destination request. Building and presenting the destination
    /// belongs to chat composition (`openDestination`); the timeline supplies source identity,
    /// review-comment scope, and the view/presenter it was tapped from.
    func openUserMessagePathPill(_ pill: UserMessagePathPill, from sourceView: UIView, placement: PaneOpenPlacement = .here) {
        guard let destination = pill.timelineDestination,
              let workspaceId, !workspaceId.isEmpty,
              let presenter = sourceView.nearestViewController,
              let openDestination else {
            return
        }

        let target: ChatTimelineDestination
        switch destination {
        case .commitDetail:
            target = .commitDetail(sha: pill.path)
        case .workspaceFileBrowser:
            target = .workspaceFile(pill)
        }
        openDestination(
            ChatTimelineDestinationRequest(
                destination: target,
                serverId: serverId,
                workspaceId: workspaceId,
                sessionId: sessionId,
                reviewCommentSelectionScope: interactionContext.reviewCommentSelectionRouter
                    .map(ReviewCommentSelectionScope.activeSession),
                sourceView: sourceView,
                presenter: presenter,
                placement: placement
            )
        )
    }

    /// A context card opens its place as the same link would from an assistant answer: a
    /// `[[path#L12-L14]]` file reference beside the chat, or a web page.
    func openContextItem(_ item: PromptContextItem, from sourceView: UIView) {
        guard let request = item.openRequest(serverID: serverId, workspaceID: workspaceId, sessionID: sessionId) else {
            return
        }
        AppRootEnvironment.near(sourceView)?.opener.follow(request)
    }

    func thinkingRowConfiguration(itemID: String, item: ChatItem) -> ThinkingTimelineRowConfiguration? {
        guard case .thinking(_, let preview, _, let isDone) = item else { return nil }

        let maxBubbleHeight = ThinkingRowHeightPolicy.defaultMaxBubbleHeight

        var configuration = ThinkingTimelineRowConfiguration(
            isDone: isDone,
            previewText: preview,
            maxBubbleHeight: maxBubbleHeight,
            itemID: itemID,
            sourceLabel: currentExtensionHiddenThinkingLabel,
            interactionContext: interactionContext
        )
        configuration.openFullScreen = onOpenChatReader
        configuration.isLive = liveRowIDs.contains(itemID)
        configuration.traceOwner = readerTraces
        return configuration
    }

    func audioRowConfiguration(item: ChatItem) -> AudioClipTimelineRowConfiguration? {
        guard case .audioClip(let id, let title, let fileURL, _) = item,
              let audioPlayer else {
            return nil
        }

        return AudioClipTimelineRowConfiguration(
            id: id,
            title: title,
            fileURL: fileURL,
            audioPlayer: audioPlayer
        )
    }

    func systemEventRowConfiguration(itemID: String, item: ChatItem) -> (any UIContentConfiguration)? {
        if case .customEvent(_, let message, let presentation) = item {
            if let answers = presentation.answers {
                return AnsweredQuestionTimelineRowConfiguration(
                    title: presentation.title,
                    status: presentation.status,
                    answers: answers,
                    message: message,
                    resourceAccess: markdownResourceAccess(includesInlineMedia: true)
                )
            }
            if let line = quietCardLine(itemID: itemID, presentation: presentation) { return line }
            // The collection cell has 16pt side insets and the card has 12pt
            // inner padding on each side; measure the preview at its actual width.
            let bodyWidth = max(1, (collectionView?.bounds.width ?? 375) - 56)
            var card = CustomTimelineRowConfiguration(
                message: message,
                presentation: presentation,
                isExpanded: reducer?.expandedItemIDs.contains(itemID) == true,
                bodyWidth: bodyWidth,
                openFullScreen: onOpenChatReader,
                onToggleExpand: { [weak self] in
                    guard let self, let collectionView = self.collectionView,
                          let index = self.currentIDs.firstIndex(of: itemID) else { return }
                    self.collectionView(
                        collectionView,
                        didSelectItemAt: IndexPath(item: index, section: 0)
                    )
                }
            )
            // An open card in the chat style closes back to its line; one with a thing in it has none.
            card.foldsToLine = chromeStyle == .conversation && presentation.thing == nil
            card.fetchStill = sessionContent.map { content in
                { [sessionId] in try await content.fetchSessionAttachment(sessionId: sessionId, attachmentId: $0) }
            }
            card.sessionId = sessionId
            card.itemID = itemID
            card.onAction = cardActionHandler(itemID: itemID)
            return card
        }

        if case .cacheMiss(_, let message) = item {
            return SystemTimelineRowConfiguration(message: message, style: .warning)
        }

        if case .notice(_, let message) = item {
            return SystemTimelineRowConfiguration(message: message, style: .warning)
        }

        guard case .systemEvent(_, let message) = item else { return nil }

        if let compaction = Self.compactionPresentation(from: message) {
            let isExpanded = reducer?.expandedItemIDs.contains(itemID) == true
            // In the chat style a finished compaction is a line until opened; open, it is
            // the row Full draws, whose toggle closes it back to the line.
            if chromeStyle == .conversation, compaction.phase == .completed, !isExpanded {
                return QuietCardTimelineRowConfiguration(
                    itemID: itemID,
                    title: String(localized: "Context compacted"),
                    // No size: a count before alone reads as the context's size now, and the
                    // conversation stream's compaction entry carries no size after.
                    status: nil,
                    accent: nil,
                    onOpen: compaction.canExpand ? { [weak self] in
                        self?.toggleCompactionExpansion(itemID: itemID)
                    } : nil
                )
            }
            let onToggleExpand: (() -> Void)?
            if compaction.canExpand {
                onToggleExpand = { [weak self] in
                    self?.toggleCompactionExpansion(itemID: itemID)
                }
            } else {
                onToggleExpand = nil
            }

            var configuration = CompactionTimelineRowConfiguration(
                presentation: compaction,
                isExpanded: isExpanded,
                onToggleExpand: onToggleExpand,
                interactionContext: interactionContext,
                itemID: itemID,
                resourcePressure: resourcePressure
            )
            configuration.rowWidth = timelineRowWidth()
            return configuration
        }

        return SystemTimelineRowConfiguration(message: message)
    }

    /// An error row; a usage-limit error of the plan that pays for the session's model offers its usage page.
    func errorRowConfiguration(itemID: String, item: ChatItem) -> ErrorTimelineRowConfiguration? {
        guard case .error(_, let message) = item else { return nil }
        let errorCode = reducer?.errorCode(for: itemID)
        guard let usagePlan else {
            // The plans are read once a chat shows a coded error; the row redraws when they arrive.
            if errorCode != nil {
                onErrorRowShown?()
            }
            return ErrorTimelineRowConfiguration(message: message)
        }
        return ErrorTimelineRowConfiguration(
            message: message,
            manageUsageURL: usagePlan.manageUsageURL(forError: message, code: errorCode)
        )
    }

    func toolRowConfiguration(itemID: String, item: ChatItem) -> (any UIContentConfiguration)? {
        let built = makeToolRowConfiguration(itemID: itemID, item: item)
        guard var tool = built as? ToolTimelineRowConfiguration else { return built }
        // A reader opened on this row follows the timeline's trace, not the cell.
        tool.traceOwner = readerTraces
        return tool
    }

    private func makeToolRowConfiguration(
        itemID: String,
        item: ChatItem
    ) -> (any UIContentConfiguration)? {
        if case .customEvent(_, _, let card) = item, let output = card.terminalOutput {
            if let line = quietCardLine(itemID: itemID, presentation: card) { return line }
            let expanded = reducer?.expandedItemIDs.contains(itemID) == true
            let inspection = ToolContentDescriptorBuilder.inspect(
                tool: "", isError: card.accent == "error", isDone: true,
                context: .init(
                    args: output.command.map { ["command": .string($0)] },
                    fullOutput: expanded ? toolOutputStore?.fullOutput(for: itemID) ?? "" : "",
                    isLoadingOutput: toolOutputLoader.isLoading(itemID),
                    inputPresentation: .init(fields: ["command": .init(role: "command", language: "shell")]),
                    display: .init(title: card.title, verbatim: true),
                    outputPresentation: .init(kind: "terminal")
                ), includeOutput: expanded
            )
            if !expanded {
                return makeCollapsedToolRowConfiguration(itemID: itemID, tool: "", argsSummary: "",
                    outputPreview: "", isError: card.accent == "error", isDone: true,
                    details: nil, inspection: inspection, card: card)
            }
            var configuration = makeFullToolRowConfiguration(itemID: itemID, tool: "", argsSummary: "",
                outputPreview: "", isError: card.accent == "error", isDone: true,
                details: nil, inspection: inspection, card: card)
            configuration.inspectionSupplement = ([card.body == output.command ? nil : card.body]
                + (card.fields ?? []).map { "\($0.label): \($0.value)" }).compactMap { $0 }.joined(separator: "\n")
            return configuration
        }
        guard case .toolCall(_, let tool, let argsSummary, let outputPreview, _, let isError, let isDone) = item else {
            return nil
        }

        let details = toolDetailsStore?.details(for: itemID)
        let isExpanded = reducer?.expandedItemIDs.contains(itemID) == true
        let previewFetch = previewFetch(itemID: itemID, isDone: isDone, isExpanded: isExpanded)
        let outputBytes = toolOutputStore?.outputByteCount(for: itemID) ?? 0
        let inspectContext = ToolContentDescriptorBuilder.Context(
            args: toolArgsStore?.args(for: itemID), details: details,
            fullOutput: toolOutputStore?.fullOutput(for: itemID) ?? "",
            isLoadingOutput: toolOutputLoader.isLoading(itemID), inputPresentation: toolArgsStore?.inputPresentation(for: itemID),
            nestedCalls: toolDetailsStore?.nestedCalls(for: itemID),
            previewOnly: toolOutputStore?.hasCompleteOutput(for: itemID) != true,
            totalBytes: outputBytes > 0 ? outputBytes : nil, display: toolArgsStore?.display(for: itemID),
            outputPresentation: toolArgsStore?.outputPresentation(for: itemID), outputAvailability: toolArgsStore?.outputAvailability(for: itemID),
            previewFetch: isExpanded ? previewFetch : nil, terminalResolved: false)
        let resolved = ToolPresentationBuilder.resolveInspection(
            tool: tool, argsSummary: argsSummary, outputPreview: outputPreview,
            isError: isError, isDone: isDone, isExpanded: isExpanded, context: inspectContext
        )
        let inspection = resolved.inspection
        let hasCanonicalAudioDetails = inspection.audioOutput

        // One inspection serves chrome, native media and the inspector. Reading
        // stored output shares its String; collapsed generic documents stay lazy.
        // Branch before media adapters and fetcher closures.
        // Voice-while-collapsed stays full when serialized audio details exist.
        if !isExpanded && !hasCanonicalAudioDetails {
            return makeCollapsedToolRowConfiguration(
                itemID: itemID,
                tool: tool,
                argsSummary: argsSummary,
                outputPreview: outputPreview,
                isError: isError,
                isDone: isDone,
                details: details,
                inspection: inspection
            )
        }

        return makeFullToolRowConfiguration(
            itemID: itemID,
            tool: tool,
            argsSummary: argsSummary,
            outputPreview: outputPreview,
            isError: isError,
            isDone: isDone,
            details: details,
            inspection: inspection,
            notebook: resolved.notebook,
            previewFetch: previewFetch
        )
    }

    /// Nil unless a finished row holds only a preview of output it has no sidecar for.
    private func previewFetch(itemID: String, isDone: Bool, isExpanded: Bool) -> ToolCallDocumentBuilder.PreviewFetch? {
        guard isDone,
              toolArgsStore?.outputAvailability(for: itemID)?.hasSidecar != true,
              toolOutputStore?.hasPreviewOnlyOutput(for: itemID) == true else { return nil }
        guard hasToolOutputFetchCapability else { return .unavailable }
        // Expanding (or resuming) fetches the whole text; a collapsed row fetches only on retry.
        let settled = toolOutputLoader.hasSettledWithoutCompleteOutput(itemID)
        if toolOutputLoader.isLoading(itemID) || (isExpanded && !settled) { return .loading }
        return settled ? .failed : .unavailable
    }

    private func makeCollapsedToolRowConfiguration(
        itemID: String,
        tool: String,
        argsSummary: String,
        outputPreview: String,
        isError: Bool,
        isDone: Bool,
        details: JSONValue?,
        inspection: ToolInspection,
        card: TraceEventPresentation? = nil
    ) -> CollapsedToolTimelineRowConfiguration {
        var context = ToolPresentationBuilder.Context(
            args: toolArgsStore?.args(for: itemID),
            details: details,
            expandedItemIDs: [],
            fullOutput: "",
            isLoadingOutput: false,
            callSegments: card.map {
                [
                    StyledSegment(text: $0.title, style: .accent),
                    StyledSegment(text: " " + ($0.output?.command ?? ""), style: .dim),
                ]
            }
                ?? toolSegmentStore?.callSegments(for: itemID),
            resultSegments: card.flatMap { $0.status.map { [StyledSegment(text: $0, style: .muted)] } }
                ?? toolSegmentStore?.resultSegments(for: itemID),
            startedAt: reducer?.toolStartTime(for: itemID),
            elapsedSeconds: reducer?.toolElapsed(for: itemID)
        )
        context.inspection = inspection
        context.display = inspection.display
        let chrome = ToolPresentationBuilder.build(
            itemID: itemID,
            tool: tool,
            argsSummary: argsSummary,
            outputPreview: outputPreview,
            isError: isError,
            isDone: isDone,
            isInterrupted: reducer?.isToolInterrupted(itemID) == true,
            context: context
        )
        return CollapsedToolTimelineRowConfiguration(chrome: chrome)
    }

    /// A custom event in the chat style while it is closed: one line of its title,
    /// status, and accent (`QuietCardTimelineRowContent`). A tap opens the row Full
    /// draws: a terminal event's output, or the card. Nil in Full and once open.
    private func quietCardLine(
        itemID: String,
        presentation: TraceEventPresentation
    ) -> QuietCardTimelineRowConfiguration? {
        guard chromeStyle == .conversation, presentation.thing == nil,
              reducer?.expandedItemIDs.contains(itemID) != true else { return nil }
        let open: () -> Void = { [weak self] in
            guard let self, let collectionView = self.collectionView else { return }
            if presentation.terminalOutput != nil {
                self.activateToolHeader(itemID: itemID, in: collectionView)
            } else {
                self.toggleCustomCard(itemID: itemID, in: collectionView)
            }
        }
        return QuietCardTimelineRowConfiguration(
            itemID: itemID,
            title: presentation.title,
            // A card's status is one word, shown lower case in the line's text.
            status: presentation.status?.lowercased(),
            accent: presentation.accent,
            onOpen: Self.cardHasDetails(presentation) ? open : nil,
            actions: presentation.runnableActions,
            onAction: cardActionHandler(itemID: itemID)
        )
    }

    /// Runs a card's action through the chat, which knows what each kind opens.
    private func cardActionHandler(itemID: String) -> ((TraceEventPresentation.Action, UIView) -> Void)? {
        guard let onCardAction else { return nil }
        return { action, source in onCardAction(itemID, action, source) }
    }

    /// Whether opening an event shows more than its line: its output, subtitle,
    /// body, or fields.
    static func cardHasDetails(_ card: TraceEventPresentation) -> Bool {
        let hasText = { (text: String?) in
            text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return card.terminalOutput != nil || hasText(card.subtitle) || hasText(card.body)
            || card.fields?.contains { hasText($0.value) } == true
    }

    private func makeFullToolRowConfiguration(
        itemID: String,
        tool: String,
        argsSummary: String,
        outputPreview: String,
        isError: Bool,
        isDone: Bool,
        details: JSONValue?,
        inspection: ToolInspection,
        notebook: NotebookCellPlan? = nil,
        previewFetch: ToolCallDocumentBuilder.PreviewFetch? = nil,
        card: TraceEventPresentation? = nil
    ) -> ToolTimelineRowConfiguration {
        var context = ToolPresentationBuilder.Context(
            args: toolArgsStore?.args(for: itemID),
            details: details,
            expandedItemIDs: reducer?.expandedItemIDs ?? [],
            fullOutput: toolOutputStore?.fullOutput(for: itemID) ?? "",
            isLoadingOutput: toolOutputLoader.isLoading(itemID),
            callSegments: card.map {
                [
                    StyledSegment(text: $0.title, style: .accent),
                    StyledSegment(text: " " + ($0.output?.command ?? ""), style: .dim),
                ]
            }
                ?? toolSegmentStore?.callSegments(for: itemID),
            resultSegments: card.flatMap { $0.status.map { [StyledSegment(text: $0, style: .muted)] } }
                ?? toolSegmentStore?.resultSegments(for: itemID),
            startedAt: reducer?.toolStartTime(for: itemID),
            elapsedSeconds: reducer?.toolElapsed(for: itemID)
        )

        let isWritingArguments = !isDone && toolArgsStore?.isStreaming(itemID) == true
        context.inspection = inspection
        context.notebook = notebook
        context.notebook?.isWritingInput = isWritingArguments
        context.display = inspection.display
        context.outputAvailability = inspection.availability
        let interactionCtx = self.interactionContext
        var configuration = ToolPresentationBuilder.build(
            itemID: itemID,
            tool: tool,
            argsSummary: argsSummary,
            outputPreview: outputPreview,
            isError: isError,
            isDone: isDone,
            isInterrupted: reducer?.isToolInterrupted(itemID) == true,
            context: context
        )
        configuration.isWritingArguments = isWritingArguments
        configuration.resourcePressure = resourcePressure
        configuration.rowWidth = timelineRowWidth()
        if let intent = configuration.currentFileOpenIntent,
           let onOpenCurrentFile {
            configuration.openCurrentFile = { placement in
                onOpenCurrentFile(intent.path, placement)
            }
        }
        if let onOpenChatReader {
            // Whatever the row opens is named and drawn as the row is; the wrench as for any tool without an icon.
            let name = inspection.title, glyph = configuration.glyph ?? .symbol("")
            configuration.openFullScreen = {
                onOpenChatReader($0.opened(from: ChatReaderSource(name: name, picture: .chatIcon(glyph))))
            }
        }
        // Tool Markdown hosts file reads only; inline media stays unavailable there.
        configuration.resourceAccess = markdownResourceAccess(includesInlineMedia: false)
        if let sessionContent {
            let serverID = serverId
            let workspaceID = workspaceId
            let sessionID = sessionId
            configuration.makeHTMLPageContext = { filePath in
                sessionContent.htmlPageContext(
                    for: filePath,
                    serverID: serverID,
                    workspaceID: workspaceID,
                    sessionID: sessionID
                )
            }
        }
        if case .markdown(_, let filePath) = configuration.expandedContent {
            let trimmed = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                configuration.sourceFilePath = trimmed
            }
        }
        let hasSidecar = context.outputAvailability?.hasSidecar == true
        if let access = toolOutputAccess {
            if hasSidecar {
                configuration.toolOutputSidecarSource = access.sidecarSource(toolCallId: itemID)
            }
            configuration.fetchCompleteToolOutput = access.completeOutputFetch(
                availability: context.outputAvailability,
                toolCallId: itemID,
                store: toolOutputStore
            )
        }
        if let previewFetch {
            configuration.previewOutputNote = ToolCallDocumentBuilder.previewNote(
                output: inspection.raw, previewOnly: true, totalBytes: inspection.totalBytes, fetch: previewFetch
            )
            // The row holds a preview while expanding or resuming fetches the whole text:
            // the reader (and its find) opens on the whole text once it lands.
            configuration.awaitsCompleteOutput = previewFetch == .loading && configuration.isExpanded
            if previewFetch == .failed {
                configuration.retryToolOutputFetch = { [weak self] in self?.retryToolOutputFetch(itemID: itemID) }
            }
        }
        return configuration
            .withReviewCommentSelection(router: interactionCtx.reviewCommentSelectionRouter, sessionId: interactionCtx.sessionId)
            .withAudioPlayer(audioPlayer)
            .withSessionMedia(sessionMediaAccess())
            .withSessionContentReconnect(sessionContent?.reconnectSignal)
    }
}

// MARK: - Compaction Parsing

extension ChatTimelineController {
    struct CompactionPresentation: Equatable {
        enum Phase: Equatable {
            case inProgress
            case completed
            case retrying
            case cancelled
            case failed
            case branchSummary
        }

        let phase: Phase
        let detail: String?
        let tokensBefore: Int?

        var canExpand: Bool {
            guard let detail else { return false }
            let cleaned = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return false }
            return cleaned.count > 140 || cleaned.contains("\n")
        }
    }

    static func compactionPresentation(from rawMessage: String) -> CompactionPresentation? {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }

        if message.hasPrefix("Branch context:") {
            let detail = detailAfterFirstColon(from: message)
            return CompactionPresentation(phase: .branchSummary, detail: detail, tokensBefore: nil)
        }

        if message.hasPrefix("Context overflow \u{2014} compacting")
            || message.hasPrefix("Compacting context") {
            return CompactionPresentation(phase: .inProgress, detail: nil, tokensBefore: nil)
        }

        if message.hasPrefix("Compaction cancelled") {
            return CompactionPresentation(phase: .cancelled, detail: nil, tokensBefore: nil)
        }

        if message.hasPrefix("Compaction failed") {
            return CompactionPresentation(
                phase: .failed,
                detail: detailAfterFirstColon(from: message),
                tokensBefore: nil
            )
        }

        if message.hasPrefix("Context compacted \u{2014} retrying") {
            return CompactionPresentation(phase: .retrying, detail: nil, tokensBefore: nil)
        }

        guard message.hasPrefix("Context compacted") else {
            return nil
        }

        let detail = compactionDetail(from: message)
        let tokensBefore = compactionTokensBefore(from: message)

        return CompactionPresentation(
            phase: .completed,
            detail: detail,
            tokensBefore: tokensBefore
        )
    }

    // MARK: - Compaction Expansion Toggle

    private func toggleCompactionExpansion(itemID: String) {
        guard let reducer,
              let collectionView,
              let item = currentItemByID[itemID],
              case .systemEvent(_, let message) = item,
              let compaction = Self.compactionPresentation(from: message),
              compaction.canExpand else {
            return
        }

        if reducer.expandedItemIDs.contains(itemID) {
            reducer.expandedItemIDs.remove(itemID)
        } else {
            reducer.expandedItemIDs.insert(itemID)
        }

        // Anchor the compaction row so expand/collapse doesn't shift it.
        let anchoredCV = collectionView as? AnchoredCollectionView
        var expandGeneration: UInt64?
        if let idx = currentIDs.firstIndex(of: itemID) {
            expandGeneration = anchoredCV?.setExpandCollapseAnchor(
                indexPath: IndexPath(item: idx, section: 0)
            )
        }

        reconfigureItems([itemID], in: collectionView)

        // Clear after async layout passes settle.
        DispatchQueue.main.async { [weak anchoredCV, expandGeneration] in
            DispatchQueue.main.async { [weak anchoredCV, expandGeneration] in
                if let expandGeneration {
                    anchoredCV?.clearExpandCollapseAnchor(generation: expandGeneration)
                }
            }
        }
    }

    private static func compactionDetail(from message: String) -> String? {
        detailAfterFirstColon(from: message)
    }

    private static func detailAfterFirstColon(from message: String) -> String? {
        guard let separator = message.firstIndex(of: ":") else {
            return nil
        }

        let start = message.index(after: separator)
        let detail = message[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    private static func compactionTokensBefore(from message: String) -> Int? {
        guard let compactedRange = message.range(of: "Context compacted") else {
            return nil
        }

        let suffix = message[compactedRange.upperBound...]
        guard let openParen = suffix.firstIndex(of: "("),
              let closeParen = suffix[openParen...].firstIndex(of: ")") else {
            return nil
        }

        let inside = suffix[suffix.index(after: openParen)..<closeParen]
        guard String(inside).localizedCaseInsensitiveContains("token") else {
            return nil
        }

        let digits = inside.filter { $0.isNumber }
        guard !digits.isEmpty else {
            return nil
        }

        return Int(String(digits))
    }
}

extension PromptContextItem {
    /// What tapping the card's place line opens, or nil when its place cannot open (`opensPlace`). A file
    /// opens as `[[path#L12-L14]]` would in the session's answers; a host path as a host file.
    func openRequest(serverID: String?, workspaceID: String?, sessionID: String) -> AppOpenRequest? {
        guard opensPlace else { return nil }
        if let path, !path.isEmpty, [.file, .gitDiff, .image].contains(source) {
            let hostPath = MarkdownWikiLinkRewriter.resolvedHostPath(path)
            let lineAnchor = startLine.flatMap { SourceLineAnchor(startLine: $0, endLine: endLine ?? $0) }
            return .resourceReference(ResourceReference(
                target: path,
                sourceServerID: serverID,
                workspaceID: workspaceID,
                sourceSessionID: sessionID,
                fileCandidatePath: hostPath ?? path,
                kind: hostPath == nil ? .workspaceFile : .hostFile,
                lineAnchor: lineAnchor,
                visibleLabel: placeTitle
            ))
        }
        return url.flatMap(URL.init(string:)).map { .webLink($0, sourceServerID: serverID) }
    }
}
