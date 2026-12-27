import DictationCore
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Shared logic between the inline composer (`ChatComposerOwner`) and the
/// expanded composer (`ExpandedComposerViewController`).
///
/// Eliminates duplicated private functions for image handling, input manipulation,
/// voice UI helpers, and keyboard management. Both composers delegate to these
/// static functions instead of maintaining their own copies.
@MainActor
enum ComposerShared {
    /// Visible photo in the composer strip. Keep larger than the old 56pt tile
    /// so annotate vs remove is easy to hit. HIG wants at least 44×44 hit regions.
    static let attachmentThumbnailSize: CGFloat = 76
    static let attachmentTileSize: CGFloat = 88
    static let attachmentRemoveHitSize: CGFloat = 44
    /// Picker UX limit only. Server-side chat attachments are constrained by byte budgets,
    /// not by a small fixed image count, so keep this comfortably above the old 5-item cap.
    static let maxPhotoSelectionCount = 10

    enum VoiceInputOwner: String, Sendable {
        case inlineComposer = "inline_mic_tap"
        case expandedComposer = "expanded_mic_tap"
        case inboxComposer = "inbox_mic_tap"
        /// Edit-menu mic that dictates a review comment into the chat composer.
        case reviewCommentMenu = "review_comment_menu_mic_tap"
        case askCard = "ask_card_mic_tap"
        case reviewCommentInline = "review_comment_inline_mic_tap"
        /// The SSH terminal's Dictate button, which collects the take in a bubble and pastes once.
        case terminal = "terminal_mic_tap"
        /// The local home's dictation, with no server.
        case localHome = "local_home_mic_tap"

        var isMessageComposer: Bool {
            switch self {
            case .inlineComposer, .expandedComposer, .inboxComposer, .reviewCommentMenu: true
            case .askCard, .reviewCommentInline, .terminal, .localHome: false
            }
        }
    }

    struct MicButtonPresentation: Equatable {
        let isRecording: Bool
        let isPreparing: Bool
        let isProcessing: Bool
        let isBlockedByOtherOwner: Bool
        let voiceSpectrum: DictationLevelFrame
        let languageLabel: String?
        let engineBadge: MicEngineBadge
        let accessibilityValue: String

        var isBusy: Bool { isPreparing || isProcessing }
        /// Commit listening chrome on tap. Preparing is not a spinner; the ring
        /// stays flat until first PCM. Success haptic still waits for recording.
        var showsListeningChrome: Bool { isRecording || isPreparing }
        var isEnabled: Bool { !isProcessing && !isBlockedByOtherOwner }
        var accessibilityLabel: String {
            if isRecording { return "Stop recording" }
            if isPreparing { return "Cancel voice input" }
            return "Start voice input"
        }
    }

    /// Mic tap after a failed start must retry, not sit disabled in `.error`.
    enum VoiceMicTapAction: Equatable {
        case start
        case stop
        case cancelPreparing
        case ignore
    }

    // MARK: - Voice UI Helpers

    static func micEngineBadge(for manager: VoiceInputManager) -> MicEngineBadge {
        switch manager.routeIndicator {
        case .onDevice: return .onDevice
        case .remote, .customServer: return .remote
        }
    }

    static func voiceRouteAccessibilityValue(for manager: VoiceInputManager) -> String {
        manager.routeIndicator.accessibilityLabel
    }

    static func accessibilityLabel(isRecording: Bool, isPreparing: Bool) -> String {
        if isRecording { return "Stop recording" }
        if isPreparing { return "Cancel voice input" }
        return "Start voice input"
    }

    static func ownsVoiceInput(_ manager: VoiceInputManager?, owner: VoiceInputOwner) -> Bool {
        guard let manager, let activeSource = manager.activeRecordingSource else { return false }
        if activeSource == owner.rawValue { return true }

        // Inline and expanded are two presentations of the same message composer.
        // Keep the original source for telemetry, but let either surface render and
        // control the one shared recording session during presentation handoff.
        return owner.isMessageComposer && VoiceInputOwner(rawValue: activeSource)?.isMessageComposer == true
    }

    static func captureFailure(
        _ manager: VoiceInputManager?, owner: VoiceInputOwner
    ) -> VoiceCaptureFailure? {
        guard let failure = manager?.currentComposerCaptureFailure else { return nil }
        let source = VoiceInputOwner(rawValue: failure.source)
        guard failure.source == owner.rawValue || (owner.isMessageComposer && source?.isMessageComposer == true) else {
            return nil
        }
        return failure
    }

    static func finalPass(
        _ manager: VoiceInputManager?,
        owner: VoiceInputOwner,
        currentText: String
    ) -> VoiceFinalPassState? {
        guard let state = manager?.currentComposerFinalPass else { return nil }
        let source = VoiceInputOwner(rawValue: state.source)
        guard state.source == owner.rawValue || (owner.isMessageComposer && source?.isMessageComposer == true) else {
            return nil
        }
        guard currentText == state.finalFullText else { return nil }
        return state
    }

    /// A pause pass that revised the finished segment at the take's current text, if any.
    static func pausePass(
        _ manager: VoiceInputManager?,
        owner: VoiceInputOwner,
        currentText: String
    ) -> VoicePausePassState? {
        guard ownsVoiceInput(manager, owner: owner), let manager,
              manager.state == .recording,
              manager.takeDraftLook == .wholeTakeSecondary else { return nil }
        guard let state = manager.currentComposerPausePass else { return nil }
        let source = VoiceInputOwner(rawValue: state.source)
        guard state.source == owner.rawValue || (owner.isMessageComposer && source?.isMessageComposer == true) else {
            return nil
        }
        guard currentText.hasSuffix(manager.currentTranscript) else { return nil }
        return state
    }

    /// A pause pass's changed words, drawn with the final pass's landing/settling marks at
    /// the revised segment's offset in the take.
    static func pausePassMarks(
        _ state: VoicePausePassState?,
        colors: ComposerThemeColors,
        traitCollection: UITraitCollection,
        usesCommandPrefixMode: Bool = true
    ) -> DictationFinalPassTextMarks? {
        guard let state, state.isAnimating else { return nil }
        let prefix = usesCommandPrefixMode ? visibleComposerText(state.textPrefix) : state.textPrefix
        let offset = (prefix as NSString).length + state.startUTF16
        func shifted(_ ranges: [NSRange]) -> [NSRange] {
            ranges.map { NSRange(location: $0.location + offset, length: $0.length) }
        }
        return DictationFinalPassTextMarks(
            wordRanges: shifted(state.marks.wordRanges),
            quietRanges: shifted(state.marks.quietRanges),
            styling: .resolve(phase: state.phase, colors: colors, traitCollection: traitCollection)
        )
    }

    static func pausePassRemovedOverlays(
        _ state: VoicePausePassState?,
        usesCommandPrefixMode: Bool = true
    ) -> [DictationFinalPassDiff.RemovedOverlayItem] {
        guard let state, state.phase == .landing || state.phase == .settling else { return [] }
        let prefix = usesCommandPrefixMode ? visibleComposerText(state.textPrefix) : state.textPrefix
        let offset = (prefix as NSString).length + state.startUTF16
        return state.marks.removed.map { item in
            DictationFinalPassDiff.RemovedOverlayItem(
                text: item.text,
                anchorOffset: item.anchorOffset + offset
            )
        }
    }

    /// The landing highlight in the composer's text, while the final pass animates: changed
    /// words filled green, case and punctuation marked quietly, after the take's text prefix.
    static func finalPassMarks(
        _ state: VoiceFinalPassState?,
        colors: ComposerThemeColors,
        traitCollection: UITraitCollection,
        usesCommandPrefixMode: Bool = true
    ) -> DictationFinalPassTextMarks? {
        guard let state, state.isAnimating else { return nil }
        let prefix = usesCommandPrefixMode ? visibleComposerText(state.textPrefix) : state.textPrefix
        let offset = (prefix as NSString).length
        func shifted(_ ranges: [NSRange]) -> [NSRange] {
            ranges.map { NSRange(location: $0.location + offset, length: $0.length) }
        }
        return DictationFinalPassTextMarks(
            wordRanges: shifted(state.marks.wordRanges),
            quietRanges: shifted(state.marks.quietRanges),
            styling: .resolve(phase: state.phase, colors: colors, traitCollection: traitCollection)
        )
    }

    static func finalPassRemovedOverlays(
        _ state: VoiceFinalPassState?,
        usesCommandPrefixMode: Bool = true
    ) -> [DictationFinalPassDiff.RemovedOverlayItem] {
        guard let state, state.phase == .landing || state.phase == .settling else { return [] }
        let prefix = usesCommandPrefixMode ? visibleComposerText(state.textPrefix) : state.textPrefix
        let offset = (prefix as NSString).length
        return state.marks.removed.map { item in
            DictationFinalPassDiff.RemovedOverlayItem(
                text: item.text,
                anchorOffset: item.anchorOffset + offset
            )
        }
    }

    static func micTapAction(for state: VoiceInputManager.State) -> VoiceMicTapAction {
        switch state {
        case .idle, .error:
            return .start
        case .recording:
            return .stop
        case .preparingModel:
            return .cancelPreparing
        case .processing:
            return .ignore
        }
    }

    static func canControlVoiceInput(_ manager: VoiceInputManager, owner: VoiceInputOwner) -> Bool {
        ownsVoiceInput(manager, owner: owner) || micTapAction(for: manager.state) == .start
    }

    static func micButtonPresentation(
        for manager: VoiceInputManager,
        owner: VoiceInputOwner
    ) -> MicButtonPresentation {
        let ownsInput = ownsVoiceInput(manager, owner: owner)
        let isRecording = manager.isRecording && ownsInput
        let isPreparing = manager.isPreparing && ownsInput
        let isProcessing = manager.isProcessing && ownsInput
        let isBlocked = micTapAction(for: manager.state) != .start && !ownsInput
        return MicButtonPresentation(
            isRecording: isRecording,
            isPreparing: isPreparing,
            isProcessing: isProcessing,
            isBlockedByOtherOwner: isBlocked,
            voiceSpectrum: manager.voiceSpectrum,
            languageLabel: manager.activeLanguageLabel,
            engineBadge: micEngineBadge(for: manager),
            accessibilityValue: voiceRouteAccessibilityValue(for: manager)
        )
    }

    static func blockedMicButtonPresentation(for manager: VoiceInputManager) -> MicButtonPresentation {
        MicButtonPresentation(
            isRecording: false,
            isPreparing: false,
            isProcessing: false,
            isBlockedByOtherOwner: micTapAction(for: manager.state) != .start,
            voiceSpectrum: .zero,
            languageLabel: nil,
            engineBadge: micEngineBadge(for: manager),
            accessibilityValue: voiceRouteAccessibilityValue(for: manager)
        )
    }

    // MARK: - Image Handling

    @discardableResult
    static func applyCanvasToComposer(
        attachment: PendingAttachment,
        recognizedText _: String,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        replacingAttachmentID: String?
    ) -> Bool {
        setAttachments(replacedPendingAttachments(
            getAttachments(),
            with: attachment,
            replacingAttachmentID: replacingAttachmentID
        ))
        return getAttachments().contains(where: { $0.id == attachment.id })
    }

    static func replacedPendingAttachments(
        _ pendingAttachments: [PendingAttachment],
        with attachment: PendingAttachment,
        replacingAttachmentID: String?
    ) -> [PendingAttachment] {
        var next = pendingAttachments
        if let replacingAttachmentID,
           let index = next.firstIndex(where: { $0.id == replacingAttachmentID }) {
            next[index] = attachment
            return next
        }
        if !next.contains(where: { $0.id == attachment.id }) {
            next.append(attachment)
        }
        return next
    }

    static func image(forPendingAttachment attachment: PendingAttachment) -> UIImage? {
        let raw: UIImage?
        if let imageAttachment = attachment.imageAttachment,
           let data = Data(base64Encoded: imageAttachment.data, options: .ignoreUnknownCharacters),
           let image = UIImage(data: data) {
            raw = image
        } else if let data = attachment.localFileData,
                  attachment.localMimeType?.hasPrefix("image/") == true {
            raw = UIImage(data: data)
        } else {
            raw = attachment.thumbnail
        }
        return raw.map(PaperMarkupCanvasSession.copiedImage(from:))
    }

    static let photoLibraryImportRefusedMessage = "Photos and videos can only be attached to a message."

    /// Append imported attachments. Returns any items the binding dropped so the
    /// caller can discard their draft files and surface an error.
    static func commitImportedAttachments(
        _ attachments: [PendingAttachment],
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void
    ) -> [PendingAttachment] {
        setAttachments(getAttachments() + attachments)
        let acceptedIDs = Set(getAttachments().map(\.id))
        return attachments.filter { !acceptedIDs.contains($0.id) }
    }

    static func importPhotoLibraryProviders(
        _ providers: [NSItemProvider],
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        store: ComposerDraftStore?,
        shouldAccept: @escaping @MainActor () -> Bool,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        Task { @MainActor in
            let result = await PhotoLibraryMediaImporter.importProviders(providers, store: store)
            finishPhotoLibraryImport(
                result,
                getAttachments: getAttachments,
                setAttachments: setAttachments,
                store: store,
                shouldAccept: shouldAccept,
                onFailure: onFailure
            )
        }
    }

    /// Returns whether any imported attachment joined the draft.
    @discardableResult
    static func finishPhotoLibraryImport(
        _ result: PhotoLibraryMediaImporter.ImportResult,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        store: ComposerDraftStore?,
        shouldAccept: @MainActor () -> Bool,
        onFailure: @MainActor (String) -> Void
    ) -> Bool {
        guard shouldAccept() else {
            PhotoLibraryMediaImporter.discardImportedFiles(result.attachments, store: store)
            onFailure(photoLibraryImportRefusedMessage)
            return false
        }
        let rejected = commitImportedAttachments(
            result.attachments,
            getAttachments: getAttachments,
            setAttachments: setAttachments
        )
        if !rejected.isEmpty {
            PhotoLibraryMediaImporter.discardImportedFiles(rejected, store: store)
            onFailure(photoLibraryImportRefusedMessage)
        } else if let message = result.failureMessage {
            onFailure(message)
        }
        return rejected.count < result.attachments.count
    }

    static func addCapturedImage(
        _ image: UIImage,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        shouldAccept: @escaping @MainActor () -> Bool
    ) {
        appendEncodedImages(
            [image],
            getAttachments: getAttachments,
            setAttachments: setAttachments,
            shouldAccept: shouldAccept
        )
    }

    /// Encodes the batch off the main actor in one task, so it keeps its
    /// order, then appends it to the draft once. `shouldAccept` is asked after
    /// the encode: a draft that was sent or cleared meanwhile gets nothing.
    private static func appendEncodedImages(
        _ images: [UIImage],
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        shouldAccept: @escaping @MainActor () -> Bool
    ) {
        guard !images.isEmpty else { return }
        Task { @MainActor in
            let pending = await Task.detached(priority: .userInitiated) { images.map(PendingImage.from) }.value
            guard shouldAccept() else { return }
            setAttachments(getAttachments() + pending.map(\.pendingAttachment))
        }
    }

    static func removeAttachment(
        _ id: String,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void
    ) {
        var attachments = getAttachments()
        attachments.removeAll { $0.id == id }
        setAttachments(attachments)
    }

    static func handlePastedImages(
        _ images: [UIImage],
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        shouldAccept: @escaping @MainActor () -> Bool
    ) {
        appendEncodedImages(
            images,
            getAttachments: getAttachments,
            setAttachments: setAttachments,
            shouldAccept: shouldAccept
        )
    }

    /// `onImported` gets whether any file joined the draft.
    static func loadSelectedFiles(
        _ result: Result<[URL], Error>,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        store: ComposerDraftStore?,
        shouldAccept: @escaping @MainActor () -> Bool,
        onFailure: @escaping @MainActor (String) -> Void,
        onImported: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        Task { @MainActor in
            onImported(await importSelectedFiles(
                result,
                getAttachments: getAttachments,
                setAttachments: setAttachments,
                store: store,
                shouldAccept: shouldAccept,
                onFailure: onFailure
            ))
        }
    }

    /// Copy Files-picked videos into the Class B draft URL off-main before the
    /// chip. Non-video files still load as in-memory attachments. Returns
    /// whether any file joined the draft.
    @discardableResult
    static func importSelectedFiles(
        _ result: Result<[URL], Error>,
        getAttachments: @escaping () -> [PendingAttachment],
        setAttachments: @escaping ([PendingAttachment]) -> Void,
        store: ComposerDraftStore?,
        shouldAccept: @escaping @MainActor () -> Bool,
        onFailure: @escaping @MainActor (String) -> Void
    ) async -> Bool {
        guard case .success(let urls) = result else { return false }
        let imported = await importSelectedFileURLs(urls, store: store)
        return finishPhotoLibraryImport(
            imported,
            getAttachments: getAttachments,
            setAttachments: setAttachments,
            store: store,
            shouldAccept: shouldAccept,
            onFailure: onFailure
        )
    }

    /// A finished object scan's model went through the Files import
    /// (`loadSelectedFiles`). When it joined the draft, its size note joins the
    /// message text, where the person can edit it before sending: an
    /// attachment's own description to the model is only its name and
    /// workspace path. The scan's folder (photos, checkpoint, model) goes
    /// either way.
    static func finishObjectScanImport(
        _ scan: ObjectScanResult,
        attached: Bool,
        getText: () -> String,
        setText: (String) -> Void
    ) {
        scan.folder.remove()
        guard attached else { return }
        let text = getText()
        setText(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? scan.note
            : "\(text)\n\n\(scan.note)")
    }

    static func importSelectedFileURLs(
        _ urls: [URL],
        store: ComposerDraftStore?
    ) async -> PhotoLibraryMediaImporter.ImportResult {
        var attachments: [PendingAttachment] = []
        var failures: [String] = []
        for url in urls {
            do {
                attachments.append(try await importSelectedFile(url, store: store))
            } catch {
                let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    failures.append(error.localizedDescription)
                } else {
                    failures.append("Couldn't attach \(name).")
                }
            }
        }
        return PhotoLibraryMediaImporter.ImportResult(attachments: attachments, failures: failures)
    }

    static func importSelectedFile(
        _ url: URL,
        store: ComposerDraftStore?
    ) async throws -> PendingAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .nameKey])
        let mimeType = PendingAttachment.mimeType(for: url, contentType: values?.contentType)
        let displayName = values?.name ?? url.lastPathComponent

        // Anything but a photo stays a file on disk and uploads by streaming it, so a
        // multi-gigabyte recording or archive is never read into memory. Photos load
        // for their thumbnail and annotation.
        let isImage = mimeType.lowercased().hasPrefix("image/")
        let isVideo = mimeType.lowercased().hasPrefix("video/")
        if isVideo && store == nil {
            throw PhotoLibraryMediaImporter.ImportError.missingDraftStore
        }
        if !isImage, let store {
            let destination = try store.importAttachmentFile(from: url)
            return PendingAttachment.localFile(name: displayName, fileURL: destination, mimeType: mimeType)
        }

        let data = try await Task.detached {
            try Data(contentsOf: url)
        }.value
        if isImage {
            // Files-picked photos take the Photo Library route: `PendingImage`
            // re-encodes an original no provider accepts (HEIC) as JPEG, and the
            // upload then applies the server's auto-resize setting. Data that is
            // not a decodable image stays the in-memory file it was.
            let photo = await Task.detached(priority: .userInitiated) { () -> PendingAttachment? in
                guard let image = UIImage(data: data) else { return nil }
                return PendingImage.from(data: data, mimeType: mimeType, image: image).pendingAttachment
            }.value
            if let photo { return photo }
        }
        return PendingAttachment.localFile(
            name: displayName,
            data: data,
            mimeType: mimeType
        )
    }

    // MARK: - Input Manipulation

    static func insertSlashCommand(
        _ command: SlashCommand,
        getText: @escaping () -> String,
        setText: @escaping (String) -> Void
    ) {
        setText(ComposerAutocomplete.insertSlashCommand(command, into: getText()))
    }

    static func insertFileSuggestion(
        _ suggestion: FileSuggestion,
        getText: @escaping () -> String,
        setText: @escaping (String) -> Void,
        getPointers: @escaping () -> [PendingFileReference],
        setPointers: @escaping ([PendingFileReference]) -> Void,
        insertsWords: Bool = false
    ) {
        var text = getText()
        let mention = "@\(suggestion.path) "
        if insertsWords {
            if let tokenRange = ComposerAutocomplete.activeAtTokenRange(in: text) {
                text.replaceSubrange(tokenRange, with: mention)
            } else if text.isEmpty || text.last?.isWhitespace == true {
                text += mention
            } else {
                text += " " + mention
            }
            setText(text)
            return
        }
        if let tokenRange = ComposerAutocomplete.activeAtTokenRange(in: text) {
            text.replaceSubrange(tokenRange, with: "")
            setText(text)
        }
        if suggestion.isDirectory {
            setText(text + "@\(suggestion.path)")
            return
        }

        let ref = PendingFileReference(path: suggestion.path, isDirectory: false, kind: .workspaceFile)
        var pointers = getPointers()
        if !pointers.contains(where: { $0.id == ref.id }) {
            pointers.append(ref)
            setPointers(pointers)
        }
    }

    static func removeFile(
        _ id: String,
        getPointers: @escaping () -> [PendingFileReference],
        setPointers: @escaping ([PendingFileReference]) -> Void
    ) {
        var pointers = getPointers()
        pointers.removeAll { $0.id == id }
        setPointers(pointers)
    }

    static func notifyFileSuggestionContext(
        for newText: String,
        isBusy: Bool,
        onFileSuggestionQuery: ((String?) -> Void)?
    ) {
        let ctx = ComposerAutocomplete.context(for: newText)
        if case .atFile(let query) = ctx {
            onFileSuggestionQuery?(query)
        } else {
            onFileSuggestionQuery?(nil)
        }
    }

    // MARK: - Keyboard / Voice

    static func currentComposerText(
        storedText: String,
        textBeforeRecording: String?,
        liveTranscript: String?
    ) -> String {
        guard let prefix = textBeforeRecording, let liveTranscript else {
            return storedText
        }
        return prefix + liveTranscript
    }

    static func currentComposerText(
        storedText: String,
        textBeforeRecording: String?,
        manager: VoiceInputManager?,
        owner: VoiceInputOwner
    ) -> String {
        currentComposerText(
            storedText: storedText,
            textBeforeRecording: ownsVoiceInput(manager, owner: owner) ? textBeforeRecording : nil,
            liveTranscript: ownsVoiceInput(manager, owner: owner) ? manager?.currentTranscript : nil
        )
    }

    static func visibleComposerText(_ text: String) -> String {
        if text.hasPrefix("$ ") {
            return String(text.dropFirst(2))
        }
        return text
    }

    /// How the composer paints the words a running take inserted: Apple's volatile tail in
    /// blue with a box, or Cohere's whole inserted text in the theme's secondary text with
    /// no box until its final text lands.
    struct DraftPaint: Equatable {
        /// UTF-16 code units at the end of the composer text this take inserted that paint as draft.
        let suffixLength: Int
        /// True for a whole-take draft (Cohere), false for a volatile-tail draft (Apple).
        let isWholeTake: Bool

        static let none = Self(suffixLength: 0, isWholeTake: false)

        static func volatileTail(suffixLength: Int) -> Self {
            Self(suffixLength: max(0, suffixLength), isWholeTake: false)
        }

        func foregroundColor(_ colors: ComposerThemeColors) -> UIColor {
            isWholeTake ? colors.fgDim : colors.blue
        }

        func backgroundColor(_ colors: ComposerThemeColors) -> UIColor {
            isWholeTake ? .clear : colors.blue.withAlphaComponent(0.20)
        }
    }

    /// The draft look of the take owned by `owner`, painted over `currentText`. A text the
    /// person edited during the final pass no longer ends with the take's words, so its own
    /// characters never inherit the draft look.
    static func draftPaint(
        manager: VoiceInputManager?,
        owner: VoiceInputOwner,
        currentText: String
    ) -> DraftPaint {
        guard ownsVoiceInput(manager, owner: owner), let manager else { return .none }
        let transcript = manager.currentTranscript
        guard !transcript.isEmpty, currentText.hasSuffix(transcript) else { return .none }
        if manager.takeDraftLook == .wholeTakeSecondary {
            return DraftPaint(
                suffixLength: manager.currentWholeTakeDraftSuffixLength,
                isWholeTake: true
            )
        }
        return DraftPaint(
            suffixLength: manager.currentTranscriptVolatileSuffixLength,
            isWholeTake: false
        )
    }

    static func dictationPrefix(for base: String) -> String {
        if base.isEmpty || base.last?.isWhitespace == true {
            return base
        }
        return base + " "
    }

    @discardableResult
    static func startVoiceInput(
        manager: VoiceInputManager,
        keyboardLanguage: String?,
        owner: VoiceInputOwner,
        baseText: String,
        getText: (() -> String)? = nil,
        setText: ((String) -> Void)? = nil,
        getTextBeforeRecording: (() -> String?)? = nil,
        setTextBeforeRecording: @escaping (String?) -> Void,
        setSuppressKeyboard: @escaping (Bool) -> Void,
        getFocusRequestID: @escaping () -> Int,
        setFocusRequestID: @escaping (Int) -> Void,
        prepare: (() async throws -> Void)? = nil,
        playTapHaptic: () -> Void = { AppHaptics.dictationTapAccepted() },
        playActivationHaptic: () -> Void = { AppHaptics.dictationActivated() }
    ) async throws -> String {
        // Admission precedes binding writes: a tap during cancellation drain
        // must not replace the failed take's rollback or a retry's prefix.
        let startupID = try manager.beginComposerStartup()
        playTapHaptic()
        let prefix = dictationPrefix(for: baseText)
        setTextBeforeRecording(prefix)
        setSuppressKeyboard(true)
        setFocusRequestID(getFocusRequestID() &+ 1)

        // The draft a take that finishes on its own left while its final pass ran.
        var shownDraft: String?
        // Queued messages can come back in front of the draft while the take runs, so the text
        // before it is read when the take ends, not when it began.
        var before = prefix
        func draftAtEnd(with words: String) -> String {
            before = getTextBeforeRecording?() ?? before
            return words.isEmpty ? String(before.dropLast(prefix.count - baseText.count)) : before + words
        }
        do {
            try await prepare?()
            guard manager.composerStartupID == startupID else { throw CancellationError() }
            try await manager.startRecording(
                keyboardLanguage: keyboardLanguage,
                source: owner.rawValue,
                textPrefix: prefix,
                onFinishing: { [weak manager] shown in
                    // The take is finishing on its own: its words stay in the draft meanwhile,
                    // so a Send sends them.
                    guard manager?.composerStartupID == startupID else { return }
                    let draft = draftAtEnd(with: shown)
                    setText?(draft)
                    setTextBeforeRecording(nil)
                    shownDraft = draft
                },
                onInterrupted: { [weak manager] heard in
                    // A call, Siri or a failure ended the take: its words stay, as
                    // Stop keeps them, and the next take appends. As with tap-to-stop, an
                    // edit or a Send made while it finished wins over its final text.
                    guard manager?.composerStartupID == startupID else { return }
                    let draft = draftAtEnd(with: heard)
                    if let shownDraft {
                        guard getText?() == shownDraft, draft != shownDraft else { return }
                    }
                    setText?(draft)
                    setTextBeforeRecording(nil)
                }
            )
            guard manager.composerStartupID == startupID else { throw CancellationError() }
            guard manager.isActiveRecordingSource(owner.rawValue), manager.isRecording || manager.isPreparing else {
                if case .error(let message) = manager.state {
                    throw VoiceInputError.internalError(message)
                }
                throw CancellationError()
            }
            // One pulse after capture is ready, including any route recovery.
            if manager.isRecording { playActivationHaptic() }
            return prefix
        } catch {
            // The retired surface must not clear shared bindings or report a
            // stale error after another presentation has admitted a new take.
            guard manager.composerStartupID == startupID else { throw CancellationError() }
            setTextBeforeRecording(nil)
            setSuppressKeyboard(false)
            throw error
        }
    }

    static func stopVoiceInput(
        manager: VoiceInputManager,
        setText: @escaping (String) -> Void,
        getTextBeforeRecording: @escaping () -> String?,
        setTextBeforeRecording: @escaping (String?) -> Void,
        stopPath: TelemetryTag.StopPath = .stop
    ) async {
        let atStop = getTextBeforeRecording()
        let transcript = await manager.stopRecording(path: stopPath)
        // Queued messages may have come back in front of it meanwhile.
        let prefix = getTextBeforeRecording() ?? atStop ?? ""
        setTextBeforeRecording(nil)
        if !transcript.isEmpty {
            setText(prefix + transcript)
        }
    }

    static func cancelVoiceInput(
        manager: VoiceInputManager,
        setTextBeforeRecording: @escaping (String?) -> Void,
        setSuppressKeyboard: @escaping (Bool) -> Void
    ) async {
        await manager.cancelRecording()
        setTextBeforeRecording(nil)
        setSuppressKeyboard(false)
    }

    /// Drop in-flight capture when the owning UI disappears.
    /// Dismiss must not leave SpeechAnalyzer / the mic tap running, or the next
    /// start fails with NSError during setup.
    static func cancelVoiceInputOnDismiss(manager: VoiceInputManager?) async {
        guard let manager, manager.isRecording || manager.isPreparing else { return }
        await manager.cancelRecording()
    }

    /// Deferred disappearance cleanup. `takeIdentity` is captured before the
    /// Task is queued; a nil or stale identity must not cancel a newer take.
    static func cancelVoiceInputOnDismiss(
        manager: VoiceInputManager?,
        matching takeIdentity: VoiceCaptureTakeIdentity?
    ) async {
        guard let manager else { return }
        await manager.cancelRecording(matching: takeIdentity)
    }

    /// Snapshot the retiring composer's take. A delayed disappear after another
    /// composer claimed must not bind the newer take.
    static func takeIdentityForDismissedComposer(
        manager: VoiceInputManager?,
        generation: Int?
    ) -> VoiceCaptureTakeIdentity? {
        guard let generation else { return nil }
        guard let identity = manager?.currentCaptureTakeIdentity(),
              identity.composerGeneration == generation else {
            return nil
        }
        return identity
    }

    /// Conversation-free composer. If `ownedGeneration` still matches an in-flight
    /// take, keep that generation
    /// for dismiss matching instead of replacing it with a newer configuration claim.
    @discardableResult
    static func prepareStandaloneVoiceInput(
        manager: VoiceInputManager,
        serverId: String,
        credentials: ServerCredentials?,
        connection: ServerConnection?,
        playbackInterrupter: (any VoicePlaybackCaptureCoordinating)?,
        workspaceId: String? = nil,
        ownedGeneration: Int? = nil
    ) -> Int {
        if let ownedGeneration,
           let identity = manager.currentCaptureTakeIdentity(),
           identity.composerGeneration == ownedGeneration {
            manager.setPlaybackInterrupter(playbackInterrupter)
            return ownedGeneration
        }
        let generation = manager.beginStandaloneComposer(
            serverId: serverId,
            credentials: credentials,
            connection: connection,
            workspaceId: workspaceId
        )
        manager.setPlaybackInterrupter(playbackInterrupter)
        return generation
    }

    /// Reclaim the conversation composer for this session.
    static func prepareConversationVoiceInput(
        manager: VoiceInputManager,
        serverId: String?,
        sessionId: String,
        credentials: ServerCredentials?,
        connection: ServerConnection?,
        playbackInterrupter: (any VoicePlaybackCaptureCoordinating)?,
        workspaceId: String? = nil
    ) {
        guard let serverId else { return }
        _ = manager.activateConversationComposer(
            serverId: serverId,
            sessionId: sessionId,
            credentials: credentials,
            connection: connection,
            workspaceId: workspaceId
        )
        manager.setPlaybackInterrupter(playbackInterrupter)
    }

    @discardableResult
    static func finishOwnedVoiceInputBeforeSubmit(
        manager: VoiceInputManager?,
        owner: VoiceInputOwner,
        setText: @escaping (String) -> Void,
        getTextBeforeRecording: @escaping () -> String?,
        setTextBeforeRecording: @escaping (String?) -> Void,
        setSuppressKeyboard: @escaping (Bool) -> Void,
        restoreKeyboard: Bool = true,
        stopPath: TelemetryTag.StopPath = .stop
    ) async -> Bool {
        guard let manager,
              ownsVoiceInput(manager, owner: owner),
              manager.isRecording || manager.isPreparing else { return false }

        if manager.isRecording {
            await stopVoiceInput(
                manager: manager,
                setText: setText,
                getTextBeforeRecording: getTextBeforeRecording,
                setTextBeforeRecording: setTextBeforeRecording,
                stopPath: stopPath
            )
            // Sending immediately snaps/clears any final-pass animation or notice.
            manager.clearFinalPass()
        } else {
            await manager.cancelRecording()
            setTextBeforeRecording(nil)
        }
        if restoreKeyboard {
            setSuppressKeyboard(false)
        }
        return true
    }

    /// The mic's long-press menu wherever a composer can start Live Voice.
    static func voiceEntryMenu(
        identifierPrefix: String,
        onLiveVoice: @escaping () -> Void,
        onDictation: @escaping () -> Void
    ) -> UIMenu {
        UIMenu(title: "Voice", children: [
            UIAction(
                title: "Live Voice",
                image: UIImage(systemName: "waveform"),
                identifier: UIAction.Identifier("\(identifierPrefix).voiceEntry.liveVoice")
            ) { _ in onLiveVoice() },
            UIAction(
                title: "Dictation",
                image: UIImage(systemName: "mic"),
                identifier: UIAction.Identifier("\(identifierPrefix).voiceEntry.dictation")
            ) { _ in onDictation() },
        ])
    }

    /// The dictation a composer near `view` offers: none while the app's Live Voice call holds
    /// the one microphone, whichever session it is on. Read in a pass that Observation
    /// tracks, the mic comes back when the call ends.
    static func dictation(_ manager: VoiceInputManager?, near view: UIView?) -> VoiceInputManager? {
        if let view, AppRootEnvironment.near(view)?.liveVoiceCalls.ownsMicrophone == true {
            return nil
        }
        return manager
    }

    static func stopDictationBeforeLiveVoice(manager: VoiceInputManager?) async {
        guard let manager, manager.isRecording || manager.isPreparing else { return }
        await manager.cancelRecording()
    }

    @discardableResult
    static func cancelOwnedVoiceInput(
        manager: VoiceInputManager?,
        owner: VoiceInputOwner,
        setTextBeforeRecording: @escaping (String?) -> Void,
        setSuppressKeyboard: @escaping (Bool) -> Void
    ) async -> Bool {
        guard let manager,
              ownsVoiceInput(manager, owner: owner),
              manager.isRecording || manager.isPreparing else { return false }

        await manager.cancelRecording()
        setTextBeforeRecording(nil)
        setSuppressKeyboard(false)
        return true
    }

    static func shouldSuppressKeyboardForActiveVoiceInput(
        _ manager: VoiceInputManager?,
        owner: VoiceInputOwner
    ) -> Bool {
        guard let manager, ownsVoiceInput(manager, owner: owner) else { return false }
        return manager.isRecording || manager.isPreparing
    }

    /// A tap on the field while dictating brings the keyboard back and ends the take.
    /// The live words become the draft at once, so typing can start; when the take ends,
    /// its final text (and the final-pass diff) replaces them, unless the draft was
    /// edited meanwhile. A take still starting is cancelled.
    static func handleKeyboardRestore(
        getText: @escaping () -> String,
        setText: @escaping (String) -> Void,
        getTextBeforeRecording: @escaping () -> String?,
        setTextBeforeRecording: @escaping (String?) -> Void,
        setSuppressKeyboard: @escaping (Bool) -> Void,
        voiceInputManager: VoiceInputManager?,
        expectedOwner: VoiceInputOwner?
    ) {
        setSuppressKeyboard(false)
        let prefix = getTextBeforeRecording()
        guard let manager = voiceInputManager,
              expectedOwner.map({ ownsVoiceInput(manager, owner: $0) }) ?? true,
              manager.isRecording || manager.isPreparing else {
            setTextBeforeRecording(nil)
            return
        }
        guard manager.isRecording else {
            setTextBeforeRecording(nil)
            Task { await manager.cancelRecording() }
            return
        }
        let live = prefix.map { $0 + manager.currentTranscript }
        if let live { setText(live) }
        setTextBeforeRecording(nil)
        Task {
            let transcript = await manager.stopRecording(path: .tap)
            guard let prefix, let live, !transcript.isEmpty, getText() == live else { return }
            setText(prefix + transcript)
        }
    }
}
