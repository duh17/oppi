import UIKit

/// Where typed input and editor key commands go before `UITextView` sees them.
@MainActor
protocol CodeEditorTextViewInputHandler: AnyObject {
    /// True when the handler consumed `text` (Vim command, auto-indent, pair).
    func codeEditor(_ textView: CodeEditorTextView, handleInsert text: String) -> Bool
    /// True when the handler consumed Backspace.
    func codeEditorHandleDeleteBackward(_ textView: CodeEditorTextView) -> Bool
    /// Key commands for the current mode, added to the text view's own.
    func codeEditorKeyCommands(_ textView: CodeEditorTextView) -> [UIKeyCommand]
    func codeEditor(_ textView: CodeEditorTextView, perform command: String)
}

/// The workspace editor's text view: one TextKit 2 `UITextView` with a line
/// number gutter, a current-line band, and a block caret for Vim's Normal mode.
///
/// The gutter and band are subviews that follow the viewport; they never touch
/// text storage, selection, or undo. Never read `layoutManager` here: it would
/// drop the view back to TextKit 1.
final class CodeEditorTextView: UITextView {
    weak var inputHandler: CodeEditorTextViewInputHandler?

    struct Chrome {
        var gutterBackground = UIColor.black
        var number = UIColor.gray
        var currentNumber = UIColor.white
        var currentLine = UIColor.white.withAlphaComponent(0.05)
        var divider = UIColor.white.withAlphaComponent(0.08)
        var blockCursor = UIColor.systemBlue.withAlphaComponent(0.55)
    }

    var chrome = Chrome() {
        didSet {
            gutter.backgroundColor = chrome.gutterBackground
            currentLineBand.backgroundColor = chrome.currentLine
            blockCursor.backgroundColor = chrome.blockCursor
            gutter.setNeedsDisplay()
        }
    }

    var showsLineNumbers = true {
        didSet {
            guard oldValue != showsLineNumbers else { return }
            gutter.isHidden = !showsLineNumbers
            updateInsets()
            // Turning numbers on needs rows now: with wrap off the new inset
            // may not make TextKit lay the viewport out again.
            if #available(iOS 27.0, *) { captureGutterRows() }
        }
    }

    var highlightsCurrentLine = true {
        didSet { updateCurrentLine() }
    }

    var wrapsLines = true {
        didSet {
            guard oldValue != wrapsLines else { return }
            applyWrap()
        }
    }

    /// Holds wrapped lines at their current width while a divider beside the
    /// editor moves: TextKit re-wraps the viewport on every width, which cost
    /// more than a frame. False lays the text out at the view's width again.
    /// Unwrapped text never re-wraps, so it needs no hold.
    var holdsWrapWidth = false {
        didSet {
            guard oldValue != holdsWrapWidth, wrapsLines else { return }
            heldContainerWidth = holdsWrapWidth ? textContainer.size.width : nil
            textContainer.widthTracksTextView = !holdsWrapWidth
            if !holdsWrapWidth { applyWrap() }
        }
    }
    private var heldContainerWidth: CGFloat?

    /// A character-wide translucent block over the character under the caret
    /// (Vim Normal mode). The owner hides the system caret meanwhile, since
    /// iOS draws its own caret without asking `caretRect(for:)` for the width.
    var usesBlockCaret = false {
        didSet {
            guard oldValue != usesBlockCaret else { return }
            updateCurrentLine()
        }
    }

    /// Width of the text area lines wrap at, from the view's bounds and insets;
    /// nil when lines do not wrap.
    var wrappedTextWidth: CGFloat? {
        wrapsLines ? max(0, bounds.width - textContainerInset.left - textContainerInset.right - 2 * textContainer.lineFragmentPadding) : nil
    }

    /// The wrapped text area's width in points (nil when lines do not wrap)
    /// changed. Reported after layout, never from inside it.
    var onWrapWidthChange: (CGFloat?) -> Void = { _ in }
    private var reportedWrapWidth: CGFloat?

    /// The keyboard's space-bar trackpad began (true) or ended (false). The
    /// system draws its own floating caret meanwhile, so the owner shows it.
    var onFloatingCursorChange: (Bool) -> Void = { _ in }
    private(set) var isFloatingCursorActive = false

    let gutter = CodeEditorGutterView()
    private var gutterSnapshot = CodeEditorGutterSnapshot.empty
    private let currentLineBand = UIView()
    private let blockCursor = UIView()
    private var cachedLineIndex: CodeLineIndex?
    private var gutterWidth: CGFloat = 0
    private var revealedWidth: CGFloat = 0
    nonisolated(unsafe) private var storageObserver: NSObjectProtocol?

    init() {
        // A nil container on iOS 16+ means TextKit 2.
        super.init(frame: .zero, textContainer: nil)
        gutter.textView = self
        gutter.isUserInteractionEnabled = false
        gutter.isAccessibilityElement = false
        currentLineBand.isUserInteractionEnabled = false
        currentLineBand.isHidden = true
        blockCursor.isUserInteractionEnabled = false
        blockCursor.isHidden = true
        blockCursor.layer.cornerRadius = 2
        blockCursor.accessibilityIdentifier = "workspace-file-editor.block-cursor"
        addSubview(currentLineBand)
        addSubview(blockCursor)
        addSubview(gutter)
        textContainer.lineFragmentPadding = 4
        // "queue: .main" so a storage edit posted from any thread runs this
        // view's main-actor work on the main thread instead of trapping.
        storageObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: textStorage,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.storageDidProcessEditing() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
    }

    /// Every character change, including undo and Use Disk Version; attribute
    /// painting is ignored.
    private func storageDidProcessEditing() {
        guard textStorage.editedMask.contains(.editedCharacters) else { return }
        textDidChangeCharacters(editedRange: textStorage.editedRange, changeInLength: textStorage.changeInLength)
    }

    override var font: UIFont? {
        didSet {
            gutter.codeFont = font ?? AppFont.monoEditor
            updateInsets()
        }
    }

    /// Logical line starts for the current text, kept current edit by edit.
    var lineIndex: CodeLineIndex {
        if let cachedLineIndex { return cachedLineIndex }
        let index = CodeLineIndex(textStorage.mutableString)
        cachedLineIndex = index
        return index
    }

    /// Zero-based line and UTF-16 column of the caret.
    var caretLineAndColumn: (line: Int, column: Int) {
        lineAndColumn(at: selectedRange.location)
    }

    func lineAndColumn(at offset: Int) -> (line: Int, column: Int) {
        let caret = min(offset, textStorage.length)
        let index = lineIndex
        let line = index.line(containing: caret)
        return (line, caret - index.starts[line])
    }

    private func textDidChangeCharacters(editedRange: NSRange, changeInLength: Int) {
        let previousDigits = digits(for: cachedLineIndex?.lineCount ?? 1)
        if editedRange.location == NSNotFound {
            cachedLineIndex = nil
        } else {
            cachedLineIndex?.apply(editedRange: editedRange, changeInLength: changeInLength, in: textStorage.mutableString)
        }
        if digits(for: lineIndex.lineCount) != previousDigits { updateInsets() }
        // The relayout that follows rebuilds the gutter's rows with the new line numbers.
        setNeedsLayout()
        gutter.setNeedsDisplay()
    }

    // MARK: - Gutter rows

    /// The numbers the gutter draws now: one per paragraph TextKit laid out
    /// for the viewport, at its first row, and the number of a paragraph that
    /// starts above the top pinned to the first row still on screen.
    var gutterNumbers: [CodeEditorGutterSnapshot.Number] {
        // Before iOS 27 nothing says when the viewport finished laying out, and
        // it does so after this view's own `layoutSubviews` returns (the text
        // container is a child). Drawing runs after the whole layout phase, so
        // read the viewport when the numbers are asked for.
        if #unavailable(iOS 27.0) { gutterSnapshot = showsLineNumbers ? CodeEditorGutterSnapshot(capturing: self) : .empty }
        let top = gutter.frame.minY
        return gutterSnapshot.numbers(
            visibleTop: top,
            visibleBottom: top + gutter.bounds.height,
            rowHeight: (font ?? AppFont.monoEditor).lineHeight
        )
    }

    /// Rebuilds the gutter's rows from the viewport TextKit has laid out.
    private func captureGutterRows() {
        gutterSnapshot = showsLineNumbers ? CodeEditorGutterSnapshot(capturing: self) : .empty
        gutter.setNeedsDisplay()
    }

    /// iOS 27: the viewport finished a layout pass, which also happens when
    /// TextKit replaces estimated heights and re-anchors the viewport outside
    /// `layoutSubviews`. Earlier systems read the viewport in `gutterNumbers`.
    @available(iOS 27.0, *)
    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        captureGutterRows()
    }

    // MARK: - Layout

    /// UITextView keeps its content as wide as the view even when lines run
    /// past it, so unwrapped text could not scroll sideways. Widen it to the
    /// laid-out text; TextKit 2 lays out lazily, so this grows as rows arrive.
    override var contentSize: CGSize {
        get { super.contentSize }
        set { super.contentSize = CGSize(width: max(newValue.width, unwrappedContentWidth), height: newValue.height) }
    }

    private var unwrappedContentWidth: CGFloat {
        guard !wrapsLines, let layout = textLayoutManager else { return 0 }
        let usage = layout.usageBoundsForTextContainer
        return ceil(usage.maxX + textContainer.lineFragmentPadding + textContainerInset.left + textContainerInset.right)
    }

    override func layoutSubviews() {
        keepContainerUnwrapped()
        super.layoutSubviews()
        keepContainerUnwrapped()
        widenContentIfNeeded()
        // A width change (rotation, Split View, first layout) resets the
        // sideways offset, so bring the caret back into view. Height changes
        // with the keyboard every frame and keeps the offset; revealing then
        // would undo the user's sideways scroll.
        if bounds.width != revealedWidth {
            revealedWidth = bounds.width
            if selectedRange.length == 0 { revealHorizontally(offset: selectedRange.location) }
        }
        // Only the unobscured viewport: rows under the bars stay behind their blur.
        let insets = adjustedContentInset
        gutter.frame = CGRect(
            x: contentOffset.x,
            y: contentOffset.y + insets.top,
            width: gutterWidth,
            height: max(0, bounds.height - insets.top - insets.bottom)
        )
        bringSubviewToFront(gutter)
        gutter.setNeedsDisplay()
        updateCurrentLine()
        let wrapWidth = wrappedTextWidth
        if wrapWidth != reportedWrapWidth {
            reportedWrapWidth = wrapWidth
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                onWrapWidthChange(reportedWrapWidth)
            }
        }
    }

    /// Re-sets the content size so the widening setter sees text laid out
    /// since UITextView last sized it.
    private func widenContentIfNeeded() {
        if !wrapsLines, contentSize.width < unwrappedContentWidth { contentSize = super.contentSize }
    }

    /// Selection moved: repaint the current line and its number, and keep an
    /// unwrapped caret in view sideways. A range is left alone so a touch
    /// drag of the selection handles is never fought; Vim's Visual mode
    /// reveals its moving end itself.
    func selectionDidMove() {
        if selectedRange.length == 0 { revealHorizontally(offset: selectedRange.location) }
        updateCurrentLine()
        gutter.setNeedsDisplay()
    }

    /// UITextView follows the caret only vertically. Unwrapped, also keep the
    /// caret at `offset` in view sideways, clear of the gutter that covers the
    /// left edge; when it fits on the first screen, scroll all the way back.
    func revealHorizontally(offset: Int) {
        guard !wrapsLines, bounds.width > 0,
              let position = position(from: beginningOfDocument, offset: min(offset, textStorage.length)) else { return }
        let caret = caretRect(for: position)
        guard !caret.isNull, !caret.isInfinite else { return }
        // Measuring the caret may lay out a line wider than the content so far.
        widenContentIfNeeded()
        let margin = font?.pointSize ?? 15
        let minX = -adjustedContentInset.left
        let maxX = max(minX, contentSize.width + adjustedContentInset.right - bounds.width)
        var x = contentOffset.x
        if caret.minX < x + gutterWidth + margin {
            x = caret.maxX <= minX + bounds.width - margin ? minX : caret.minX - gutterWidth - margin
        } else if caret.maxX > x + bounds.width - margin {
            x = caret.maxX - bounds.width + margin
        }
        x = min(max(minX, x), maxX)
        if x != contentOffset.x { contentOffset.x = x }
    }

    private func digits(for lineCount: Int) -> Int {
        max(2, String(lineCount).count)
    }

    private func updateInsets() {
        let font = self.font ?? AppFont.monoEditor
        let numberFont = CodeEditorGutterView.numberFont(for: font)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: numberFont]).width
        gutterWidth = showsLineNumbers ? ceil(CGFloat(digits(for: lineIndex.lineCount)) * digitWidth + 22) : 0
        let leading: CGFloat = showsLineNumbers ? gutterWidth + 6 : 12
        let insets = UIEdgeInsets(top: 12, left: leading, bottom: 24, right: 12)
        if textContainerInset != insets { textContainerInset = insets }
        setNeedsLayout()
    }

    private static let unwrappedContainerWidth: CGFloat = 100_000

    private func applyWrap() {
        textContainer.widthTracksTextView = wrapsLines
        alwaysBounceHorizontal = !wrapsLines
        showsHorizontalScrollIndicator = !wrapsLines
        if wrapsLines {
            let width = max(0, bounds.width - textContainerInset.left - textContainerInset.right)
            textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            contentOffset.x = -adjustedContentInset.left
            contentSize.width = bounds.width
        } else {
            keepContainerUnwrapped()
        }
        setNeedsLayout()
    }

    /// UITextView fits its container to the view on frame and inset changes
    /// even with `widthTracksTextView` off, which rewrapped unwrapped text on
    /// the next layout (opening the editor, a caret move that relaid it out).
    /// Held wrapped text (`holdsWrapWidth`) keeps its container the same way.
    private func keepContainerUnwrapped() {
        if wrapsLines, holdsWrapWidth, let held = heldContainerWidth {
            if textContainer.size.width != held {
                textContainer.size = CGSize(width: held, height: .greatestFiniteMagnitude)
            }
            return
        }
        guard !wrapsLines, textContainer.size.width != Self.unwrappedContainerWidth else { return }
        textContainer.size = CGSize(width: Self.unwrappedContainerWidth, height: .greatestFiniteMagnitude)
    }

    /// The band covers the caret's whole logical line, wrapped rows included.
    private func updateCurrentLine() {
        updateBlockCursor()
        guard highlightsCurrentLine, selectedRange.length == 0, isFirstResponder || usesBlockCaret,
              let frame = fragmentFrame(containing: selectedRange.location) else {
            currentLineBand.isHidden = true
            return
        }
        currentLineBand.isHidden = false
        currentLineBand.frame = CGRect(
            x: contentOffset.x,
            y: frame.minY + textContainerInset.top,
            width: bounds.width,
            height: max(frame.height, font?.lineHeight ?? 18)
        )
        sendSubviewToBack(currentLineBand)
    }

    /// Container-space frame of the paragraph that holds `offset`.
    func fragmentFrame(containing offset: Int) -> CGRect? {
        guard let layout = textLayoutManager, let content = layout.textContentManager else { return nil }
        let documentStart = content.documentRange.location
        guard let location = content.location(documentStart, offsetBy: min(offset, textStorage.length)) else { return nil }
        if let fragment = layout.textLayoutFragment(for: location) {
            return fragment.layoutFragmentFrame
        }
        // The empty line after a trailing break has no fragment; use the caret.
        guard let position = self.position(from: beginningOfDocument, offset: offset) else { return nil }
        let caret = super.caretRect(for: position)
        return CGRect(x: 0, y: caret.minY - textContainerInset.top, width: bounds.width, height: caret.height)
    }

    // MARK: - Block cursor

    // The space-bar trackpad is UIKit's own floating cursor, the precise
    // caret movement a real text view gets for free (the SSH terminal, which
    // has no text view, emulates it with arrow keys).
    override func beginFloatingCursor(at point: CGPoint) {
        super.beginFloatingCursor(at: point)
        isFloatingCursorActive = true
        updateBlockCursor()
        onFloatingCursorChange(true)
    }

    override func endFloatingCursor() {
        super.endFloatingCursor()
        isFloatingCursorActive = false
        onFloatingCursorChange(false)
        updateBlockCursor()
    }

    private func updateBlockCursor() {
        guard usesBlockCaret, !isFloatingCursorActive, selectedRange.length == 0,
              let position = position(from: beginningOfDocument, offset: selectedRange.location) else {
            blockCursor.isHidden = true
            return
        }
        let caret = caretRect(for: position)
        guard !caret.isNull, !caret.isInfinite else {
            blockCursor.isHidden = true
            return
        }
        let font = self.font ?? AppFont.monoEditor
        let width = max(2, ("M" as NSString).size(withAttributes: [.font: font]).width)
        blockCursor.isHidden = false
        blockCursor.frame = CGRect(x: caret.minX, y: caret.minY, width: width, height: caret.height)
        bringSubviewToFront(blockCursor)
        bringSubviewToFront(gutter)
    }

    // MARK: - Input

    override func insertText(_ text: String) {
        if markedTextRange == nil, inputHandler?.codeEditor(self, handleInsert: text) == true { return }
        super.insertText(text)
    }

    override func deleteBackward() {
        if markedTextRange == nil, inputHandler?.codeEditorHandleDeleteBackward(self) == true { return }
        super.deleteBackward()
    }

    override var keyCommands: [UIKeyCommand]? {
        (super.keyCommands ?? []) + (inputHandler?.codeEditorKeyCommands(self) ?? [])
    }

    @objc func performEditorKeyCommand(_ sender: UIKeyCommand) {
        guard let command = sender.propertyList as? String else { return }
        inputHandler?.codeEditor(self, perform: command)
    }
}
