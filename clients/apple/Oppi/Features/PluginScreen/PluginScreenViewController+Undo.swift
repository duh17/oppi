import UIKit

/// An answer (`undo`) the person gave and can still take back: the page holds it a few seconds with Undo in
/// the place of its buttons. It leaves the phone once, when the time is over, the page is left or the
/// app goes to the background; from then on it only waits for the server's word.
struct PluginScreenHeldAnswer {
    let id = UUID()
    let title: String
    /// What it answers, in the headline's words, for where its card is not in sight.
    let headline: String?
    /// The lock of the chat it is about: what is told once its card is gone keeps to it.
    let lock: ScopedLockTarget?
    let action: String
    let row: String
    let section: String
    var values: [PluginScreenValue]?
    /// Sends it when the time is over; nil once it has left.
    var timer: Task<Void, Never>?
    var isSent: Bool { timer == nil }
}

extension PluginScreenViewController {
    /// What an answer in `section` settles: its card, or on a page about one thing the whole page. One
    /// answer at a time is held for it, and its other buttons wait.
    func answerScope(of section: String) -> String {
        content?.sections.first { $0.id == section }?.card == true ? section : Self.pageScope
    }
    static let pageScope = ""

    /// The answer held for what `section` is about.
    func heldAnswer(in section: String) -> PluginScreenHeldAnswer? { held[answerScope(of: section)] }

    /// The answer held for the whole page, which its foot shows when it was given there.
    var heldInFoot: PluginScreenHeldAnswer? {
        held[Self.pageScope].flatMap { footIds.contains($0.row) ? $0 : nil }
    }

    /// Takes the person's answer: sends it now, or with `undo` holds it first.
    func answer(
        _ action: String, title: String, undo: Bool, row: String, section: String, values: [PluginScreenValue]? = nil
    ) {
        guard undo else { return act(action, row: row, section: section, values: values) }
        let scope = answerScope(of: section)
        guard held[scope] == nil, !pending.contains(row) else { return }
        AppHaptics.answerTaken()
        failures[section] = nil
        let time = undoTime
        let timer = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled else { return }
            self?.sendHeldAnswer(scope)
        }
        held[scope] = PluginScreenHeldAnswer(
            title: title, headline: head(of: section)?.title, lock: lockTarget(of: section), action: action, row: row, section: section, values: values, timer: timer
        )
        UIAccessibility.post(notification: .announcement, argument: undoWords(title))
    }

    func undoAnswer(in scope: String) {
        guard let answer = held[scope], !answer.isSent else { return }
        answer.timer?.cancel()
        held[scope] = nil
        AppHaptics.answerTaken()
    }

    /// Everything still held leaves now: the page is left, or the app goes to the background.
    func sendHeldAnswers() {
        for scope in held.keys.sorted() { sendHeldAnswer(scope) }
    }

    private func sendHeldAnswer(_ scope: String) {
        guard let answer = held[scope], let timer = answer.timer else { return }
        timer.cancel()
        held[scope]?.timer = nil
        // Where it is told, should the page be left before the server answers. It has left its window by then.
        let origin = view.window ?? shownWindow
        let locks = scopedLocks
        let settle: @MainActor (PluginScreenStream.Result) -> Void = { [weak self, weak origin, weak carrier = stream] result in
            if result.ok { AppHaptics.success() } else { AppHaptics.refused() }
            // The page can show another server by now, and hold an answer of its own there.
            let isOwn = self.map { $0.stream === carrier && $0.held[scope]?.id == answer.id } == true
            if let self, isOwn, isShowing { return settleHeldAnswer(scope, answer, result) }
            if isOwn { self?.held[scope] = nil }
            if !result.ok { Self.tellRefusal(of: answer, result.message, locks: locks, in: origin) }
        }
        if let part = part(holding: answer.row) {
            part.deliver(answer.action, row: answer.row, values: answer.values, completion: settle)
        } else if let stream, let watchId {
            stream.deliver(watch: watchId, action: answer.action, row: answer.row, values: answer.values, completion: settle)
        } else {
            settle(.init(ok: false, message: String(localized: "Connection lost. Try again.")))
        }
    }

    private func settleHeldAnswer(_ scope: String, _ answer: PluginScreenHeldAnswer, _ result: PluginScreenStream.Result) {
        guard result.ok, result.nav == nil, locate(answer.row) != nil else {
            held[scope] = nil
            // Somebody answered it elsewhere meanwhile: there is no card left to say so on.
            let stands = content?.state == nil && content?.sections.contains { $0.id == answer.section } == true
            if !result.ok, !stands { return Self.tellRefusal(of: answer, result.message, locks: scopedLocks, in: view.window ?? shownWindow) }
            return apply(result, section: answer.section)
        }
        // The page that follows takes it away. One that stays as it was shows its buttons again.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, held[scope]?.isSent == true else { return }
            held[scope] = nil
        }
    }

    /// What the card or the page of `section` is about.
    private func head(of section: String) -> PluginScreenRow? {
        let sections = content?.sections ?? []
        return sections.first { $0.id == section }?.head ?? sections.lazy.compactMap(\.head).first
    }

    /// The lock of the chat an answer in `section` is about: the page's own, else the one its card opens.
    private func lockTarget(of section: String) -> ScopedLockTarget? {
        if let scopedChatLockTarget { return scopedChatLockTarget }
        guard let serverId = scopedServerId, let url = head(of: section)?.link.flatMap(URL.init(string:)),
              case .success(let link)? = PaneLinkCodec.decode(url), case .session(let sessionId) = link.route else { return nil }
        return scopedLocks.sessionTarget(serverId: serverId, sessionId: sessionId)
    }

    /// Tells a refusal wherever the person is in the app now: nothing on the page they left can say it any more.
    private static func tellRefusal(
        of answer: PluginScreenHeldAnswer, _ message: String?, locks: ScopedLockService, in window: UIWindow?
    ) {
        PluginScreenRefusals.tell(.init(
            answer: answer.title, headline: answer.headline, reason: message ?? String(localized: "That didn't work."),
            lock: answer.lock, locks: locks
        ), in: window)
    }

    // MARK: - Drawing

    func undoWords(_ title: String) -> String { String(localized: "Sending “\(title)” in a moment.") }

    /// What stands in place of the buttons an answer settles.
    func undoView(
        _ answer: PluginScreenHeldAnswer, on ground: PageButtonStyle.Ground, style: SettingsStyle
    ) -> PageUndoView {
        let scope = answerScope(of: answer.section)
        let undo: @MainActor () -> Void = { [weak self] in self?.undoAnswer(in: scope) }
        return PageUndoView(
            words: answer.isSent ? String(localized: "Sending “\(answer.title)”\u{2026}") : undoWords(answer.title),
            on: ground, isLarge: drawsLargeText, identifier: identifier(answer.row, in: answer.section), style: style,
            undo: answer.isSent ? nil : undo
        )
    }
}
