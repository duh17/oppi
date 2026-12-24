import UIKit

/// The Ask slot: the UIKit card, its viewport, and answering the request.
extension ComposerBarController {
    var askCurrentPage: Int {
        get { askClearing.currentPage }
        set {
            guard newValue != askClearing.currentPage else { return }
            keepAskWords()
            endAskDictation()
            askClearing.currentPage = newValue
            syncComposerTextWithActiveAskQuestion()
        }
    }

    var askDraftAnswers: [String: AskAnswer] {
        get { askClearing.draftAnswers }
        set {
            askClearing.draftAnswers = newValue
            syncComposerTextWithActiveAskQuestion()
        }
    }

    /// The question the field answers, folded or open: the shown page's, once the field was given
    /// to it (`syncComposerTextWithActiveAskQuestion`). Before that the field holds the message
    /// draft, which is never read as an answer.
    private var answeredQuestion: AskQuestion? {
        guard let request = host?.content.askRequest, request.allowCustom,
              askClearing.fieldRequestID == request.id, !isCurrentAskSubmitted else { return nil }
        return activeAskQuestion
    }

    /// The answers with what the field says now.
    var askAnswersNow: [String: AskAnswer] {
        var answers = askClearing.draftAnswers
        guard let question = answeredQuestion else { return answers }
        answers[question.id] = AskAnswer(
            picks: answers[question.id]?.picks ?? [], words: composerDisplayText, multiSelect: question.multiSelect
        )
        return answers
    }

    /// Puts the typed words with their question before the field shows anything else.
    private func keepAskWords() {
        askClearing.draftAnswers = askAnswersNow
    }

    /// Ends a take with the question it answers. Its live words are kept there by now; what it
    /// hears later would replace whatever the field holds next.
    func endAskDictation() {
        guard let host, let manager = host.content.voiceInputManager,
              ComposerShared.ownsVoiceInput(manager, owner: .inlineComposer),
              manager.isRecording || manager.isPreparing else { return }
        Task { await host.cancelVoice() }
    }

    /// The host keeps a half-made answer as it stands, typed and dictated words with it, while the
    /// question or its chat is away.
    private func storeAskDraft(_ request: AskRequest, answers: [String: AskAnswer]) {
        guard request.id == lastAskRequestID, !isCurrentAskSubmitted else { return }
        host?.askDraftDidChange(
            AskDraft(page: askClearing.currentPage, answers: answers, isCollapsed: askClearing.isCollapsed),
            for: request.id
        )
    }

    var askSubmittedRequestID: String? { askClearing.submittedRequestID }

    var isAskCollapsed: Bool { askClearing.isCollapsed }

    func setAskCollapsed(_ collapsed: Bool) {
        guard askClearing.isCollapsed != collapsed else { return }
        applyAskCollapsed(collapsed)
        refreshAskCard()
        applyAskViewport()
    }

    /// A view choice: the field goes on answering the question, and says so.
    private func applyAskCollapsed(_ collapsed: Bool) {
        askClearing.isCollapsed = collapsed
        keepAskWords()
        host?.askCollapsedDidChange(collapsed)
    }

    /// Keeps the UIKit Ask card in the Ask slot in step with the host's request.
    func refreshAskCard() {
        guard let host else { return }
        let content = host.content
        guard let request = content.askRequest else {
            removeAskCard()
            return
        }
        let card = askCard ?? installAskCard()
        card.autoAdvanceController = host.askAutoAdvanceController
        card.voiceInputManager = content.voiceInputManager
        card.onPageChange = { [weak self] page in
            self?.askCurrentPage = page
            self?.applyChrome()
        }
        card.onAnswersChange = { [weak self] answers in
            self?.askDraftAnswers = answers
            self?.applyChrome()
        }
        card.onCollapsedChange = { [weak self] collapsed in
            self?.applyAskCollapsed(collapsed)
            self?.applyChrome()
        }
        card.onSubmit = { [weak self] answers, complete in
            self?.submitAskResponse(request: request, answers: answers, completion: complete)
        }
        card.onIgnoreAll = { [weak self] complete in
            self?.submitAskResponse(request: request, answers: nil, completion: complete)
        }
        card.onHeightChange = { [weak self] height in
            self?.askNaturalHeight = height
            self?.applyAskViewport()
        }
        let answers = askAnswersNow
        storeAskDraft(request, answers: answers)
        card.apply(
            request: request,
            currentPage: askClearing.currentPage,
            answers: answers,
            submittedRequestID: askClearing.submittedRequestID,
            failure: askClearing.submission.failure(of: request.id),
            isCollapsed: askClearing.isCollapsed,
            colors: content.colors,
            reduceMotion: content.reduceMotion,
            resourceAccess: content.askMarkdownResourceAccess
        )
        measureAskCard(slotWidth: askContainer.bounds.width > 1
            ? askContainer.bounds.width
            : view.bounds.width - (content.appliesOuterPadding ? 32 : 0))
    }

    private func installAskCard() -> AskCardViewController {
        let card = AskCardViewController()
        addChild(card)
        card.view.translatesAutoresizingMaskIntoConstraints = false
        askContainer.addSubview(card.view)
        NSLayoutConstraint.activate([
            card.view.leadingAnchor.constraint(equalTo: askContainer.leadingAnchor),
            card.view.trailingAnchor.constraint(equalTo: askContainer.trailingAnchor),
            card.view.topAnchor.constraint(equalTo: askContainer.topAnchor),
            card.view.bottomAnchor.constraint(equalTo: askContainer.bottomAnchor),
        ])
        card.didMove(toParent: self)
        askCard = card
        return card
    }

    private func removeAskCard() {
        guard let card = askCard else { return }
        askCard = nil
        askNaturalHeight = 0
        card.tearDown()
        card.willMove(toParent: nil)
        card.view.removeFromSuperview()
        card.removeFromParent()
    }

    /// The card's natural height at the slot's width; the slot caps it.
    func measureAskCard(slotWidth: CGFloat) {
        guard let askCard, slotWidth > 1 else { return }
        askCard.loadViewIfNeeded()
        askNaturalHeight = askCard.preferredHeight(for: slotWidth)
    }

    /// `notifyHost` is false while `sizeThatFits` is already measuring the bar.
    func applyAskViewport(notifyHost: Bool = true) {
        let hasAsk = host?.content.askRequest != nil
        // The card grows to the room the screen leaves it, then scrolls.
        let slot = hasAsk ? min(max(askNaturalHeight, 0), askRoom) : 0
        let slotChanged = askHeightConstraint?.constant != slot
        if slotChanged {
            askHeightConstraint?.constant = slot
        }
        askContainer.setHiddenIfChanged(!hasAsk || slot <= 0)
        if slotChanged {
            view.invalidateIntrinsicContentSize()
            if notifyHost { host?.barHeightDidChange() }
        }
    }

    var isCurrentAskSubmitted: Bool {
        askClearing.submittedRequestID != nil && askClearing.submittedRequestID == host?.content.askRequest?.id
    }

    var activeAskQuestion: AskQuestion? {
        guard let askRequest = host?.content.askRequest,
              askRequest.questions.indices.contains(askClearing.currentPage) else {
            return nil
        }
        return askRequest.questions[askClearing.currentPage]
    }

    private var activeAskQuestionID: String? { activeAskQuestion?.id }

    /// The question whose answer the field holds words for, and what is picked there.
    var askFieldState: (question: AskQuestion, picks: Set<String>)? {
        guard let question = activeAskQuestion else { return nil }
        return (question, askClearing.draftAnswers[question.id]?.picks ?? [])
    }

    /// Whether Send goes on to another question first.
    var askSendGoesOn: Bool {
        guard let request = host?.content.askRequest else { return false }
        return askClearing.currentPage < request.questions.count - 1
    }

    var pendingAskSendTransition: ComposerPolicy.AskComposerSendTransition? {
        ComposerPolicy.askComposerSendTransition(
            request: host?.content.askRequest,
            currentPage: askClearing.currentPage,
            answers: askAnswersNow
        )
    }

    func handleAskComposerSendIfNeeded() -> Bool {
        guard !isCurrentAskSubmitted else { return true }
        guard let transition = pendingAskSendTransition else { return false }
        if transition.shouldSubmit, let askRequest = host?.content.askRequest {
            askClearing.draftAnswers = transition.answers
            submitAskResponse(request: askRequest, answers: transition.answers)
            return true
        }
        askClearing.draftAnswers = transition.answers
        host?.setText(transition.nextComposerText)
        host?.setTextBeforeRecording(nil)
        askClearing.currentPage = transition.nextPage
        applyChrome()
        return true
    }

    func submitAskResponse(
        request: AskRequest,
        answers: [String: AskAnswer]?,
        completion: @escaping AskResponseSubmission.Completion = { _ in }
    ) {
        guard host?.content.askRequest?.id == request.id else {
            completion(.completed)
            return
        }
        // Also a declined question's words, for a delivery that fails.
        keepAskWords()
        endAskDictation()
        var submittedTextRevision: UInt64?
        askClearing.submission.submit(requestID: request.id, deliver: { complete in
            submittedTextRevision = self.askClearing.textRevision
            if self.askClearing.fieldRequestID == request.id {
                self.host?.setText("")
                self.host?.setTextBeforeRecording(nil)
            }
            if let answers {
                self.host?.submitAsk(request, answers: answers, completion: complete)
            } else {
                self.host?.ignoreAsk(request, completion: complete)
            }
            FeatureEducationTips.markPromptAnswered()
            self.applyChrome()
        }, completion: { result in
            if result == .completed { self.host?.askDraftDidChange(nil, for: request.id) }
            // A failed or unsent answer goes back in the field, unless newer typing replaced it.
            if result != .completed,
               self.askClearing.fieldRequestID == request.id,
               let submittedTextRevision,
               self.askClearing.textRevision == submittedTextRevision,
               self.host?.content.text.isEmpty == true,
               let restored = ComposerPolicy.composerTextForActiveAskQuestion(
                   request: self.host?.content.askRequest,
                   activeQuestionID: self.activeAskQuestionID,
                   draftAnswers: self.askClearing.draftAnswers,
                   keepComposerClearedForSubmittedRequestID: self.askClearing.submittedRequestID
               ) {
                self.host?.setText(restored)
                self.host?.setTextBeforeRecording(nil)
            }
            completion(result)
            self.applyChrome()
        })
    }

    /// Gives the field to the shown question: its words so far, or none.
    func syncComposerTextWithActiveAskQuestion() {
        guard let request = host?.content.askRequest else { return }
        guard let desiredText = ComposerPolicy.composerTextForActiveAskQuestion(
            request: host?.content.askRequest,
            activeQuestionID: activeAskQuestionID,
            draftAnswers: askClearing.draftAnswers,
            keepComposerClearedForSubmittedRequestID: askClearing.submittedRequestID
        ) else { return }
        let holdsAnswer = askClearing.fieldRequestID == request.id
        askClearing.fieldRequestID = request.id
        // A pick made while dictating leaves the take alone.
        if holdsAnswer, composerDisplayText == desiredText { return }
        guard host?.content.text != desiredText || host?.content.textBeforeRecording != nil else { return }
        host?.setText(desiredText)
        host?.setTextBeforeRecording(nil)
    }
}
