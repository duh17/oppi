import UIKit

/// The text view's delegate callbacks and the keyboard language report.
extension ComposerBarController {
    func textViewDidBeginEditing(_ textView: UITextView) {
        isInputFocused = true
        updateKeyboardLanguage()
        applyChrome()
        // After the chrome: the host measures the bar with its new action row.
        host?.setInputFocused(true)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        isInputFocused = false
        applyChrome()
        host?.setInputFocused(false)
    }

    /// A call's live transcript is display-only; typing waits until the user stops talking. An
    /// answer on its way takes no more words: they would go with its question.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        callTranscript == nil && !isCurrentAskSubmitted
    }

    func textViewDidChange(_ textView: UITextView) {
        guard callTranscript == nil else { return }
        let incoming = textView.text ?? ""
        if let pastable = textView as? PastableUITextView,
           !pastable.shouldCommitUserEdit(incoming) {
            return
        }
        var next = incoming
        if host?.content.text.hasPrefix("$ ") == true {
            next = incoming.isEmpty ? "" : "$ " + incoming
        }
        host?.content.voiceInputManager?.clearFinalPass()
        finalPassUndoController.clear()
        askClearing.textRevision &+= 1
        host?.setText(next)
        if let host {
            host.notifyFileSuggestionContext(for: host.content.text)
        }
        applyChrome()
    }

    func updateKeyboardLanguage(forcePrewarm: Bool = false) {
        let previous = host?.content.keyboardLanguage
        guard let lang = KeyboardLanguageResolver.shared.observe(responder: textView) else {
            return
        }
        applyObservedKeyboardLanguage(lang, previous: previous, forcePrewarm: forcePrewarm)
    }

    func applyObservedKeyboardLanguage(_ lang: String, previous: String?, forcePrewarm: Bool) {
        host?.setKeyboardLanguage(lang)
        guard forcePrewarm || lang != previous,
              let manager = host?.content.voiceInputManager else { return }
        Task {
            await manager.prewarm(keyboardLanguage: lang, source: "inline_keyboard_change")
        }
    }
}
