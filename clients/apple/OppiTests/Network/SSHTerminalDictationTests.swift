import AVFoundation
import DictationCore
import Foundation
import Testing
import UIKit
@testable import Oppi

/// The terminal's Dictate button and growing bubble: nothing reaches the PTY
/// while speaking; Stop runs the shared final pass; Insert and Send route
/// through `requestPaste` so unsafe multiline pastes without bracketed paste
/// ask before writing; Copy writes the pasteboard only; Dismiss holds the draft
/// briefly behind `"Dictation discarded · Undo"`; starting a new take appends
/// to waiting text; `release()` cancels a running take while keeping a finished
/// take waiting in review; the bubble moves to the top when the cursor sits
/// under it and lifts Back to Live clear when at the bottom.
@Suite("SSH terminal dictation", .serialized)
@MainActor
struct SSHTerminalDictationTests {
    private let engineKey = AppPreferenceStore.Voice.engineModeKey
    private let keyboardKey = "\(AppIdentifiers.subsystem).keyboardLanguage"

    private struct Rig {
        let dictation: SSHTerminalDictation
        let manager: VoiceInputManager
        let provider: MockVoiceProvider
        let sessions: () -> [MockVoiceSession]
    }

    private func rig(
        noticeEnvironment: NoticeTimerEnvironment = .neverExpiring,
        showsFinalPassChanges: Bool = true
    ) -> Rig {
        var made: [MockVoiceSession] = []
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in
            let session = MockVoiceSession()
            made.append(session)
            return session
        }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: noticeEnvironment,
            showsFinalPassChanges: { showsFinalPassChanges }
        )
        return Rig(dictation: SSHTerminalDictation(manager: manager), manager: manager, provider: provider, sessions: { made })
    }

    private func hostedTerminal(
        dictation: SSHTerminalDictation,
        bracketedPaste: Bool = true,
        session: SSHTerminalConnectSession? = nil,
        terminalIdentity: SSHTerminalIdentity? = nil,
        windowFrame: CGRect = CGRect(x: 0, y: 0, width: 393, height: 852)
    ) throws -> (UIWindow, SSHTerminalViewController, SSHTerminalChannel, TerminalConnectionFixture) {
        let fixture = TerminalConnectionFixture()
        let channel = try SSHTerminalChannel()
        channel.opened(fixture)
        if bracketedPaste {
            channel.event(.data(Data("\u{1b}[?2004h$ ".utf8)))
        } else {
            channel.event(.data(Data("$ ".utf8)))
        }
        let vc = SSHTerminalViewController(
            channel: channel,
            reconnect: {},
            editHost: {},
            hostLabel: "alex@mac-studio",
            session: session,
            dictation: dictation,
            terminalIdentity: terminalIdentity
        )
        let window = UIWindow(frame: windowFrame)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.loadViewIfNeeded()
        vc.view.layoutIfNeeded()
        if let grid = vc.gridView, let geometry = grid.geometry(for: grid.bounds.size) {
            channel.engine.resize(geometry)
        }
        vc.updatePropertiesIfNeeded()
        return (window, vc, channel, fixture)
    }

    private func withStoredEngine(_ value: String, _ body: () async throws -> Void) async rethrows {
        let original = UserDefaults.standard.object(forKey: engineKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: engineKey)
            } else {
                UserDefaults.standard.removeObject(forKey: engineKey)
            }
        }
        UserDefaults.standard.set(value, forKey: engineKey)
        try await body()
    }

    /// A channel WITHOUT bracketed paste + a take containing a newline writes
    /// nothing on Insert or Send until confirmed via `requestPaste`, and keeps
    /// the draft waiting in the bubble.
    @Test func multilineTakeWithoutBracketedPasteWritesNothingUntilConfirmed() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            let (window, vc, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: false)
            defer {
                rig.dictation.clearDiscardedDraft()
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }
            #expect(!channel.engine.bracketedPaste)

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            let multiline = "echo hi\nrm -rf build"
            session.yieldEvent(.replaceFinalTranscript(multiline, snap: true))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == multiline })
            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.bubbleState?.mode == .review)

            vc.insertDictation()
            try await Task.sleep(for: .milliseconds(30))
            #expect(await fixture.sentBytes.isEmpty, "Insert must not write an unconfirmed newline without bracketed paste")
            #expect(rig.dictation.draftText == multiline, "draft stays in bubble while confirmation is pending")

            vc.presentedViewController?.dismiss(animated: false)
            vc.sendDictation()
            try await Task.sleep(for: .milliseconds(30))
            #expect(await fixture.sentBytes.isEmpty, "Send must not write an unconfirmed newline without bracketed paste")
            #expect(rig.dictation.draftText == multiline)
        }
    }

    @Test func insertPastesOnceBracketedWithNoEnterAndCollapses() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            let (window, vc, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            session.yieldEvent(.partialTranscript("git sta"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "git sta" })
            session.yieldEvent(.appendFinalTranscript("git status --short"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "git status --short" })
            #expect(await fixture.sentBytes.isEmpty, "nothing reaches the PTY while speaking")

            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.bubbleState?.showsActions == true)
            #expect(await fixture.sentBytes.isEmpty, "Stop alone writes nothing to the PTY")

            vc.insertDictation()
            #expect(rig.dictation.bubbleState == nil, "bubble collapses after Insert")

            var writes = fixture.bytes.makeAsyncIterator()
            let sent = try #require(await writes.next())
            #expect(sent == Data("\u{1b}[200~git status --short\u{1b}[201~".utf8))
            #expect(!sent.contains(0x0D) && !sent.contains(0x0A), "Insert sends no Enter")
            #expect(await fixture.sentBytes == sent, "Insert pastes once")
        }
    }

    @Test func sendPastesOnceAndThenSendsEnter() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            let (window, vc, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }
            var writes = fixture.bytes.makeAsyncIterator()

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            session.yieldEvent(.appendFinalTranscript("bun test"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "bun test" })
            await rig.dictation.toggle(connection: nil)

            vc.sendDictation()
            #expect(rig.dictation.bubbleState == nil, "bubble collapses after Send")

            let firstWrite = await writes.next()
            let secondWrite = await writes.next()
            #expect(firstWrite == Data("\u{1b}[200~bun test\u{1b}[201~".utf8))
            #expect(secondWrite == Data([0x0D]), "Send follows the bracketed paste with Enter")
        }
    }

    @Test func copyWritesPasteboardAndNothingToPTY() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            let (window, _, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            session.yieldEvent(.appendFinalTranscript("echo hello world"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "echo hello world" })
            await rig.dictation.toggle(connection: nil)

            var copied: [String] = []
            let didCopy = rig.dictation.copy { copied.append($0) }
            #expect(didCopy)
            #expect(copied == ["echo hello world"])
            #expect(rig.dictation.bubbleState == nil, "bubble collapses after Copy")
            #expect(await fixture.sentBytes.isEmpty, "Copy writes nothing to the PTY")
        }
    }

    @Test func undoBeforeInsertRestoresLiveTextAndInsertPastesLiveText() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig(noticeEnvironment: .neverExpiring, showsFinalPassChanges: true)
            let (window, vc, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            let live = "check the blinker in the terminal"
            let final = "Check the linker in the terminal."
            session.yieldEvent(.replaceFinalTranscript(live, snap: true, committedText: live, activeText: ""))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == live })
            session.stopHandler = {
                session.yieldEvent(.replaceFinalTranscript(final, snap: true, committedText: final, activeText: ""))
                session.finishEvents()
            }

            await rig.dictation.toggle(connection: nil)
            let afterStop = try #require(rig.dictation.bubbleState)
            #expect(afterStop.mode == .review)
            #expect(afterStop.text == final)
            #expect(afterStop.finalPass?.diff.changedWordCount == 1)

            rig.manager.snapFinalPass()
            #expect(rig.dictation.bubbleState?.showsFinalPassNotice == true)

            #expect(rig.dictation.undoFinalPass())
            #expect(rig.dictation.bubbleState?.text == live)
            #expect(rig.dictation.bubbleState?.finalPass == nil)
            #expect(rig.dictation.bubbleState?.showsFinalPassNotice == false)

            vc.insertDictation()
            var writes = fixture.bytes.makeAsyncIterator()
            let sent = try #require(await writes.next())
            #expect(sent == Data("\u{1b}[200~\(live)\u{1b}[201~".utf8))
        }
    }

    /// Leaving or switching terminals cancels a RUNNING take without pasting,
    /// while KEEPING a finished take waiting in review so pasting into another
    /// pane still requires an explicit tap.
    @Test func releaseCancelsRunningTakeButKeepsFinishedTakeWaitingInReview() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            let (window, _, channel, fixture) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            // 1. Mid-take: release cancels and pastes nothing.
            await rig.dictation.toggle(connection: nil)
            let first = try #require(rig.sessions().last)
            first.yieldEvent(.appendFinalTranscript("rm -rf build"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "rm -rf build" })

            rig.dictation.release()
            #expect(rig.dictation.bubbleState == nil)
            #expect(await waitForMainActorCondition { rig.manager.state == .idle })
            #expect(await fixture.sentBytes.isEmpty, "dropping a running take pastes nothing")

            // 2. Finished take waiting in review: release keeps the bubble waiting.
            await rig.dictation.toggle(connection: nil)
            let second = try #require(rig.sessions().last)
            second.yieldEvent(.appendFinalTranscript("git diff --stat"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "git diff --stat" })
            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.bubbleState?.mode == .review)

            rig.dictation.release()
            #expect(rig.dictation.bubbleState?.mode == .review, "finished take stays waiting in review across release")
            #expect(rig.dictation.bubbleState?.text == "git diff --stat")
            #expect(await fixture.sentBytes.isEmpty, "switching panes never pastes automatically")
        }
    }

    /// Starting a new take while text waits appends to the waiting text, like
    /// the chat composer.
    @Test func startingANewTakeAppendsToWaitingReviewText() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            defer {
                rig.dictation.clearDraft()
                rig.dictation.release()
            }

            await rig.dictation.toggle(connection: nil)
            let first = try #require(rig.sessions().last)
            first.yieldEvent(.appendFinalTranscript("first part"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "first part" })
            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.bubbleState?.text == "first part")

            await rig.dictation.toggle(connection: nil)
            let second = try #require(rig.sessions().last)
            #expect(rig.dictation.bubbleState?.mode == .listening)
            #expect(rig.dictation.bubbleState?.text == "first part")
            second.yieldEvent(.appendFinalTranscript("second part"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "first part second part" })
            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.bubbleState?.mode == .review)
            #expect(rig.dictation.bubbleState?.text == "first part second part")
        }
    }

    /// Dismiss collapses the bubble in place to `"Dictation discarded · Undo"`
    /// until timeout; Undo restores review in the same spot, and starting a new
    /// take ends Undo immediately at the top of `start()`.
    @Test func dismissOffersUndoInPlaceAndNewTakeEndsUndo() async throws {
        try await withStoredEngine("onDevice") {
            let rig = rig()
            rig.dictation.discardNoticeDuration = nil
            let (window, vc, channel, _) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
            defer {
                rig.dictation.clearDiscardedDraft()
                rig.dictation.clearDraft()
                rig.dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            await rig.dictation.toggle(connection: nil)
            let session = try #require(rig.sessions().last)
            session.yieldEvent(.appendFinalTranscript("keep this draft"))
            #expect(await waitForMainActorCondition { rig.dictation.bubbleState?.text == "keep this draft" })
            await rig.dictation.toggle(connection: nil)

            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            vc.view.layoutIfNeeded()
            let wasAtTop = vc.dictationTailAtTop?.isActive == true

            #expect(rig.dictation.discardDraft())
            #expect(rig.dictation.bubbleState?.mode == .discarded)
            #expect(rig.dictation.discardedDraft == "keep this draft")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            vc.view.layoutIfNeeded()
            #expect(!vc.dictationTail.isHidden, "discarded notice shows in place as the collapsed bubble")
            #expect((vc.dictationTailAtTop?.isActive == true) == wasAtTop, "stays in the same top/bottom spot")
            #expect(vc.dictationTail.discardedUndoButton.bounds.width >= 44)
            #expect(vc.dictationTail.discardedUndoButton.bounds.height >= 44)

            #expect(rig.dictation.restoreDiscardedDraft())
            #expect(rig.dictation.discardedDraft == nil)
            #expect(rig.dictation.bubbleState?.mode == .review)
            #expect(rig.dictation.bubbleState?.text == "keep this draft")

            // Dismiss again, then start a new take: Undo must end immediately.
            #expect(rig.dictation.discardDraft())
            #expect(rig.dictation.discardedDraft == "keep this draft")
            await rig.dictation.toggle(connection: nil)
            #expect(rig.dictation.discardedDraft == nil, "starting a new take ends Undo immediately")
            #expect(!rig.dictation.restoreDiscardedDraft())
            await rig.dictation.toggle(connection: nil)
        }
    }

    /// Stable cursor-avoiding placement:
    /// - Decides once on appear; moves automatically on grid output without a
    ///   manual property pass when cursor enters the bubble's area; never flips
    ///   back while the bubble stays visible.
    /// - Clears Back to Live when at bottom and clears the Rex minimap when at top.
    @Test func placementMovesOnGridOutputNeverFlipsBackAndClearsMinimapAndBackToLive() throws {
        let rig = rig()
        let (window, vc, channel, _) = try hostedTerminal(dictation: rig.dictation, bracketedPaste: true)
        defer {
            rig.dictation.clearDraft()
            rig.dictation.release()
            channel.close(reason: "done")
            window.rootViewController = nil
            window.isHidden = true
        }

        // Cursor near top (row 0): bubble starts at bottom, Back to Live lifts above it.
        rig.dictation.debugSetDraftText("short command")
        vc.setNeedsUpdateProperties()
        vc.updatePropertiesIfNeeded()
        vc.view.layoutIfNeeded()
        #expect(!vc.dictationTail.isHidden)
        #expect(vc.dictationTail.bounds.width >= 350, "bubble fills overlay width - 24 on iPhone")
        #expect(vc.dictationTailAtBottom?.isActive == true)
        #expect(vc.dictationTailAtTop?.isActive == false)
        #expect(vc.backToLiveAboveBubble?.isActive == true, "Back to Live lifts above bottom bubble")

        // Push cursor into the bottom bubble via real channel output with NO manual
        // setNeedsUpdateProperties(): grid.onPictureChange must move the bubble to top.
        let filler = String(repeating: "build output line\r\n", count: 45)
        channel.event(.data(Data(filler.utf8)))
        vc.view.layoutIfNeeded()
        #expect(vc.dictationTailAtTop?.isActive == true, "grid output moves bubble to top when cursor enters its area")
        #expect(vc.dictationTailAtBottom?.isActive == false)
        #expect(vc.backToLiveAtBottom?.isActive == true, "Back to Live returns to bottom when bubble is at top")

        // Moving cursor back to row 0 must NOT flip the bubble back while it stays up.
        channel.event(.data(Data("\u{1b}[H".utf8)))
        vc.view.layoutIfNeeded()
        #expect(vc.dictationTailAtTop?.isActive == true, "bubble never flips back while visible")

        // When the Rex minimap is shown, a top bubble stays below it.
        vc.rexMinimap.isAvailable = true
        vc.rexMinimap.setSwitching(true)
        #expect((vc.dictationTailAtTop?.constant ?? 0) >= 8 + SSHTerminalRexMinimapView.size.height + 8)
        vc.rexMinimap.reset()

        // Appearing fresh while cursor is already at the bottom starts at top and
        // stays at top even if placement re-checks before the frame finishes moving.
        rig.dictation.clearDraft()
        vc.setNeedsUpdateProperties()
        vc.updatePropertiesIfNeeded()
        channel.event(.data(Data(filler.utf8)))
        rig.dictation.debugSetDraftText("fresh review at bottom cursor")
        vc.setNeedsUpdateProperties()
        vc.updatePropertiesIfNeeded()
        vc.updateDictationTailPlacement()
        #expect(vc.dictationTailAtTop?.isActive == true, "appearing over bottom cursor stays at top on repeated passes")
        #expect(vc.dictationBubbleHasMoved == false)

        // When neither side can clear the largest review height (tight viewport),
        // placement picks the side away from the cursor midpoint (bottom for top-half cursor).
        let tightRig = self.rig()
        let (tightWindow, tightVC, tightChannel, _) = try hostedTerminal(
            dictation: tightRig.dictation,
            bracketedPaste: true,
            windowFrame: CGRect(x: 0, y: 0, width: 852, height: 260)
        )
        defer {
            tightRig.dictation.clearDraft()
            tightRig.dictation.release()
            tightChannel.close(reason: "done")
            tightWindow.rootViewController = nil
            tightWindow.isHidden = true
        }
        tightRig.dictation.debugSetDraftText("tight viewport review")
        tightVC.setNeedsUpdateProperties()
        tightVC.updatePropertiesIfNeeded()
        tightVC.view.layoutIfNeeded()
        #expect(tightVC.dictationTailAtBottom?.isActive == true, "cursor in top half starts bubble at bottom when neither side clears max review height")
        #expect(!tightVC.dictationTail.insertButton.isHidden)
        let insertFrameInOverlay = tightVC.overlay.convert(
            tightVC.dictationTail.insertButton.bounds,
            from: tightVC.dictationTail.insertButton
        )
        #expect(insertFrameInOverlay.maxY <= tightVC.overlay.bounds.maxY + 0.5, "Insert button stays visible inside overlay bounds")

        // Shrinking the viewport further (e.g. keyboard rising in landscape) when the
        // cursor is in the top half must NOT flip a bottom bubble onto the cursor at top.
        tightWindow.frame = CGRect(x: 0, y: 0, width: 852, height: 195)
        tightVC.view.setNeedsLayout()
        tightVC.view.layoutIfNeeded()
        tightVC.updateDictationTailPlacement()
        #expect(tightVC.dictationTailAtBottom?.isActive == true, "bottom bubble never jumps onto a top-half cursor when viewport shrinks")
    }

    /// A finished take belongs to the pane it was dictated in: switching panes
    /// through the channel (`channel.present(...)`) hides the bubble while keeping
    /// the draft, returning restores it, Insert/Send never pastes into another pane,
    /// and a finishing take completes into its original pane.
    @Test func finishedTakeBelongsToItsPaneAndFinishingSurvivesPaneSwitch() async throws {
        try await withStoredEngine("onDevice") {
            let sharedStore = SSHTerminalDictationDraftStore()
            var made: [MockVoiceSession] = []
            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring,
                showsFinalPassChanges: { true }
            )
            let identity = SSHTerminalIdentity(profileID: UUID(), folder: nil, rexSession: "rex:test")
            let dictation = SSHTerminalDictation(manager: manager, draftStore: sharedStore)
            let (window, vc, channel, fixture) = try hostedTerminal(
                dictation: dictation,
                bracketedPaste: true,
                terminalIdentity: identity
            )
            defer {
                dictation.clearDiscardedDraft()
                dictation.clearDraft()
                dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            // Start on pane A through the real channel.
            channel.present("block:a")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()

            // 1. Dictate and finish a take on pane A.
            await dictation.toggle(connection: nil)
            let first = try #require(made.last)
            first.yieldEvent(.appendFinalTranscript("pane alpha command"))
            #expect(await waitForMainActorCondition { dictation.bubbleState?.text == "pane alpha command" })
            await dictation.toggle(connection: nil)
            #expect(dictation.bubbleState?.mode == .review)

            // 2. Switch to pane B through the channel: bubble hides and Insert/Send does nothing.
            channel.present("block:b")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState == nil, "bubble hides on another pane")
            #expect(dictation.pendingActionText == nil, "never offers Insert/Send on another pane")
            vc.insertDictation()
            #expect(await fixture.sentBytes.isEmpty)

            // 3. Return to pane A through the channel: bubble reappears with pane A's draft.
            channel.present("block:a")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState?.mode == .review)
            #expect(dictation.bubbleState?.text == "pane alpha command")

            // 4. Finishing take (.processing) across a channel pane switch finishes into pane A, not pane B.
            dictation.clearDraft()
            await dictation.toggle(connection: nil)
            let second = try #require(made.last)
            var finishContinuation: CheckedContinuation<Void, Never>?
            second.stopHandler = {
                await withCheckedContinuation { continuation in
                    finishContinuation = continuation
                }
                second.finishEvents()
            }
            second.yieldEvent(.appendFinalTranscript("finishing on alpha"))
            #expect(await waitForMainActorCondition { dictation.bubbleState?.text == "finishing on alpha" })

            let stopTask = Task { await dictation.toggle(connection: nil) }
            #expect(await waitForMainActorCondition { manager.isProcessing && finishContinuation != nil })
            channel.present("block:b")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState == nil, "pane B never shows pane A's finishing bubble")

            finishContinuation?.resume()
            await stopTask.value
            #expect(dictation.bubbleState == nil, "pane B stays empty after pane A finishes")
            channel.present("block:a")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState?.mode == .review, "finishing take lands in pane A's draft")
            #expect(dictation.bubbleState?.text == "finishing on alpha")
        }
    }

    /// Drafts are keyed by `SSHTerminalIdentity` (never a channel pointer):
    /// a waiting draft survives a reconnect (new channel, same identity), a
    /// different identity never sees it, and closing or ending the terminal
    /// via `SSHTerminalRegistry` clears both waiting and discarded drafts.
    @Test func waitingDraftSurvivesReconnectDifferentIdentityIsolatedAndCloseClears() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            let registry = SSHTerminalRegistry(dictationDraftStore: store)
            let profileA = SSHTerminalProfile(host: "a.example", username: "alex")
            let profileB = SSHTerminalProfile(host: "b.example", username: "alex")
            let identityA = SSHTerminalIdentity(profileID: profileA.id, folder: nil)
            let identityB = SSHTerminalIdentity(profileID: profileB.id, folder: nil)

            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            var made: [MockVoiceSession] = []
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring
            )

            let dictationA = SSHTerminalDictation(manager: manager, draftStore: store)
            let (windowA, vcA, channel1, _) = try hostedTerminal(
                dictation: dictationA,
                bracketedPaste: true,
                terminalIdentity: identityA
            )
            let queue1 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel1, profile: profileA, queue: queue1))

            let dictationB = SSHTerminalDictation(manager: manager, draftStore: store)
            let (windowB, vcB, channelB, _) = try hostedTerminal(
                dictation: dictationB,
                bracketedPaste: true,
                terminalIdentity: identityB
            )
            defer {
                dictationA.release()
                dictationB.release()
                registry.closeAll(reason: "done")
                channelB.close(reason: "done")
                windowA.rootViewController = nil
                windowA.isHidden = true
                windowB.rootViewController = nil
                windowB.isHidden = true
            }

            // 1. Dictate a waiting take on Host A.
            await dictationA.toggle(connection: nil)
            let session = try #require(made.last)
            session.yieldEvent(.appendFinalTranscript("survive reconnect"))
            #expect(await waitForMainActorCondition { dictationA.bubbleState?.text == "survive reconnect" })
            await dictationA.toggle(connection: nil)
            #expect(dictationA.bubbleState?.mode == .review)

            // 2. Host B (different identity, same store) never sees Host A's draft.
            vcB.setNeedsUpdateProperties()
            vcB.updatePropertiesIfNeeded()
            #expect(dictationB.bubbleState == nil, "different terminal identity never sees Host A's draft")

            // 3. Reconnect Host A with a brand-new channel under the SAME identity.
            let channel2 = try SSHTerminalChannel()
            channel2.opened(TerminalConnectionFixture())
            let queue2 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel2, profile: profileA, queue: queue2))
            vcA.replaceChannel(channel2)
            vcA.setNeedsUpdateProperties()
            vcA.updatePropertiesIfNeeded()
            #expect(dictationA.bubbleState?.mode == .review, "waiting draft survives reconnect with new channel")
            #expect(dictationA.bubbleState?.text == "survive reconnect")

            // 4. Closing Host A in the registry deletes its drafts (and any discard buffer).
            registry.close(channel2, reason: "Disconnected by user")
            vcA.setNeedsUpdateProperties()
            vcA.updatePropertiesIfNeeded()
            #expect(dictationA.bubbleState == nil, "closing the terminal in the registry clears its waiting draft")
            #expect(store.draftsByPane.isEmpty)
            #expect(store.discardedByPane.isEmpty)
        }
    }

    /// Two terminal controllers sharing one `VoiceInputManager` and one
    /// `SSHTerminalDictationDraftStore` (iPad split view / Mac Catalyst):
    /// - A live take renders only in the terminal that started it (never in B).
    /// - Tapping Stop on B still files the finished text under A's pane.
    /// - Pressing Back on A while `.processing` ends `composerGeneration` once
    ///   processing finishes (no stale owner) while keeping A's finished draft.
    @Test func twoTerminalsSharingOneStoreIsolateLiveTakeRouteStopAndEndGenerationAfterBack() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            var made: [MockVoiceSession] = []
            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring
            )

            let idA = SSHTerminalIdentity(profileID: UUID(), folder: "/repo-a")
            let idB = SSHTerminalIdentity(profileID: UUID(), folder: "/repo-b")
            let dictationA = SSHTerminalDictation(manager: manager, draftStore: store)
            let dictationB = SSHTerminalDictation(manager: manager, draftStore: store)
            let (windowA, vcA, channelA, _) = try hostedTerminal(dictation: dictationA, terminalIdentity: idA)
            let (windowB, vcB, channelB, _) = try hostedTerminal(dictation: dictationB, terminalIdentity: idB)
            defer {
                dictationA.release()
                dictationB.release()
                channelA.close(reason: "done")
                channelB.close(reason: "done")
                windowA.rootViewController = nil
                windowA.isHidden = true
                windowB.rootViewController = nil
                windowB.isHidden = true
            }

            // 1. Start live take in A: B must NOT show A's live take.
            await dictationA.toggle(connection: nil)
            let first = try #require(made.last)
            first.yieldEvent(.appendFinalTranscript("only for terminal A"))
            #expect(await waitForMainActorCondition { dictationA.bubbleState?.text == "only for terminal A" })
            #expect(dictationA.bubbleState?.mode == .listening)
            #expect(dictationB.bubbleState == nil, "terminal B never displays terminal A's live take")

            // 2. Tap Stop from B: finished text must still file under A, never B.
            await dictationB.toggle(connection: nil)
            #expect(dictationA.bubbleState?.mode == .review)
            #expect(dictationA.bubbleState?.text == "only for terminal A")
            #expect(dictationB.bubbleState == nil, "Stop from B files into A's pane, leaving B empty")
            #expect(store.activeTake == nil)

            // 3. Per-pane discard slots: dismissing on A doesn't affect B's own draft/discard.
            dictationB.debugSetDraftText("terminal B draft")
            #expect(dictationA.discardDraft())
            #expect(dictationA.bubbleState?.mode == .discarded)
            #expect(dictationB.bubbleState?.mode == .review)
            #expect(dictationB.bubbleState?.text == "terminal B draft")
            dictationA.clearDiscardedDraft()
            #expect(dictationB.bubbleState?.text == "terminal B draft")

            // 4. Leave A (Back -> release()) while a take is .processing:
            //    draft still lands in A AND composerGeneration ends cleanly once settled.
            await dictationA.toggle(connection: nil)
            let second = try #require(made.last)
            var finishContinuation: CheckedContinuation<Void, Never>?
            second.stopHandler = {
                await withCheckedContinuation { continuation in
                    finishContinuation = continuation
                }
                second.finishEvents()
            }
            second.yieldEvent(.appendFinalTranscript("finished after back"))
            #expect(await waitForMainActorCondition { dictationA.bubbleState?.text == "finished after back" })

            let stopTask = Task { await dictationA.toggle(connection: nil) }
            #expect(await waitForMainActorCondition { manager.isProcessing && finishContinuation != nil })
            dictationA.release()
            #expect(store.activeTake?.pendingEndGeneration != nil, "Back while finishing defers endComposer until settled")

            finishContinuation?.resume()
            await stopTask.value
            #expect(store.activeTake == nil, "activeTake clears once processing settles")
            #expect(manager._testComposerOwner == nil, "composerGeneration ends once processing settles")
            #expect(dictationA.bubbleState?.mode == .review)
            #expect(dictationA.bubbleState?.text == "finished after back")
            // Ensure vcA/vcB stay alive until end of scope.
            _ = (vcA, vcB)
        }
    }

    /// A Rex reconnect with a waiting draft on a pane NOT currently shown keeps
    /// that hidden pane's draft intact (no premature placeholder-layout pruning).
    @Test func rexReconnectKeepsDraftOnHiddenPane() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            let registry = SSHTerminalRegistry(dictationDraftStore: store)
            let profile = SSHTerminalProfile(host: "rex.example", username: "alex")
            let rexTarget = RexPaneTarget(sessionID: "rex:sess-1", blockID: "block:shown", label: "pi")
            let rexIdentity = SSHTerminalIdentity(profileID: profile.id, folder: nil, rexSession: rexTarget.sessionID)

            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            var made: [MockVoiceSession] = []
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring
            )

            let dictation = SSHTerminalDictation(manager: manager, draftStore: store)
            let (window, vc, channel1, _) = try hostedTerminal(
                dictation: dictation,
                bracketedPaste: true,
                terminalIdentity: rexIdentity
            )
            let queue1 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel1, profile: profile, rexPane: rexTarget, queue: queue1))
            defer {
                dictation.release()
                registry.closeAll(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            // Dictate on a non-default pane ("block:hidden"), then switch to "block:shown".
            channel1.present("block:hidden")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()

            await dictation.toggle(connection: nil)
            let take = try #require(made.last)
            take.yieldEvent(.appendFinalTranscript("hidden pane draft"))
            #expect(await waitForMainActorCondition { dictation.bubbleState?.text == "hidden pane draft" })
            await dictation.toggle(connection: nil)
            #expect(dictation.bubbleState?.mode == .review)

            channel1.present("block:shown")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState == nil, "shown pane has no draft of its own")

            // Reconnect with a new channel showing only "block:shown" initially.
            let channel2 = try SSHTerminalChannel()
            channel2.opened(TerminalConnectionFixture())
            channel2.present("block:shown")
            let queue2 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel2, profile: profile, rexPane: rexTarget, queue: queue2))
            vc.replaceChannel(channel2)
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()

            // Return to "block:hidden" on the reconnected channel: its draft survived.
            channel2.present("block:hidden")
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictation.bubbleState?.mode == .review, "hidden pane draft survives Rex reconnect")
            #expect(dictation.bubbleState?.text == "hidden pane draft")
        }
    }

    /// Drafts live while the registry holds the terminal OR a screen shows it:
    /// Disconnect keeps the draft while the screen stays up, popping Back in a
    /// `UINavigationController` while `!registry.hasTerminal(for:)` clears it so
    /// a fresh terminal to the same host/folder shows nothing, and Disconnect +
    /// Back while `.processing` drops the orphaned draft on settle.
    @Test func disconnectThenBackClearsDraftSoFreshTerminalShowsNothing() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            let registry = SSHTerminalRegistry(dictationDraftStore: store)
            let connectSession = SSHTerminalConnectSession(registry: registry)
            let profile = SSHTerminalProfile(host: "dev.example", username: "alex")
            let folder = "/repo-a"
            connectSession.connectedProfile = profile
            connectSession.folder = folder
            connectSession.showsTerminal = true

            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            var made: [MockVoiceSession] = []
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring
            )

            let channel1 = try SSHTerminalChannel()
            channel1.opened(TerminalConnectionFixture())
            channel1.event(.data(Data("\u{1b}[?2004h$ ".utf8)))
            let dictation1 = SSHTerminalDictation(manager: manager, draftStore: store)
            let vc1 = SSHTerminalViewController(
                channel: channel1,
                reconnect: {},
                editHost: {},
                hostLabel: "alex@mac-studio",
                session: connectSession,
                dictation: dictation1
            )
            let nav = UINavigationController(rootViewController: UIViewController())
            let window1 = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            window1.rootViewController = nav
            window1.makeKeyAndVisible()
            nav.pushViewController(vc1, animated: false)
            nav.view.layoutIfNeeded()
            vc1.view.layoutIfNeeded()
            #expect(await waitForMainActorCondition { channel1.hasScreen })
            let queue1 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel1, profile: profile, folder: folder, queue: queue1))
            defer {
                dictation1.release()
                registry.closeAll(reason: "done")
                hideTestWindow(window1)
                window1.rootViewController = nil
            }

            // 1. Dictate a waiting draft on host/folder.
            await dictation1.toggle(connection: nil)
            let take = try #require(made.last)
            take.yieldEvent(.appendFinalTranscript("discard on disconnect back"))
            #expect(await waitForMainActorCondition { dictation1.bubbleState?.text == "discard on disconnect back" })
            await dictation1.toggle(connection: nil)
            #expect(dictation1.bubbleState?.mode == .review)

            // 2. Disconnect drops the channel from the registry, but the screen is still up.
            channel1.close(reason: "Closed by you.")
            queue1.finish()
            #expect(await waitForMainActorCondition { !registry.holds(channel1) })
            #expect(channel1.hasScreen)
            #expect(dictation1.bubbleState?.text == "discard on disconnect back", "draft stays while disconnected screen is still shown")

            // 3. Popping Back through UINavigationController clears `hasScreen` and the draft.
            _ = nav.popViewController(animated: false)
            nav.view.layoutIfNeeded()
            #expect(await waitForMainActorCondition { !channel1.hasScreen && store.draftsByPane.isEmpty })

            // 4. Opening a fresh terminal to the exact same host/folder shows nothing.
            let freshSession = SSHTerminalConnectSession(registry: registry)
            freshSession.connectedProfile = profile
            freshSession.folder = folder
            freshSession.showsTerminal = true
            let channel2 = try SSHTerminalChannel()
            channel2.opened(TerminalConnectionFixture())
            channel2.event(.data(Data("\u{1b}[?2004h$ ".utf8)))
            let dictation2 = SSHTerminalDictation(manager: manager, draftStore: store)
            let vc2 = SSHTerminalViewController(
                channel: channel2,
                reconnect: {},
                editHost: {},
                hostLabel: "alex@mac-studio",
                session: freshSession,
                dictation: dictation2
            )
            nav.pushViewController(vc2, animated: false)
            nav.view.layoutIfNeeded()
            #expect(await waitForMainActorCondition { channel2.hasScreen })
            let queue2 = SSHTerminalEventQueue()
            #expect(registry.adopt(channel2, profile: profile, folder: folder, queue: queue2))
            vc2.setNeedsUpdateProperties()
            vc2.updatePropertiesIfNeeded()
            #expect(dictation2.bubbleState == nil, "fresh terminal to same host/folder shows nothing after Disconnect + Back")

            // 5. Disconnect + Back while the final pass is still running drops the
            //    orphaned draft on settle and ends composerGeneration.
            await dictation2.toggle(connection: nil)
            let take2 = try #require(made.last)
            var finishContinuation: CheckedContinuation<Void, Never>?
            take2.stopHandler = {
                await withCheckedContinuation { continuation in
                    finishContinuation = continuation
                }
                take2.finishEvents()
            }
            take2.yieldEvent(.appendFinalTranscript("orphaned after disconnect back"))
            #expect(await waitForMainActorCondition { dictation2.bubbleState?.text == "orphaned after disconnect back" })
            let stopTask = Task { await dictation2.toggle(connection: nil) }
            #expect(await waitForMainActorCondition { manager.isProcessing && finishContinuation != nil })
            channel2.close(reason: "Closed by you.")
            queue2.finish()
            #expect(await waitForMainActorCondition { !registry.holds(channel2) })
            _ = nav.popViewController(animated: false)
            nav.view.layoutIfNeeded()
            #expect(await waitForMainActorCondition { !channel2.hasScreen })
            finishContinuation?.resume()
            await stopTask.value
            #expect(await waitForMainActorCondition { store.activeTake == nil && manager._testComposerOwner == nil })
            #expect(store.draftsByPane.isEmpty, "final pass settling after Disconnect + Back drops the orphaned draft")
        }
    }

    /// Locking the device sets `isViewed` false while `hasScreen` stays true:
    /// a background close after 25 s keeps the on-screen terminal's waiting draft,
    /// clears off-screen terminals' drafts, and a non-ended drop off-screen clears too.
    @Test func backgroundCloseKeepsOnScreenDraftAndClearsOffScreenDraft() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            let tasks = FakeBackgroundTasks()
            tasks.denies = true
            let registry = SSHTerminalRegistry(
                backgroundTasks: tasks,
                sleep: { _ in },
                dictationDraftStore: store
            )
            let profileOnScreen = SSHTerminalProfile(host: "screen.example", username: "alex")
            let profileOffScreen = SSHTerminalProfile(host: "hidden.example", username: "alex")
            let profileDropped = SSHTerminalProfile(host: "drop.example", username: "alex")
            let idOnScreen = SSHTerminalIdentity(profileID: profileOnScreen.id, folder: nil)
            let idOffScreen = SSHTerminalIdentity(profileID: profileOffScreen.id, folder: nil)
            let idDropped = SSHTerminalIdentity(profileID: profileDropped.id, folder: nil)

            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            var made: [MockVoiceSession] = []
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                noticeEnvironment: .neverExpiring
            )

            let onScreenSession = SSHTerminalConnectSession(registry: registry)
            onScreenSession.connectedProfile = profileOnScreen
            onScreenSession.showsTerminal = true
            let dictationOnScreen = SSHTerminalDictation(manager: manager, draftStore: store)
            let (window, vc, channelOnScreen, _) = try hostedTerminal(
                dictation: dictationOnScreen,
                bracketedPaste: true,
                session: onScreenSession
            )
            #expect(await waitForMainActorCondition { channelOnScreen.hasScreen })
            // Simulate locked device: scene inactive -> `isViewed == false`, `hasScreen == true`.
            channelOnScreen.isViewed = false
            let queueOnScreen = SSHTerminalEventQueue()
            #expect(registry.adopt(channelOnScreen, profile: profileOnScreen, queue: queueOnScreen))

            let channelOffScreen = try SSHTerminalChannel()
            channelOffScreen.opened(TerminalConnectionFixture())
            let queueOffScreen = SSHTerminalEventQueue()
            #expect(registry.adopt(channelOffScreen, profile: profileOffScreen, queue: queueOffScreen))
            #expect(!channelOffScreen.hasScreen)

            defer {
                dictationOnScreen.release()
                registry.closeAll(reason: "done")
                queueOnScreen.finish()
                queueOffScreen.finish()
                window.rootViewController = nil
                window.isHidden = true
            }

            // Seed waiting review drafts on both terminals.
            store.setDraft("on-screen draft", for: SSHTerminalDictationPaneKey(identity: idOnScreen))
            store.setDraft("off-screen draft", for: SSHTerminalDictationPaneKey(identity: idOffScreen))
            vc.setNeedsUpdateProperties()
            vc.updatePropertiesIfNeeded()
            #expect(dictationOnScreen.bubbleState?.text == "on-screen draft")

            // Background grace expires (`tasks.denies = true` runs `closeAllForBackground()` immediately).
            registry.appDidEnterBackground()
            #expect(channelOnScreen.closedForBackground)
            #expect(channelOffScreen.closedForBackground)
            #expect(store.draft(for: SSHTerminalDictationPaneKey(identity: idOnScreen)) == "on-screen draft", "hosted terminal draft survives background close even when isViewed is false")
            #expect(store.draft(for: SSHTerminalDictationPaneKey(identity: idOffScreen)).isEmpty, "off-screen terminal draft is cleared on background close")

            // Non-ended network drop while off-screen (`!channel.hasScreen`) also clears its draft.
            registry.appDidBecomeActive()
            let channelDropped = try SSHTerminalChannel()
            channelDropped.opened(TerminalConnectionFixture())
            let queueDropped = SSHTerminalEventQueue()
            #expect(registry.adopt(channelDropped, profile: profileDropped, queue: queueDropped))
            store.setDraft("dropped off-screen", for: SSHTerminalDictationPaneKey(identity: idDropped))
            channelDropped.close(reason: "Network dropped")
            queueDropped.finish()
            #expect(await waitForMainActorCondition { !registry.holds(channelDropped) })
            #expect(store.draft(for: SSHTerminalDictationPaneKey(identity: idDropped)).isEmpty, "non-ended drop while off-screen clears waiting draft")
        }
    }

    /// A take that finishes on its own (interruption / length limit / engine loss)
    /// settles `activeTake` and ends `composerGeneration` after Back by observing
    /// `manager.state` returning to idle, without needing a manual Stop tap.
    @Test func autoFinishedTakeSettlesAndEndsComposerGenerationAfterBack() async throws {
        try await withStoredEngine("onDevice") {
            let store = SSHTerminalDictationDraftStore()
            let systemEvents = NotificationCenter()
            var made: [MockVoiceSession] = []
            let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
            provider.makeSessionHandler = { _, _ in
                let session = MockVoiceSession()
                made.append(session)
                return session
            }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: MockVoiceInputSystemAccess(),
                systemEvents: systemEvents,
                noticeEnvironment: .neverExpiring
            )

            let identity = SSHTerminalIdentity(profileID: UUID(), folder: "/repo-auto")
            let dictation = SSHTerminalDictation(manager: manager, draftStore: store)
            let (window, vc, channel, _) = try hostedTerminal(
                dictation: dictation,
                bracketedPaste: true,
                terminalIdentity: identity
            )
            defer {
                dictation.release()
                channel.close(reason: "done")
                window.rootViewController = nil
                window.isHidden = true
            }

            await dictation.toggle(connection: nil)
            let session = try #require(made.last)
            var finishContinuation: CheckedContinuation<Void, Never>?
            session.stopHandler = {
                await withCheckedContinuation { continuation in
                    finishContinuation = continuation
                }
                session.finishEvents()
            }
            session.yieldEvent(.appendFinalTranscript("auto finished after back"))
            #expect(await waitForMainActorCondition { dictation.bubbleState?.text == "auto finished after back" })
            #expect(manager._testComposerOwner != nil)

            // Trigger an audio-session interruption so the take finishes on its own (no Stop tap).
            systemEvents.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
            #expect(await waitForMainActorCondition { manager.isProcessing && finishContinuation != nil })

            // Leave the screen (Back) while the auto-finish is still processing.
            dictation.release()
            #expect(store.activeTake?.pendingEndGeneration != nil)

            // Let the auto-finish complete; observation of `manager.state` returning
            // to `.idle` must clear `activeTake` and end the composer generation.
            finishContinuation?.resume()
            #expect(await waitForMainActorCondition { store.activeTake == nil && manager._testComposerOwner == nil })
            #expect(dictation.bubbleState?.mode == .review)
            #expect(dictation.bubbleState?.text == "auto finished after back")
            _ = vc
        }
    }

    @Test func bubbleHeightGrowsSnappedToWholeLinesScrollsAndFlashesIndicatorsInReview() {
        let colors = ComposerThemeColors(palette: ThemeID.dark.palette)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIView(frame: window.bounds)
        window.addSubview(host)

        let bubble = SSHTerminalDictationTailView()
        host.addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            bubble.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            bubble.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -8),
        ])
        window.makeKeyAndVisible()

        let availableHeight: CGFloat = 650

        bubble.apply(
            state: .init(mode: .listening, text: "hello", draft: .volatileTail(suffixLength: 5), finalPass: nil),
            colors: colors,
            availableTerminalHeight: availableHeight
        )
        host.layoutIfNeeded()
        let oneLineHeight = bubble.textView.bounds.height
        #expect(!bubble.textView.isScrollEnabled, "one line does not scroll")

        let threeLinesText = "Check the logs on the build host and compare the networking module symbols against the last release tag before we merge"
        bubble.apply(
            state: .init(mode: .listening, text: threeLinesText, draft: .volatileTail(suffixLength: 15), finalPass: nil),
            colors: colors,
            availableTerminalHeight: availableHeight
        )
        host.layoutIfNeeded()
        let threeLinesHeight = bubble.textView.bounds.height
        #expect(threeLinesHeight > oneLineHeight, "bubble grows as text wraps onto more lines")
        #expect(!bubble.textView.isScrollEnabled, "three lines still fit without scrolling")

        let longTake = Array(repeating: "The nightly build log shows a duplicate symbol in the networking module across both targets.", count: 14).joined(separator: " ")
        bubble.apply(
            state: .init(mode: .listening, text: longTake, draft: .volatileTail(suffixLength: 20), finalPass: nil),
            colors: colors,
            availableTerminalHeight: availableHeight
        )
        host.layoutIfNeeded()
        let maxHeight = bubble.textView.bounds.height
        #expect(maxHeight > threeLinesHeight, "bubble keeps growing up to its max height")
        #expect(bubble.bounds.height <= availableHeight * 0.45, "bubble stays near 40% of visible terminal height")
        #expect(bubble.textView.isScrollEnabled, "past its maximum height, the text view scrolls internally")
        #expect(bubble.textView.contentOffset.y > 0, "live bubble scrolls to keep the newest words visible")

        // Entering review on overflowing text flashes scroll indicators, shows soft bottom fade,
        // and exposes 44x44 Dismiss + neutral Send/Copy.
        bubble.apply(
            state: .init(mode: .review, text: longTake, draft: .none, finalPass: nil),
            colors: colors,
            availableTerminalHeight: availableHeight
        )
        bubble.textView.setContentOffset(.zero, animated: false)
        host.layoutIfNeeded()
        #expect(bubble.scrollIndicatorFlashCount > 0, "entering review flashes scroll indicators when scrollable")
        #expect(bubble.showsBottomTextFade, "overflowing text scrolled above bottom shows soft bottom fade")
        #expect(bubble.dismissButton.bounds.width >= 44 && bubble.dismissButton.bounds.height >= 44)
        #expect(bubble.insertButton.configuration?.baseBackgroundColor == colors.blue, "Insert is the accent button")
        #expect(bubble.sendButton.configuration?.baseBackgroundColor == colors.comment, "Send uses neutral style")
        #expect(bubble.copyButton.configuration?.baseBackgroundColor == colors.comment, "Copy uses neutral style")
        #expect(bubble.finalPassNotice.accessibilityIdentifier == "sshTerminal.dictation.finalPass")
        #expect(DictationFinalPassNoticeRowView(identifierPrefix: "composer.dictation.finalPass").accessibilityIdentifier == nil)

        // Finishing state uses muted comment-colored waveform and no UIActivityIndicatorView.
        bubble.apply(
            state: .init(mode: .processing, text: threeLinesText, draft: .none, finalPass: nil),
            colors: colors,
            availableTerminalHeight: availableHeight
        )
        host.layoutIfNeeded()
        #expect(bubble.waveformIcon.tintColor == colors.comment, "finishing tints waveform in muted comment color")
        func hasSpinner(_ view: UIView) -> Bool {
            view is UIActivityIndicatorView || view.subviews.contains(where: hasSpinner)
        }
        #expect(!hasSpinner(bubble), "bubble contains no spinner")

        // Tight viewport (landscape + keyboard): review text uses full row height beside 44pt ×
        // (no blank gap), fades when more text follows, and keeps actionRow outside bubbleScrollView.
        let tightMetrics = SSHTerminalDictationTailView.textLayoutMetrics(
            measuredTextHeight: 300,
            lineHeight: 20.287,
            verticalInsets: 4,
            availableTerminalHeight: 140,
            chromeHeight: 132,
            lineFragmentBottoms: (1...10).map { CGFloat($0) * 22 },
            topInset: 2,
            minimumRowHeight: 44
        )
        #expect(tightMetrics.maxHeight == 46, "review text uses full 44pt row height (2 whole lines, no blank gap beside ×)")
        #expect(tightMetrics.isScrollEnabled)

        let tightOneLineMetrics = SSHTerminalDictationTailView.textLayoutMetrics(
            measuredTextHeight: 300,
            lineHeight: 20.287,
            verticalInsets: 4,
            availableTerminalHeight: 140,
            chromeHeight: 132,
            lineFragmentBottoms: (1...10).map { CGFloat($0) * 52 },
            topInset: 2,
            minimumRowHeight: 44
        )
        #expect(
            tightOneLineMetrics.maxHeight > 54 && tightOneLineMetrics.maxHeight < 106,
            "AX XL 1-line case does not trim to 1 whole line so the next line peeks under the fade"
        )
        #expect(tightOneLineMetrics.isScrollEnabled)

        let topBound = bubble.topAnchor.constraint(greaterThanOrEqualTo: host.topAnchor, constant: 8)
        topBound.isActive = true
        host.frame = CGRect(x: 0, y: 0, width: 393, height: 140)
        bubble.apply(
            state: .init(mode: .review, text: longTake, draft: .none, finalPass: nil),
            colors: colors,
            availableTerminalHeight: 140
        )
        bubble.textView.setContentOffset(.zero, animated: false)
        host.layoutIfNeeded()
        #expect(bubble.bounds.height <= 124.5, "overlay top/bottom bounds cap bubble at terminalHeight - 16 pt")
        #expect(bubble.showsBottomTextFade, "short/1-line overflowing review text still shows soft bottom fade")
        #expect(!bubble.insertButton.isDescendant(of: bubble.bubbleScrollView), "actionRow lives outside bubbleScrollView so Insert/Send/Copy stay visible")
        topBound.isActive = false
        host.frame = window.bounds

        let reviewMetrics = SSHTerminalDictationTailView.textLayoutMetrics(
            measuredTextHeight: 300,
            lineHeight: 20.287,
            verticalInsets: 4,
            availableTerminalHeight: 740,
            chromeHeight: 132,
            lineFragmentBottoms: (1...12).map { CGFloat($0) * 22 },
            topInset: 2
        )
        #expect(reviewMetrics.height == 156, "review snaps cleanly to line 7 bottom (2 + 154) so line 8 never peeks in")
        #expect(reviewMetrics.isScrollEnabled)
    }

    @Test func finalPassMarksComeFromSharedRendererAndVoiceOverReadsDiffOnce() throws {
        let colors = ComposerThemeColors(palette: ThemeID.dark.palette)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIView(frame: window.bounds)
        window.addSubview(host)

        let bubble = SSHTerminalDictationTailView()
        host.addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            bubble.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            bubble.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -8),
        ])
        window.makeKeyAndVisible()

        let live = "okay the blinker failed on Prius."
        let final = "Okay, the linker failed on Priya."
        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        let state = VoiceFinalPassState(
            take: VoiceCaptureTakeIdentity(requestID: 1, composerGeneration: 1),
            source: SSHTerminalDictation.owner.rawValue,
            textPrefix: "",
            diff: diff,
            phase: .landing,
            takeTelemetry: nil
        )

        bubble.apply(
            state: .init(mode: .review, text: final, draft: .none, finalPass: state),
            colors: colors,
            availableTerminalHeight: 650
        )
        host.layoutIfNeeded()

        // Same marks API the composer tests use.
        let expectedMarks = ComposerShared.finalPassMarks(
            state,
            colors: colors,
            traitCollection: bubble.traitCollection,
            usesCommandPrefixMode: false
        )
        #expect(bubble.lastAppliedFinalPassMarks == expectedMarks)
        #expect(bubble.lastAppliedFinalPassMarks?.wordRanges == state.marks.wordRanges)
        #expect(bubble.lastAppliedFinalPassMarks?.quietRanges == state.marks.quietRanges)
        #expect(bubble.removalOverlay.chipTexts == state.marks.removed.map(\.text))
        #expect(bubble.removalOverlay.visibleChipCount == state.marks.removed.count)

        // VoiceOver reads the diff once via spokenText, with accessibilityValue suppressed.
        #expect(bubble.textView.accessibilityLabel == state.marks.spokenText)
        #expect(bubble.textView.accessibilityValue == nil)

        // Settled notice exposes >= 44x44 Show and Undo hit targets.
        let settled = VoiceFinalPassState(
            take: state.take,
            source: state.source,
            textPrefix: "",
            diff: diff,
            phase: .settled,
            takeTelemetry: nil
        )
        bubble.apply(
            state: .init(mode: .review, text: final, draft: .none, finalPass: settled),
            colors: colors,
            availableTerminalHeight: 650
        )
        host.layoutIfNeeded()
        #expect(bubble.finalPassShowButton.bounds.width >= 44 && bubble.finalPassShowButton.bounds.height >= 44)
        #expect(bubble.finalPassUndoButton.bounds.width >= 44 && bubble.finalPassUndoButton.bounds.height >= 44)
    }

    @Test func everyStartFollowsTheEnginePreferenceAsItIsThen() async throws {
        let rig = rig()
        for (stored, expected) in [("remote", AppPreferences.Voice.EngineMode.remote), ("onDevice", .onDevice), ("remote", .remote)] {
            await withStoredEngine(stored) {
                await rig.dictation.toggle(connection: nil)
                #expect(rig.manager.engineSelection.mode == expected, "a take started with \(stored) stored")
                if rig.manager.isRecording { await rig.dictation.toggle(connection: nil) }
                #expect(await waitForMainActorCondition { rig.manager.state == .idle || rig.manager.state.isError })
            }
        }
        rig.dictation.release()
    }

    @Test func terminalMicUsesLiveFirstResponderKeyboardOverStaleStoredChinese() async throws {
        let originalKeyboard = UserDefaults.standard.object(forKey: keyboardKey)
        defer {
            if let originalKeyboard {
                UserDefaults.standard.set(originalKeyboard, forKey: keyboardKey)
            } else {
                UserDefaults.standard.removeObject(forKey: keyboardKey)
            }
        }

        try await withStoredEngine("onDevice") {
            AppPreferences.Keyboard.save("zh-Hans")
            #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
            let host = UIViewController()
            let terminalField = StubTerminalKeyboardField(language: "en-US")
            terminalField.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
            host.view.addSubview(terminalField)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                terminalField.resignFirstResponder()
                hideTestWindow(window)
                window.rootViewController = nil
            }

            #expect(terminalField.becomeFirstResponder())
            let rig = rig()
            await rig.dictation.toggle(connection: nil, responder: terminalField)

            #expect(rig.dictation.presentation.isRecording)
            #expect(rig.provider.lastRequest?.locale.language.languageCode?.identifier == "en")
            #expect(rig.manager.activeLanguageLabel == "EN")
            #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
            await rig.dictation.toggle(connection: nil, responder: terminalField)
            rig.dictation.release()
        }
    }

    @Test func terminalMicWhenUnfocusedUsesStoredLanguageRefreshedByObservers() async throws {
        let originalKeyboard = UserDefaults.standard.object(forKey: keyboardKey)
        defer {
            if let originalKeyboard {
                UserDefaults.standard.set(originalKeyboard, forKey: keyboardKey)
            } else {
                UserDefaults.standard.removeObject(forKey: keyboardKey)
            }
        }

        try await withStoredEngine("onDevice") {
            AppPreferences.Keyboard.save("zh-Hans")
            #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
            let host = UIViewController()
            let focusedEnglish = StubTerminalKeyboardField(language: "en-US")
            focusedEnglish.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
            let unfocusedTerminal = StubTerminalKeyboardField(language: "zh-Hans")
            unfocusedTerminal.frame = CGRect(x: 0, y: 60, width: 300, height: 44)
            host.view.addSubview(focusedEnglish)
            host.view.addSubview(unfocusedTerminal)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                focusedEnglish.resignFirstResponder()
                unfocusedTerminal.resignFirstResponder()
                hideTestWindow(window)
                window.rootViewController = nil
            }

            // Focus with English keyboard refreshes stored language; then blur.
            #expect(focusedEnglish.becomeFirstResponder())
            KeyboardLanguageResolver.shared.observe(responder: focusedEnglish)
            #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
            focusedEnglish.resignFirstResponder()
            #expect(!focusedEnglish.isFirstResponder)
            #expect(!unfocusedTerminal.isFirstResponder)

            // Even though the unfocused terminal field stubs zh-Hans, the unfocused
            // terminal mic tap must use the stored en-US and never save the unfocused mode.
            let rig = rig()
            await rig.dictation.toggle(connection: nil, responder: unfocusedTerminal)

            #expect(rig.dictation.presentation.isRecording)
            #expect(rig.provider.lastRequest?.locale.language.languageCode?.identifier == "en")
            #expect(rig.manager.activeLanguageLabel == "EN")
            #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
            await rig.dictation.toggle(connection: nil, responder: unfocusedTerminal)
            rig.dictation.release()
        }
    }
}

private final class StubTerminalInputMode: UITextInputMode {
    private let language: String?

    init(language: String?) {
        self.language = language
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var primaryLanguage: String? { language }
}

private final class StubTerminalKeyboardField: UITextView {
    private let stubbedMode: UITextInputMode?

    init(language: String?) {
        self.stubbedMode = language.map { StubTerminalInputMode(language: $0) }
        super.init(frame: .zero, textContainer: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var textInputMode: UITextInputMode? { stubbedMode }
}

private extension VoiceInputManager.State {
    var isError: Bool {
        if case .error = self { return true }
        return false
    }
}
