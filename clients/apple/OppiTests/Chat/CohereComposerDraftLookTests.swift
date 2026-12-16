import AVFoundation
import DictationCore
import Foundation
import Testing
import UIKit
@testable import Oppi

/// How a running take's words paint in the composer: Cohere's whole take as secondary
/// text with no box, Apple's volatile tail as blue with its box.
@Suite("Dictation take draft look")
@MainActor
struct CohereComposerDraftLookTests {
    @Test("A Cohere take's inserted words are secondary grey with no box, then solid with the final-pass marks")
    func cohereTakePaintsWholeTakeSecondaryThenSettles() async throws {
        let prefix = "Note: "
        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        let (manager, session) = try await makeRecordingManager(engine: .cohere, textPrefix: prefix)
        session.yieldEvent(.replaceFinalTranscript(
            live,
            committedText: "the sim pool was",
            activeText: "locked"
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == live })
        manager.typewriterAnimator.commitCurrentAnimation()

        let colors = ComposerThemeColors.placeholder
        let paint = ComposerShared.draftPaint(
            manager: manager,
            owner: .inlineComposer,
            currentText: prefix + live
        )
        #expect(paint.isWholeTake, "Cohere paints its whole inserted range as one draft")
        #expect(paint.suffixLength == live.count)
        #expect(manager.currentWholeTakeDraftSuffixLength == live.count)
        #expect(paint.foregroundColor(colors).isEqual(colors.fgDim), "The take is secondary grey")
        #expect(paint.backgroundColor(colors).isEqual(UIColor.clear), "The take has no background box")

        let textView = PastableUITextView()
        let font = UIFont.systemFont(ofSize: 17)
        textView.applyStyledText(
            prefix + live,
            font: font,
            baseColor: colors.fg,
            volatileSuffixLength: paint.suffixLength,
            volatileColor: paint.foregroundColor(colors),
            volatileBackgroundColor: paint.backgroundColor(colors)
        )
        let liveText = (prefix + live) as NSString
        #expect(color(in: textView, at: 0)?.isEqual(colors.fg) == true, "Text before the take keeps its normal style")
        for location in [prefix.count, liveText.length - 1] {
            #expect(color(in: textView, at: location)?.isEqual(colors.fgDim) == true, "The take's words are secondary grey")
            #expect(background(in: textView, at: location)?.isEqual(UIColor.clear) == true, "The take has no background box")
        }

        let edited = prefix + live + ", please"
        #expect(
            ComposerShared.draftPaint(manager: manager, owner: .inlineComposer, currentText: edited) == .none,
            "An edited field never paints the person's own words as the take's draft"
        )

        session.stopHandler = { @MainActor [weak session] in
            session?.yieldEvent(.replaceFinalTranscript(final, snap: true, committedText: final, activeText: ""))
            session?.finishEvents()
        }
        #expect(await manager.stopRecording() == final)

        let settled = ComposerShared.draftPaint(
            manager: manager,
            owner: .inlineComposer,
            currentText: prefix + final
        )
        #expect(settled == .none, "The final pass ends the whole-take draft")
        #expect(manager.currentWholeTakeDraftSuffixLength == 0)

        let finalPass = try #require(manager.currentComposerFinalPass)
        #expect(finalPass.phase == .landing)
        let finalText = prefix + final
        let finalPassMarks = ComposerShared.finalPassMarks(
            finalPass,
            colors: colors,
            traitCollection: UITraitCollection.current
        )
        textView.applyStyledText(
            finalText,
            font: font,
            baseColor: colors.fg,
            volatileSuffixLength: settled.suffixLength,
            volatileColor: settled.foregroundColor(colors),
            volatileBackgroundColor: settled.backgroundColor(colors),
            finalPassMarks: finalPassMarks
        )

        let nsFinal = finalText as NSString
        let unchangedRun = nsFinal.range(of: "was locked")
        #expect(unchangedRun.location != NSNotFound)
        for location in [unchangedRun.location, NSMaxRange(unchangedRun) - 1] {
            #expect(color(in: textView, at: location)?.isEqual(colors.fg) == true, "The take's unchanged text turns solid")
        }
        for location in 0..<nsFinal.length {
            #expect(color(in: textView, at: location)?.isEqual(colors.fgDim) != true, "No part stays secondary grey")
        }
        let changedWord = nsFinal.range(of: "sim-pool")
        #expect(changedWord.location != NSNotFound)
        #expect(
            textView.textStorage.attribute(.underlineStyle, at: changedWord.location, effectiveRange: nil) != nil,
            "The final pass's changed word keeps its existing animation mark"
        )
        #expect(
            textView.textStorage.attribute(.backgroundColor, at: changedWord.location, effectiveRange: nil) != nil,
            "The final pass fills the changed word as it lands"
        )
    }

    @Test("A pause pass turns only the finished segment solid and marks its changed words")
    func pausePassSettlesTheFinishedSegmentAndMarksItsChanges() async throws {
        let prefix = "Note: "
        let live = "the sim pool was locked"
        let revised = "The sim-pool was locked."
        let (manager, session) = try await makeRecordingManager(engine: .cohere, textPrefix: prefix)
        session.yieldEvent(.replaceFinalTranscript(
            revised,
            committedText: revised,
            activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == revised })
        session.yieldEvent(.pausePass(DictationRevision(
            liveText: live,
            revisedText: revised,
            characterStart: 0,
            characterSettledPrefix: revised.count,
            in: revised,
            durationMs: 140
        )))
        #expect(await waitForMainActorCondition { manager.currentComposerPausePass != nil })

        // The next segment's live words append after the revised segment and stay draft.
        let tail = " and then"
        session.yieldEvent(.replaceFinalTranscript(
            revised + tail,
            committedText: revised,
            activeText: "and then"
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == revised + tail })
        #expect(manager.currentWholeTakeDraftSuffixLength == tail.count,
                "only words after the finished segment stay draft")

        let colors = ComposerThemeColors.placeholder
        let paint = ComposerShared.draftPaint(
            manager: manager,
            owner: .inlineComposer,
            currentText: prefix + revised + tail
        )
        #expect(paint.isWholeTake)
        #expect(paint.suffixLength == tail.count)

        let pausePass = try #require(ComposerShared.pausePass(
            manager,
            owner: .inlineComposer,
            currentText: prefix + revised + tail
        ))
        let marks = try #require(ComposerShared.pausePassMarks(
            pausePass,
            colors: colors,
            traitCollection: UITraitCollection.current
        ))
        let textView = PastableUITextView()
        let text = prefix + revised + tail
        textView.applyStyledText(
            text,
            font: UIFont.systemFont(ofSize: 17),
            baseColor: colors.fg,
            volatileSuffixLength: paint.suffixLength,
            volatileColor: paint.foregroundColor(colors),
            volatileBackgroundColor: paint.backgroundColor(colors),
            finalPassMarks: marks
        )
        let nsText = text as NSString
        let changed = nsText.range(of: "sim-pool")
        #expect(changed.location != NSNotFound)
        #expect(
            textView.textStorage.attribute(.underlineStyle, at: changed.location, effectiveRange: nil) != nil,
            "the pause pass reuses the final pass's changed-word mark"
        )
        let unchanged = nsText.range(of: "was")
        #expect(unchanged.location != NSNotFound)
        #expect(color(in: textView, at: unchanged.location)?.isEqual(colors.fg) == true,
                "the finished segment turns solid")
        let tailStart = nsText.length - tail.count
        #expect(color(in: textView, at: tailStart)?.isEqual(colors.fgDim) == true,
                "words after the finished segment stay the draft's secondary grey")

        // An edit or send clears the final pass and the pause pass animation with it.
        manager.clearFinalPass()
        #expect(manager.currentComposerPausePass == nil)

        await manager.cancelRecording()
    }

    @Test("Apple's take keeps its blue box on only the volatile tail")
    func appleTakeKeepsTheBlueVolatileTailBox() async throws {
        let prefix = "Note: "
        let live = "the sim pool"
        let (manager, session) = try await makeRecordingManager(engine: .classicDictation, textPrefix: prefix)
        session.yieldEvent(.replaceFinalTranscript(
            live,
            committedText: "the sim",
            activeText: "pool"
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == live })
        manager.typewriterAnimator.commitCurrentAnimation()

        let colors = ComposerThemeColors.placeholder
        let paint = ComposerShared.draftPaint(
            manager: manager,
            owner: .inlineComposer,
            currentText: prefix + live
        )
        #expect(manager.takeDraftLook == .volatileSuffix)
        #expect(!paint.isWholeTake)
        #expect(paint.suffixLength == "pool".count)
        #expect(paint.foregroundColor(colors).isEqual(colors.blue), "Apple's tail keeps the accent blue")
        #expect(paint.backgroundColor(colors).isEqual(colors.blue.withAlphaComponent(0.20)), "Apple's tail keeps its box")

        let textView = PastableUITextView()
        textView.applyStyledText(
            prefix + live,
            font: UIFont.systemFont(ofSize: 17),
            baseColor: colors.fg,
            volatileSuffixLength: paint.suffixLength,
            volatileColor: paint.foregroundColor(colors),
            volatileBackgroundColor: paint.backgroundColor(colors)
        )
        let text = (prefix + live) as NSString
        #expect(color(in: textView, at: prefix.count)?.isEqual(colors.fg) == true, "Committed Apple words stay solid")
        #expect(background(in: textView, at: prefix.count) == nil, "Committed Apple words have no box")
        let tailStart = text.length - paint.suffixLength
        #expect(
            background(in: textView, at: tailStart)?.isEqual(colors.blue.withAlphaComponent(0.20)) == true,
            "Apple keeps the blue draft box on the tail that can still change"
        )

        await manager.cancelRecording()
    }

    @Test("An interrupted Cohere take whose final text did not change ends solid")
    func interruptedCohereTakeEndsSolidInTheAskCard() async throws {
        let live = "the sim pool was locked"
        let (manager, session) = makeManager(engine: .cohere)
        let stopEntered = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await stopEntered.open()
            await finishStop.wait()
            session?.yieldEvent(.replaceFinalTranscript(
                live, snap: true, committedText: live, activeText: ""
            ))
            session?.finishEvents()
        }
        let (sheet, window) = hostAskCard(manager: manager)
        defer { window.rootViewController = nil; window.isHidden = true }
        let input = try #require(Self.subview(identifier: "ask.input", in: sheet.view) as? UITextView)
        let mic = try #require(Self.subview(identifier: "ask.voiceInput", in: sheet.view) as? UIControl)

        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        session.yieldEvent(.replaceFinalTranscript(
            live, snap: true, committedText: live, activeText: ""
        ))
        #expect(await waitForMainActorCondition {
            sheet.updatePropertiesIfNeeded()
            return input.text == live
        })
        let colors = ComposerThemeColors.placeholder
        #expect(color(in: input, at: 0)?.isEqual(colors.fgDim) == true, "The live Cohere take paints as its draft")

        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        await stopEntered.wait()
        await finishStop.open()
        await loss.value
        #expect(await waitForMainActorCondition { manager.state == .idle })
        sheet.setNeedsUpdateProperties()
        sheet.updatePropertiesIfNeeded()

        #expect(input.text == live, "An unchanged final text keeps what the person saw")
        for location in 0..<(input.text as NSString).length {
            #expect(
                color(in: input, at: location)?.isEqual(colors.fgDim) != true,
                "The ended take leaves no secondary grey at \(location)"
            )
        }
    }

    private func makeManager(
        engine: VoiceInputManager.TranscriptionEngine
    ) -> (VoiceInputManager, MockVoiceSession) {
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(
            id: engine == .cohere ? .cohere : .appleClassicDictation,
            engine: engine
        )
        provider.makeSessionHandler = { _, _ in session }
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            isModelLoaded: { true },
            availableMemoryBytes: { 8_000_000_000 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            showsFinalPassChanges: { true }
        )
        manager.setEngineSelection(engine == .cohere
            ? .init(mode: .onDevice, onDeviceModel: .cohereNano)
            : .init(mode: .onDevice, onDeviceModel: .apple))
        return (manager, session)
    }

    private func makeRecordingManager(
        engine: VoiceInputManager.TranscriptionEngine,
        textPrefix: String
    ) async throws -> (VoiceInputManager, MockVoiceSession) {
        let (manager, session) = makeManager(engine: engine)
        try await manager.startRecording(
            keyboardLanguage: "en-US",
            source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            textPrefix: textPrefix
        )
        return (manager, session)
    }

    private func hostAskCard(
        manager: VoiceInputManager
    ) -> (AskCardExpandedViewController, UIWindow) {
        let request = AskRequest(
            id: "draft-look",
            sessionId: "session-1",
            questions: [AskQuestion(
                id: "approach",
                question: "What testing approach?",
                options: [AskOption(value: "unit", label: "Unit tests")],
                multiSelect: false
            )],
            allowCustom: true,
            timeout: nil
        )
        let sheet = AskCardExpandedViewController()
        sheet.voiceInputManager = manager
        sheet.apply(
            request: request,
            currentPage: 0,
            answers: [:],
            colors: .placeholder,
            reduceMotion: true
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = sheet
        window.makeKeyAndVisible()
        for _ in 0..<3 {
            sheet.view.setNeedsLayout()
            sheet.view.layoutIfNeeded()
        }
        return (sheet, window)
    }

    private static func allSubviews(in view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(allSubviews(in:))
    }

    private static func subview(identifier: String, in view: UIView) -> UIView? {
        allSubviews(in: view).first { $0.accessibilityIdentifier == identifier }
    }

    private func color(in textView: UITextView, at location: Int) -> UIColor? {
        textView.textStorage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? UIColor
    }

    private func background(in textView: UITextView, at location: Int) -> UIColor? {
        textView.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil) as? UIColor
    }
}
