import UIKit

/// Comments on the terminal's output (`SSHTerminalComments.swift`): the grid's
/// Comment, the bar's comment control and Send, and the stash sheet.
extension SSHTerminalViewController {
    /// This terminal screen's stash (`SSHTerminalCommentScope`), loaded again
    /// when the switcher shows another terminal.
    func loadComments() {
        let scope = SSHTerminalCommentScope.key(
            profileID: session?.connectedProfile?.id,
            folder: session?.folder,
            rexSession: channel.rex?.sessionID,
            hostLabel: hostLabel
        )
        guard scope != commentScope else { return }
        commentScope = scope
        comments.load(localScopeId: scope == nil ? nil : ReviewCommentLocalScope.terminal, sessionId: scope ?? "")
    }

    /// What the bar's comment Send does now (`SSHTerminalCommentDelivery`): the
    /// bar's label and the tap read the same rule.
    var commentDelivery: SSHTerminalCommentDelivery {
        SSHTerminalCommentDelivery(
            root: channel.programStatus.liveRoot,
            app: channel.programStatus.app(of: ""),
            bracketedPaste: channel.engine.bracketedPaste
        )
    }

    /// The grid's Comment: this screen's stash, the app's quick comments, and
    /// dictation where the bar offers it. Nil while the screen has no stash.
    func commentTarget() -> SSHTerminalCommentTarget? {
        guard let scope = commentScope else { return nil }
        let root = AppRootEnvironment.near(self)
        let templates = QuickCommentTemplate.quickCommentTemplates(root?.quickCommentTemplateStore.templates ?? [])
        let voice = commentDictation()
        let key = templates.map(\.id.uuidString) + [voice == nil ? "no-mic" : "mic"]
        let router: ReviewCommentSelectionRouter
        if let cached = commentRouter, cached.key == key {
            router = cached.router
        } else {
            router = ReviewCommentSelectionRouter(
                dispatch: { _ in },
                inlineSave: { [weak self] body, request in self?.saveComment(body: body, request: request) ?? false },
                inlineQuickComments: templates,
                voiceInputManager: voice,
                stash: comments
            )
            commentRouter = (key, router)
        }
        let program = SSHTerminalAgentDetection.agentApp(
            root: channel.programStatus.liveRoot, app: channel.programStatus.app(of: "")
        ) ?? channel.command
        return SSHTerminalCommentTarget(
            router: router,
            // Claimed only for a bubble that opens, so building a menu never takes
            // the shared voice manager from a chat beside the terminal. Claimed on
            // every open: a take or a terminal switch since may have given it back.
            willOpen: { [weak self] in
                guard let self, voice != nil, let connection = self.serverConnection() else { return }
                self.dictation.claim(connection: connection)
            },
            source: ReviewCommentSourceContext(
                sessionId: scope,
                surface: .sshTerminal,
                sourceLabel: SSHTerminalCommentScope.label(
                    host: session?.connectedProfile?.endpointLabel ?? hostLabel,
                    paneTitle: channel.title,
                    program: program
                )
            )
        )
    }

    /// The bubble's mic: the terminal's dictation manager, when the bar would
    /// offer Dictate (a paired server, a free microphone).
    private func commentDictation() -> VoiceInputManager? {
        guard serverConnection() != nil else { return nil }
        return ComposerShared.dictation(dictation.manager, near: viewIfLoaded)
    }

    /// While a comment bubble is open the grid keeps its size: the keyboard is
    /// the bubble's, so the bubble lies over the grid, the program is not
    /// resized into redrawing, and the selection the bubble comments on stays
    /// marked on its text, and the bar stays at the bottom edge (`holdBottomBar`).
    /// Released when the bubble closes or the grid takes the keyboard back, on
    /// the next turn, after the keyboard change that came with it was skipped
    /// (`keyboardWillChange`), so the grid takes its new size once.
    func holdGridForComment(_ hold: Bool) {
        guard let gridView, let gridBottom else { return }
        if hold {
            guard gridHeldForComment == nil else { return }
            let bottom = gridView.convert(gridView.bounds, to: view).maxY
            let held = gridView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: bottom - view.bounds.maxY)
            gridBottom.isActive = false
            held.isActive = true
            gridHeldForComment = held
            holdBottomBar(true)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let held = self.gridHeldForComment, self.gridBottom === gridBottom else { return }
            self.gridHeldForComment = nil
            held.isActive = false
            gridBottom.isActive = true
            self.holdBottomBar(false)
            self.view.setNeedsLayout()
        }
    }

    private func saveComment(body: String, request: ReviewCommentSelectionRequest) -> Bool {
        let failure = comments.save(
            body: body,
            request: request,
            localScopeId: commentScope == nil ? nil : ReviewCommentLocalScope.terminal,
            sessionId: commentScope ?? ""
        )
        if let failure {
            errorAlerts.show(title: String(localized: "Comment Not Saved"), message: failure)
            return false
        }
        return true
    }

    /// The staged comments as one block (`ReviewCommentsMarkdown`), sent the way
    /// `commentDelivery` says. Only the comments sent leave the stash, and only
    /// once they reached the terminal; anything else keeps them and says why.
    func sendComments() {
        let staged = comments.stagedComments
        guard !staged.isEmpty else { return }
        let ids = staged.map(\.id)
        let block = ReviewCommentsMarkdown.block(staged.map { PromptContextItem(comment: $0) })
        switch commentDelivery {
        case .send:
            do {
                try SSHTerminalCommentDelivery.submit(block, on: channel)
                comments.clearSent(ids: ids)
            } catch {
                errorAlerts.show(
                    title: String(localized: "Comments Not Sent"),
                    message: SSHTerminalCommentDelivery.failureMessage(error)
                )
            }
        case .paste:
            guard channel.connected, !channel.inputClosed else {
                errorAlerts.show(
                    title: String(localized: "Comments Not Sent"),
                    message: SSHTerminalCommentDelivery.failureMessage(SSHTerminalError.disconnected)
                )
                return
            }
            requestPaste(block) { [weak self] in self?.comments.clearSent(ids: ids) }
        }
    }

    /// The staged comments in the stash sheet: edit, remove, and the same Send,
    /// which runs once the sheet has gone so a paste confirmation can show.
    func openCommentsSheet() {
        guard commentsSheet == nil else { return }
        leaveKeyboardForSheet()
        let sheet = ReviewCommentStashViewController(
            stash: comments,
            send: ReviewCommentStashSendAction(
                title: { [weak self] in self?.commentDelivery.title ?? SSHTerminalCommentDelivery.send.title },
                perform: { [weak self] in
                    guard let self, let sheet = self.commentsSheet else { return }
                    self.sendsCommentsAfterSheet = true
                    Router.finish(sheet)
                }
            ),
            onClose: { [weak self] in
                guard let sheet = self?.commentsSheet else { return }
                Router.finish(sheet)
            }
        )
        commentsSheet = sheet
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self, onDismiss: { [weak self] in
            guard let self else { return }
            self.commentsSheet = nil
            if self.sendsCommentsAfterSheet {
                self.sendsCommentsAfterSheet = false
                self.sendComments()
            }
            self.sheetClosed()
        })
    }
}
