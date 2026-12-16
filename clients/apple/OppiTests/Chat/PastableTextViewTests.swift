import Testing
import UIKit
@testable import Oppi

@Suite("composer input assistant")
@MainActor
struct ComposerInputAssistantTests {
    @Test(arguments: [true, false])
    func hidesShortcutBarGroupsInBothAutocorrectionModes(autocorrectionEnabled: Bool) {
        let textView = UITextView()
        let seededGroup = UIBarButtonItemGroup(
            barButtonItems: [UIBarButtonItem(barButtonSystemItem: .done, target: nil, action: nil)],
            representativeItem: nil
        )
        textView.inputAssistantItem.leadingBarButtonGroups = [seededGroup]
        textView.inputAssistantItem.trailingBarButtonGroups = [seededGroup]

        applyComposerInputTraits(to: textView, autocorrectionEnabled: autocorrectionEnabled)

        #expect(textView.inputAssistantItem.leadingBarButtonGroups.isEmpty)
        #expect(textView.inputAssistantItem.trailingBarButtonGroups.isEmpty)
        #expect(textView.textContentType == .none)
        if autocorrectionEnabled {
            #expect(textView.autocorrectionType == .default)
            #expect(textView.writingToolsBehavior == .complete)
        } else {
            #expect(textView.autocorrectionType == .no)
            #expect(textView.writingToolsBehavior == .none)
        }
    }
}

@Suite("inlineComposerHeight")
struct InlineComposerHeightTests {

    @Test func clampsToMinimumSingleLineHeight() {
        let height = inlineComposerHeight(
            rawContentHeight: 2,
            lineHeight: 20,
            verticalInsets: 8,
            maxLines: 10
        )
        #expect(height == 28)
    }

    @Test func preservesInRangeHeight() {
        let height = inlineComposerHeight(
            rawContentHeight: 64,
            lineHeight: 20,
            verticalInsets: 8,
            maxLines: 10
        )
        #expect(height == 64)
    }

    @Test func clampsToConfiguredMaxLines() {
        let height = inlineComposerHeight(
            rawContentHeight: 400,
            lineHeight: 20,
            verticalInsets: 8,
            maxLines: 3
        )
        #expect(height == 68) // (20 * 3) + 8
    }

    @Test func guardsInvalidMaxLinesAndInsets() {
        let height = inlineComposerHeight(
            rawContentHeight: 0,
            lineHeight: 20,
            verticalInsets: -100,
            maxLines: 0
        )
        #expect(height == 20) // falls back to 1 line, no negative inset
    }
}

@Suite("PastableUITextView styled text updates")
@MainActor
struct PastableUITextViewStyledTextTests {
    @Test func matchingPlainNativeEditDoesNotReassignAttributedText() {
        let textView = CountingPastableTextView()
        let font = UIFont.systemFont(ofSize: 17)
        textView.applyStyledText(
            "first",
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue
        )

        let editedText = "first\nsecond"
        textView.text = editedText
        textView.selectedRange = NSRange(location: (editedText as NSString).length, length: 0)
        let assignmentsBeforeRefresh = textView.attributedTextAssignments

        textView.applyStyledText(
            editedText,
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue
        )

        #expect(textView.attributedTextAssignments == assignmentsBeforeRefresh)
        #expect(textView.selectedRange.location == (editedText as NSString).length)
    }

    @Test func volatileTranscriptUpdateMutatesTextStorageWithoutReplacingAttributedText() {
        let textView = CountingPastableTextView()
        let font = UIFont.systemFont(ofSize: 17)
        textView.applyStyledText(
            "first",
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue
        )
        textView.selectedRange = NSRange(location: textView.textStorage.length, length: 0)
        let assignmentsBeforeRefresh = textView.attributedTextAssignments

        let updatedText = "first\nsecond"
        textView.applyStyledText(
            updatedText,
            font: font,
            baseColor: .label,
            volatileSuffixLength: 6,
            volatileColor: .systemBlue,
            volatileBackgroundColor: .systemBlue.withAlphaComponent(0.2)
        )

        #expect(textView.attributedTextAssignments == assignmentsBeforeRefresh)
        #expect(textView.text == updatedText)
        #expect(textView.selectedRange == NSRange(location: textView.textStorage.length, length: 0))
        let background = textView.textStorage.attribute(
            .backgroundColor,
            at: textView.textStorage.length - 1,
            effectiveRange: nil
        ) as? UIColor
        #expect(background?.isEqual(UIColor.systemBlue.withAlphaComponent(0.2)) == true)
    }

    @Test func minimalReplacementKeepsSharedEmojiAndSuffixOutsideEdit() {
        let replacement = PastableUITextView.minimalTextReplacement(
            current: "Say 👨‍👩‍👧 now please",
            incoming: "Say 👨‍👩‍👧 this please"
        )

        #expect(("Say 👨‍👩‍👧 now please" as NSString).substring(with: replacement.current) == "now")
        #expect(("Say 👨‍👩‍👧 this please" as NSString).substring(with: replacement.incoming) == "this")
    }

    @Test func minimalReplacementDistinguishesCanonicalRepresentationsInBothDirections() {
        let precomposed = "prefix \u{00E9} suffix"
        let decomposed = "prefix e\u{301} suffix"

        let toDecomposed = PastableUITextView.minimalTextReplacement(
            current: precomposed,
            incoming: decomposed
        )
        #expect((precomposed as NSString).substring(with: toDecomposed.current) == "\u{00E9}")
        #expect((decomposed as NSString).substring(with: toDecomposed.incoming) == "e\u{301}")

        let toPrecomposed = PastableUITextView.minimalTextReplacement(
            current: decomposed,
            incoming: precomposed
        )
        #expect((decomposed as NSString).substring(with: toPrecomposed.current) == "e\u{301}")
        #expect((precomposed as NSString).substring(with: toPrecomposed.incoming) == "\u{00E9}")
    }

    @Test func styledTextStoresExactCanonicalRepresentationBeforeStyling() {
        let textView = CountingPastableTextView()
        let font = UIFont.systemFont(ofSize: 17)
        let precomposed = "\u{00E9}"
        let decomposed = "e\u{301}"

        textView.applyStyledText(
            precomposed,
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue
        )
        textView.applyStyledText(
            decomposed,
            font: font,
            baseColor: .label,
            volatileSuffixLength: 1,
            volatileColor: .systemBlue,
            volatileBackgroundColor: .systemBlue.withAlphaComponent(0.2)
        )
        #expect(Array(textView.textStorage.string.utf16) == Array(decomposed.utf16))
        #expect(textView.textStorage.length == 2)
        #expect(textView.textStorage.attribute(.backgroundColor, at: 1, effectiveRange: nil) != nil)

        textView.applyStyledText(
            precomposed,
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue,
            finalPassMarks: .landing(words: [NSRange(location: 0, length: 1)])
        )
        #expect(Array(textView.textStorage.string.utf16) == Array(precomposed.utf16))
        #expect(textView.textStorage.length == 1)
        #expect(textView.textStorage.attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil)
    }

    @Test("A case or punctuation mark is a dotted underline with no fill; a changed word is filled")
    func quietMarkIsDottedWithoutFill() {
        let textView = PastableUITextView()
        let text = "Hello, there friend"
        let comma = (text as NSString).range(of: ",")
        let friend = (text as NSString).range(of: "friend")
        textView.applyStyledText(
            text,
            font: UIFont.systemFont(ofSize: 17),
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue,
            finalPassMarks: .landing(words: [friend], quiet: [comma])
        )
        let storage = textView.textStorage
        let quietUnderline = storage.attribute(.underlineStyle, at: comma.location, effectiveRange: nil) as? Int
        #expect(quietUnderline.map { NSUnderlineStyle(rawValue: $0).contains(.patternDot) } == true)
        #expect(storage.attribute(.backgroundColor, at: comma.location, effectiveRange: nil) == nil)
        let wordUnderline = storage.attribute(.underlineStyle, at: friend.location, effectiveRange: nil) as? Int
        #expect(wordUnderline.map { NSUnderlineStyle(rawValue: $0).contains(.patternDot) } == false)
        #expect(storage.attribute(.backgroundColor, at: friend.location, effectiveRange: nil) != nil)
        #expect(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil, "Unchanged text stays plain")
    }

    @Test func volatileSuffixRangeCountsUTF16WithEmojiAndCJK() {
        let font = UIFont.systemFont(ofSize: 17)
        let background = UIColor.systemBlue.withAlphaComponent(0.2)

        let emojiText = "hello 👍 我们去公园"
        let emojiSuffix = "👍 我们去公园"
        let emojiView = PastableUITextView()
        emojiView.applyStyledText(
            emojiText,
            font: font,
            baseColor: .label,
            volatileSuffixLength: emojiSuffix.utf16.count,
            volatileColor: .systemBlue,
            volatileBackgroundColor: background
        )
        let nsEmoji = emojiText as NSString
        let emojiStart = nsEmoji.length - emojiSuffix.utf16.count
        #expect(emojiStart == 6)
        #expect(emojiView.textStorage.attribute(.backgroundColor, at: emojiStart - 1, effectiveRange: nil) == nil)
        for location in emojiStart..<nsEmoji.length {
            let color = emojiView.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil) as? UIColor
            #expect(color?.isEqual(background) == true, "suffix UTF-16 unit \(location) is volatile")
        }

        let cjkText = "我们去公园测试"
        let cjkSuffix = "测试"
        let cjkView = PastableUITextView()
        cjkView.applyStyledText(
            cjkText,
            font: font,
            baseColor: .label,
            volatileSuffixLength: cjkSuffix.utf16.count,
            volatileColor: .systemBlue,
            volatileBackgroundColor: background
        )
        let nsCJK = cjkText as NSString
        let cjkStart = nsCJK.length - cjkSuffix.utf16.count
        #expect(cjkView.textStorage.attribute(.backgroundColor, at: cjkStart - 1, effectiveRange: nil) == nil)
        for location in cjkStart..<nsCJK.length {
            let color = cjkView.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil) as? UIColor
            #expect(color?.isEqual(background) == true, "CJK suffix unit \(location) is volatile")
        }
    }

    @Test func streamedUpdatesKeepTerminalCaretImmediatelyAndAfterDeferredCorrection() async {
        let textView = CountingPastableTextView()
        let font = UIFont.systemFont(ofSize: 17)
        textView.applyStyledText(
            "Start",
            font: font,
            baseColor: .label,
            volatileSuffixLength: 0,
            volatileColor: .systemBlue
        )
        textView.selectedRange = NSRange(location: textView.textStorage.length, length: 0)

        var observations: [(PastableUITextView.SelectionProbePhase, NSRange, Int)] = []
        textView.selectionProbeForTesting = { phase, selection, storageLength in
            observations.append((phase, selection, storageLength))
        }

        for transcript in ["Start streaming", "Start streaming more", "Start streaming more text"] {
            observations.removeAll()
            textView.applyStyledText(
                transcript,
                font: font,
                baseColor: .label,
                volatileSuffixLength: 4,
                volatileColor: .systemBlue
            )

            let expected = NSRange(location: (transcript as NSString).length, length: 0)
            #expect(observations.first?.0 == .immediate)
            #expect(observations.first?.1 == expected)
            #expect(observations.first?.2 == expected.location)

            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }

            #expect(observations.last?.0 == .deferred)
            #expect(observations.last?.1 == expected)
            #expect(observations.last?.2 == expected.location)
            #expect(textView.selectedRange == expected)
        }
    }

    private final class CountingPastableTextView: PastableUITextView {
        var attributedTextAssignments = 0

        override var attributedText: NSAttributedString! {
            get { super.attributedText }
            set {
                attributedTextAssignments += 1
                super.attributedText = newValue
            }
        }
    }
}

@Suite("inlineComposerShouldFastPathToMaxHeight")
struct InlineComposerFastPathTests {

    @Test func falseForShortText() {
        let shouldFastPath = inlineComposerShouldFastPathToMaxHeight(
            textLength: 280,
            containerWidth: 320,
            lineHeight: 20,
            maxLines: 8
        )
        #expect(shouldFastPath == false)
    }

    @Test func trueForVeryLongText() {
        let shouldFastPath = inlineComposerShouldFastPathToMaxHeight(
            textLength: 800,
            containerWidth: 320,
            lineHeight: 20,
            maxLines: 8
        )
        #expect(shouldFastPath)
    }

    @Test func guardsInvalidInputs() {
        let small = inlineComposerShouldFastPathToMaxHeight(
            textLength: 39,
            containerWidth: 0,
            lineHeight: 0,
            maxLines: 0
        )
        let large = inlineComposerShouldFastPathToMaxHeight(
            textLength: 41,
            containerWidth: 0,
            lineHeight: 0,
            maxLines: 0
        )

        #expect(small == false)
        #expect(large)
    }

    @Test func handlesInfiniteWidthWithoutCrashing() {
        let shouldFastPath = inlineComposerShouldFastPathToMaxHeight(
            textLength: 500,
            containerWidth: .infinity,
            lineHeight: 20,
            maxLines: 8
        )
        #expect(shouldFastPath)
    }

    @Test func handlesHugeFiniteWidthWithoutIntegerOverflow() {
        let shouldFastPath = inlineComposerShouldFastPathToMaxHeight(
            textLength: 10_000,
            containerWidth: .greatestFiniteMagnitude,
            lineHeight: 20,
            maxLines: 8
        )
        #expect(shouldFastPath == false)
    }
}

@Suite("inline composer dictation follow")
@MainActor
struct InlineComposerDictationFollowTests {
    @Test func streamedTerminalTranscriptKeepsLastLineVisibleAfterEightLineClamp() async throws {
        let font = UIFont.systemFont(ofSize: 17)
        let (textView, window) = try makeClampedInlineComposerTextView(font: font)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let clampedHeight = textView.bounds.height

        let lines = (1...16).map { index in
            "Line \(index) of streamed dictation keeps newest words visible in the compact composer."
        }
        var transcript = ""
        for index in lines.indices {
            transcript = lines[0...index].joined(separator: "\n")
            applyInlineDictationTranscript(transcript, to: textView, font: font, scrollCaretToVisible: true)
            textView.superview?.layoutIfNeeded()
            await yieldMainQueueTurn()
        }

        #expect(textView.bounds.height <= clampedHeight + 0.5)
        #expect(textView.clipsToBounds)
        #expect(textView.isScrollEnabled)
        #expect(textView.textStorage.length == (transcript as NSString).length)
        #expect(textView.selectedRange == NSRange(location: textView.textStorage.length, length: 0))

        let followed = await waitForMainActorCondition {
            textView.layoutIfNeeded()
            return terminalLineIsVisible(in: textView)
        }
        #expect(followed, "\(inlineFollowDebugDescription(textView))")
    }

    @Test func streamedUpdateDoesNotFollowTailWhenCaretIsOffEnd() async throws {
        let font = UIFont.systemFont(ofSize: 17)
        let (textView, window) = try makeClampedInlineComposerTextView(font: font)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let prefix = (1...12).map { index in
            "Line \(index) of an already overflowing compact composer draft."
        }.joined(separator: "\n")
        applyInlineDictationTranscript(prefix, to: textView, font: font, scrollCaretToVisible: true)
        await yieldMainQueueTurn()
        textView.layoutIfNeeded()

        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.setContentOffset(.zero, animated: false)
        let offsetBefore = textView.contentOffset.y

        applyInlineDictationTranscript(
            prefix + "\nMore words after the user moved the caret.",
            to: textView,
            font: font,
            scrollCaretToVisible: true
        )
        await yieldMainQueueTurn()
        textView.layoutIfNeeded()

        #expect(textView.selectedRange == NSRange(location: 0, length: 0))
        #expect(abs(textView.contentOffset.y - offsetBefore) < 1)
        #expect(!terminalLineIsVisible(in: textView))
    }
}

@MainActor
private func makeClampedInlineComposerTextView(
    font: UIFont,
    width: CGFloat = 320,
    maxLines: Int = ComposerInputMetrics.inlineMaxLines
) throws -> (PastableUITextView, UIWindow) {
    let textView = PastableUITextView()
    textView.font = font
    textView.textColor = .label
    textView.backgroundColor = .clear
    textView.clipsToBounds = true
    textView.isScrollEnabled = true
    textView.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
    textView.textContainer.lineFragmentPadding = 0
    _ = textView.layoutManager

    let height = inlineComposerHeight(
        rawContentHeight: .greatestFiniteMagnitude,
        lineHeight: font.lineHeight,
        verticalInsets: textView.textContainerInset.top + textView.textContainerInset.bottom,
        maxLines: maxLines
    )
    textView.frame = CGRect(x: 0, y: 0, width: width, height: height)

    let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    let window = UIWindow(windowScene: scene)
    window.frame = textView.frame
    let host = UIViewController()
    host.view.frame = window.frame
    host.view.addSubview(textView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    host.view.layoutIfNeeded()
    return (textView, window)
}

private func applyInlineDictationTranscript(
    _ text: String,
    to textView: PastableUITextView,
    font: UIFont,
    scrollCaretToVisible: Bool
) {
    textView.applyStyledText(
        text,
        font: font,
        baseColor: .label,
        volatileSuffixLength: min(18, text.count),
        volatileColor: .systemBlue,
        volatileBackgroundColor: .systemBlue.withAlphaComponent(0.2),
        scrollCaretToVisible: scrollCaretToVisible
    )
}

@MainActor
private func terminalLineIsVisible(in textView: UITextView, slop: CGFloat = 2) -> Bool {
    let length = textView.textStorage.length
    guard length > 0, textView.bounds.height > 1 else { return false }
    textView.layoutManager.ensureLayout(for: textView.textContainer)
    let glyphCount = textView.layoutManager.numberOfGlyphs
    guard glyphCount > 0 else { return false }

    let lastCharacter = NSRange(location: length - 1, length: 1)
    let glyphRange = textView.layoutManager.glyphRange(
        forCharacterRange: lastCharacter,
        actualCharacterRange: nil
    )
    let glyphIndex = min(max(glyphRange.location, 0), glyphCount - 1)
    var lineRect = textView.layoutManager.lineFragmentUsedRect(
        forGlyphAt: glyphIndex,
        effectiveRange: nil
    )
    lineRect.origin.y += textView.textContainerInset.top
    lineRect.origin.x += textView.textContainerInset.left

    let visibleMinY = textView.contentOffset.y
    let visibleMaxY = textView.contentOffset.y + textView.bounds.height
    return lineRect.maxY <= visibleMaxY + slop && lineRect.minY >= visibleMinY - lineRect.height - slop
}

@MainActor
private func inlineFollowDebugDescription(_ textView: UITextView) -> String {
    "contentOffset.y=\(textView.contentOffset.y) contentSize=\(textView.contentSize) bounds=\(textView.bounds) selected=\(textView.selectedRange) length=\(textView.textStorage.length)"
}

private func yieldMainQueueTurn() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async {
            continuation.resume()
        }
    }
}
