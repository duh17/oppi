import CoreGraphics
import Foundation
import GhosttyVt

struct SSHTerminalGeometry: Equatable, Sendable {
    var columns = 80
    var rows = 24
    var cellWidth = 8
    var cellHeight = 17
    var pixelWidth: Int { columns * cellWidth }
    var pixelHeight: Int { rows * cellHeight }
}

/// The style bits the renderer draws, one byte per cell. libghostty's
/// `GhosttyStyle` is 16 bytes and its colors arrive already resolved in the
/// cell, so only these flags are kept.
struct SSHTerminalCellStyle: Equatable {
    private var bits: UInt8 = 0

    init() {}

    init(_ style: GhosttyStyle) {
        // GHOSTTY_STYLE_FLAG_* are cast macros Swift does not import; bits per
        // ghostty/vt/style.h: 0-2 bold/italic/faint, 4-6 inverse/invisible/strike, 3-bit underline kind at the shift.
        let flags = style.flags
        if flags & (1 << 0) != 0 { bits |= 1 << 0 }
        if flags & (1 << 1) != 0 { bits |= 1 << 1 }
        if flags & (1 << 2) != 0 { bits |= 1 << 2 }
        if flags & (1 << 4) != 0 { bits |= 1 << 3 }
        if flags & (1 << 5) != 0 { bits |= 1 << 4 }
        if flags & (1 << 6) != 0 { bits |= 1 << 5 }
        if flags & UInt16(0x7 << GHOSTTY_STYLE_UNDERLINE_SHIFT) != 0 { bits |= 1 << 6 }
    }

    var bold: Bool { bits & (1 << 0) != 0 }
    var italic: Bool { bits & (1 << 1) != 0 }
    var faint: Bool { bits & (1 << 2) != 0 }
    var inverse: Bool { bits & (1 << 3) != 0 }
    var invisible: Bool { bits & (1 << 4) != 0 }
    var strikethrough: Bool { bits & (1 << 5) != 0 }
    /// Any underline kind; the renderer draws every kind as a single line.
    var underline: Bool { bits & (1 << 6) != 0 }
}

/// 32 bytes per cell: fields are declared largest first so Swift packs them.
struct SSHTerminalCell {
    /// Set only for combining / multi-scalar cells. Plain ASCII never allocates.
    let cluster: String?
    /// 0 when empty or when `cluster` holds a multi-scalar grapheme.
    let scalar: UInt32
    let foreground: GhosttyColorRgb
    let background: GhosttyColorRgb
    private let columns: UInt8
    let style: SSHTerminalCellStyle

    init(
        scalar: UInt32, cluster: String?, columns: UInt8,
        foreground: GhosttyColorRgb, background: GhosttyColorRgb, style: SSHTerminalCellStyle
    ) {
        self.cluster = cluster
        self.scalar = scalar
        self.foreground = foreground
        self.background = background
        self.columns = columns
        self.style = style
    }

    /// 2 for a wide character, 0 for its spacer, else 1.
    var width: Int { Int(columns) }

    var text: String {
        if let cluster { return cluster }
        guard scalar != 0, let unit = Unicode.Scalar(scalar) else { return "" }
        return String(unit)
    }
}

struct SSHTerminalFrame {
    /// Viewport rows, then `rowsBelowViewport` history rows under them. A
    /// history scroll that stops between rows shifts the grid up by part of a
    /// row and draws those into the gap at the bottom.
    let rows: [[SSHTerminalCell]]
    let rowsBelowViewport: Int
    let cursor: GhosttyRenderStateCursor
    let background: GhosttyColorRgb
    /// Rows rebuilt on this snapshot. Empty when the picture did not change.
    let rebuiltRows: IndexSet
    /// Kitty graphics on this screen. Nil when there is nothing stored, so a
    /// terminal that never shows an image pays nothing for the feature.
    let kitty: SSHTerminalKittySnapshot?
    /// libghostty's kitty store for this frame, borrowed like the pixels it holds
    /// and valid only until the terminal is mutated. It is fetched per frame and
    /// never kept in a snapshot: a reset frees the alternate screen's storage, so
    /// an old handle can dangle. Nil while synchronized output holds the picture,
    /// where a miss must wait for the release instead of reading the live store.
    let kittyGraphics: GhosttyKittyGraphics?

    /// Changes whenever image storage changes, so a repaint can be gated on it
    /// even when no text row moved.
    var kittyGeneration: UInt64 { kitty?.generation ?? 0 }
}

/// Output slots for the batched per-cell reads in `SSHTerminalEngine.readRow`.
/// Allocated once per engine with the key and value arrays already pointing at
/// them, so reading a cell builds no Swift array and allocates nothing.
private final class SSHTerminalCellReads {
    static let cellKeyCount = 4
    static let styleKeyCount = 3

    /// One raw cell's decode, read back as a single value. The C enums are
    /// int-sized (32-bit), imported as `UInt32`, so the tag and width land in `UInt32` fields and compare as
    /// plain integers: a comparison of the imported enum structs is a generic
    /// `RawRepresentable` call per cell in unoptimized builds.
    struct Decoded {
        var codepoint: UInt32 = 0
        var tag: UInt32 = 0
        var wide: UInt32 = 0
        var styled = false
    }

    let decoded = UnsafeMutablePointer<Decoded>.allocate(capacity: 1)
    let style = UnsafeMutablePointer<GhosttyStyle>.allocate(capacity: 1)
    let foreground = UnsafeMutablePointer<GhosttyColorRgb>.allocate(capacity: 1)
    let background = UnsafeMutablePointer<GhosttyColorRgb>.allocate(capacity: 1)
    /// A raw cell's codepoint, content tag, width and styling: a pure decode
    /// of the packed value that cannot fail.
    let cellKeys = UnsafeMutablePointer<GhosttyCellData>.allocate(capacity: cellKeyCount)
    let cellValues = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: cellKeyCount)
    /// A styled cell's style, then its colors, which fail when unset. The
    /// batch stops at the first failure, so fg goes first: colored text on the
    /// default background, the common styled cell, then takes one call.
    let styleKeys = UnsafeMutablePointer<GhosttyRenderStateRowCellsData>.allocate(capacity: styleKeyCount)
    let styleValues = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: styleKeyCount)

    init() {
        decoded.initialize(to: Decoded())
        let base = UnsafeMutableRawPointer(decoded)
        style.initialize(to: GhosttyStyle())
        foreground.initialize(to: GhosttyColorRgb())
        background.initialize(to: GhosttyColorRgb())
        cellKeys.initialize(from: [
            GHOSTTY_CELL_DATA_CODEPOINT, GHOSTTY_CELL_DATA_CONTENT_TAG,
            GHOSTTY_CELL_DATA_WIDE, GHOSTTY_CELL_DATA_HAS_STYLING,
        ], count: Self.cellKeyCount)
        let fields: [PartialKeyPath<Decoded>] = [\.codepoint, \.tag, \.wide, \.styled]
        cellValues.initialize(from: fields.map { field in
            guard let offset = MemoryLayout<Decoded>.offset(of: field) else {
                preconditionFailure("Decoded.\(field) has no stored offset")
            }
            return base + offset
        }, count: Self.cellKeyCount)
        styleKeys.initialize(from: [
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
        ], count: Self.styleKeyCount)
        styleValues.initialize(from: [
            UnsafeMutableRawPointer(style), UnsafeMutableRawPointer(foreground),
            UnsafeMutableRawPointer(background),
        ], count: Self.styleKeyCount)
    }

    deinit {
        for pointer: UnsafeMutableRawPointer in [
            .init(decoded), .init(style),
            .init(foreground), .init(background), .init(cellKeys), .init(cellValues),
            .init(styleKeys), .init(styleValues),
        ] {
            pointer.deallocate()
        }
    }
}

/// Separate from the passive log owner. All C access (including callbacks and
/// borrowed render data) runs synchronously on MainActor. Frames own their text
/// and value structs; no borrowed pointer escapes to UIKit. Paint is coalesced
/// by the surface, never interpretation. Effects start NULL and only the
/// entries below gain authority. Clipboard access is write-only: a remote
/// copy (OSC 52, as Herdr and tmux forward it) of UTF-8 text to the standard
/// clipboard reaches `copied`; there is no read callback, so the host can never
/// see this device's clipboard.
@MainActor
final class SSHTerminalEngine {
    static let maximumPasteBytes = 64 * 1024
    static let maximumCopyBytes = 1024 * 1024
    /// Bytes of decoded Kitty images kept per screen. Enough for a handful of
    /// full-window pictures (`kitten icat`, chafa, Pi image output); libghostty
    /// evicts the oldest images past this and rejects anything larger. It bounds
    /// what is stored, not what receiving costs: libghostty buffers up to
    /// 400 MiB of received data and inflates up to 400 MiB more while an image
    /// arrives (PNG decoding itself is held to this limit). Only the direct
    /// transmission medium is enabled, so this is never backed by a local file.
    static let kittyImageStorageLimit = SSHTerminalKittyGraphics.imageStorageLimitBytes
    /// Scrollback kept per terminal (every terminal, not only Rex panes), in
    /// Ghostty page bytes. A day-long agent pane in Rex (28,991 rows at 49
    /// columns, measured) takes 13 MiB of pages; at 8 MiB Oppi kept only its
    /// newest 18,339 rows of a history it had already downloaded. 32 MiB keeps
    /// about twice that pane (some 70,000 phone-width rows) and is the most
    /// one terminal's text can hold, so a few open terminals stay well inside
    /// a phone's budget; Rex itself keeps about 64 MiB at the Mac's width.
    /// The cap counts a page's full size even while it is compressed (see
    /// `beginRestore`): compression saves memory, it does not fit more rows.
    static let historyLimitBytes = 32 * 1024 * 1024
    /// Receives a remote copy after the triggering write has been interpreted.
    var copied: (String) -> Void = { _ in }
    /// The last copy of the current write; only the newest one matters.
    private var pendingCopy: String?
    private var terminal: GhosttyTerminal?
    private var render: GhosttyRenderState?
    private var rowIterator: GhosttyRenderStateRowIterator?
    private var cells: GhosttyRenderStateRowCells?
    private let cellReads = SSHTerminalCellReads()
    private var encoder: GhosttyKeyEncoder?
    private var mouseEncoder: GhosttyMouseEncoder?
    private var selectionGesture: GhosttySelectionGesture?
    private var selectionPress: GhosttySelectionGestureEvent?
    private var selectionDrag: GhosttySelectionGestureEvent?
    private var selectionRelease: GhosttySelectionGestureEvent?
    private var replies = [Data]()
    private var live = true
    private var titleChanged = false
    private var pwdChanged = false
    private var heldSince: ContinuousClock.Instant?
    private let sink: (Data) -> Void
    private(set) var title = ""
    /// The shell's working directory as a local path, from OSC 7. Only a
    /// `file:` URL becomes a path: the raw OSC value is whatever bytes the
    /// shell emitted, and a bare path or another scheme leaves this empty so
    /// relative paths stay unopenable rather than guessed.
    private(set) var workingDirectory = ""
    /// The machine the first usable OSC 7 report named on this connection. A
    /// later report from another machine (a nested ssh, a tmux session on a
    /// different host) leaves the folder unknown instead of resolving this
    /// server's paths against it.
    private(set) var workingDirectoryHost: String?
    /// The latest OSC 7 report named a machine other than the first one (a
    /// nested ssh), so the folder is unknown. Cleared by a usable report.
    private(set) var workingDirectoryFromOtherHost = false
    /// OSC 7501 records for this terminal. Outlives `close()` so `done`/`error`
    /// records can still be shown after the program exits.
    let programStatus = SSHTerminalProgramStatusStore()
    /// The program's OSC 9;4 progress. Cleared by RIS and when the process ends.
    let progress = SSHTerminalProgressStore()
    /// OSC 9 / OSC 777 notifications and BEL from this terminal.
    let alerts = SSHTerminalAlertFeed()
    private(set) var geometry: SSHTerminalGeometry
    private(set) var following = true
    /// Bumped by anything that can change the picture. The display link repaints
    /// when it moved, so output never invalidates SwiftUI.
    private(set) var changeCount = 0
    /// Bumped by the output the shell wrote, and by nothing else. A resize, a
    /// scroll, and a recolour move `changeCount` too, and secure entry's "two
    /// pictures have to agree" rule counts these instead: a layout picture must
    /// not stand in for the second look at a prompt that is still live.
    private(set) var outputChangeCount = 0
    /// Starts the grid display link. Without this, an idle-paused link never
    /// sees PTY output, scroll, or resize.
    var onPictureChange: (() -> Void)?
    var dark = true
    var renderHeld: Bool { heldSince != nil }
    /// Viewport rows from the last `frame()`. Dirty rows replace one entry.
    private var cachedRows: [[SSHTerminalCell]] = []
    private var cachedCursor: GhosttyRenderStateCursor?
    /// `changeCount` the cached rows cover, so text read between paints knows
    /// when it needs a snapshot of its own.
    private var cachedRowsChangeCount = -1
    /// Kitty graphics cache: the snapshot is replaced when its store or the
    /// viewport geometry changed, never re-read per frame otherwise.
    private var kittySnapshot: SSHTerminalKittySnapshot?
    private var kittyStoreGeneration: UInt64 = .max
    private var kittyViewportTop = -1
    private var kittyStoreColumns = 0
    private var kittyStoreRows = 0
    private var kittyStoreCellWidth = 0
    private var kittyStoreCellHeight = 0
    /// Placement reads, for the perf bench and tests: unchanged frames must not
    /// walk the placement list again.
    private(set) var kittyPlacementReadCount = 0
    /// Image IDs this screen's store still holds in libghostty, per screen. The
    /// main and alternate screens keep separate stores, so a toggle must not
    /// empty the set the other screen's textures are pruned against.
    private var primaryKittyImageIDs = Set<UInt32>()
    private var alternateKittyImageIDs = Set<UInt32>()

    /// The active screen's stored IDs.
    private var activeKittyImageIDs: Set<UInt32> {
        get { alternateScreen ? alternateKittyImageIDs : primaryKittyImageIDs }
        set {
            if alternateScreen {
                alternateKittyImageIDs = newValue
            } else {
                primaryKittyImageIDs = newValue
            }
        }
    }

    /// Which screen the cached store generation belongs to, so a reset can be
    /// told apart from a switch to a screen that has never held an image.
    private var kittyStoreScreenIsAlternate: Bool?
    /// Resize and scroll move every row; rebuild the whole grid.
    private var forceFullRebuild = true
    /// A snapshot's history and image pixels still arriving (`continueRestore`).
    /// The decoder borrows `terminal` and must be freed before it.
    private var snapshotDecoder: GhosttySnapshotDecoder?
    private var snapshotFeed: SSHTerminalSnapshotFeed?
    /// The restored terminal's width while its history arrives. Ghostty drops
    /// every later history page of a terminal whose width changed since READY,
    /// so a resize keeps this width until the snapshot is complete.
    private var restoringColumns: Int?
    /// The last `setColors`, applied again to a terminal `beginRestore` brings in.
    private var defaultColors: Colors?

    init(geometry: SSHTerminalGeometry = .init(), sink: @escaping (Data) -> Void) throws {
        self.geometry = geometry
        self.sink = sink
        guard ghostty_terminal_new(nil, &terminal, UInt16(geometry.columns), UInt16(geometry.rows)) == GHOSTTY_SUCCESS,
              ghostty_render_state_new(nil, &render) == GHOSTTY_SUCCESS,
              ghostty_render_state_row_iterator_new(nil, &rowIterator) == GHOSTTY_SUCCESS,
              ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS,
              ghostty_key_encoder_new(nil, &encoder) == GHOSTTY_SUCCESS,
              ghostty_mouse_encoder_new(nil, &mouseEncoder) == GHOSTTY_SUCCESS,
              ghostty_selection_gesture_new(nil, &selectionGesture) == GHOSTTY_SUCCESS,
              ghostty_selection_gesture_event_new(nil, &selectionPress, GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS) == GHOSTTY_SUCCESS,
              ghostty_selection_gesture_event_new(nil, &selectionDrag, GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG) == GHOSTTY_SUCCESS,
              ghostty_selection_gesture_event_new(nil, &selectionRelease, GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE) == GHOSTTY_SUCCESS else {
            throw SSHTerminalError.engineUnavailable
        }
        configureTerminal(restored: false)
        // Two rows under the viewport cover a grid shifted up by up to one row
        // plus the part-row strip under the last whole row. libghostty only
        // captures rows that exist, so the live screen reads none.
        var overscan = GhosttyRenderStateOverscan(above: 0, below: 2)
        ghostty_render_state_set(render, GHOSTTY_RENDER_STATE_OPT_OVERSCAN, &overscan)
    }

    /// Everything this engine sets on its libghostty terminal: callbacks, size,
    /// history limit, modes, and image rules. A `restored` terminal keeps the
    /// modes its snapshot carried; only the RIS defaults are set.
    private func configureTerminal(restored: Bool) {
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(self).toOpaque())
        installEffects()
        // Apply the cell pixel size now, not only on the first remote resize:
        // Kitty placement geometry is computed in terminal pixels, so a zero
        // cell size would collapse every image until the first resize.
        applyTerminalSize()
        var historyLimit = Self.historyLimitBytes
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &historyLimit)
        // Ghostty default: DEC 1007 on. Set both the live value and the RIS
        // restore so less/man/git-log pagers keep alternate scroll.
        var altScroll = GhosttyTerminalModeConfig(mode: ghostty_mode_new(1007, false), value: true)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &altScroll)
        if !restored { ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &altScroll) }
        // Kitty graphics: PNG decoding through ImageIO, a bounded image store,
        // and only the direct (t=d) medium. The file, temporary-file and
        // shared-memory mediums would let a remote host make this device read
        // local files, so they stay off; libghostty answers such a transmission
        // with `EINVAL: unsupported medium`.
        SSHTerminalKittyPNGDecoder.install()
        var imageStorage = UInt64(Self.kittyImageStorageLimit)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageStorage)
        var localMediums = false
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &localMediums)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &localMediums)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, nil)
    }

    /// Replaces the terminal with the one a Ghostty snapshot's renderable part
    /// describes (a Rex pane's screen, modes, and cursor: every record through
    /// READY), configured as this engine's own and sized to this screen. Its
    /// older history and image pixels follow through `continueRestore`, so the
    /// screen draws before they arrive. The terminal before it is dropped:
    /// nothing on it outlives the call, and neither does a restore it was in.
    func beginRestore(_ prefix: Data) throws {
        // The terminal it restored into is about to go; it needs no resize.
        restoringColumns = nil
        abandonRestore()
        let feed = SSHTerminalSnapshotFeed(prefix: prefix)
        var decoder: GhosttySnapshotDecoder?
        let reader = GhosttyReader(read: snapshotFeedRead, userdata: Unmanaged.passUnretained(feed).toOpaque())
        guard ghostty_snapshot_decoder_new(nil, &decoder, reader) == GHOSTTY_SUCCESS, let decoder else {
            throw SSHTerminalError.engineUnavailable
        }
        var imageStorage = UInt64(Self.kittyImageStorageLimit)
        ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageStorage)
        // A restored history page is compressed as it arrives, and opens again
        // by itself when it is drawn, selected, or copied, then stays open (this
        // engine never compresses it again). Measured on that 28,991-row pane in
        // the simulator: 13 MiB of pages held in 2.5 MiB until scrolled to, the
        // restore 3 to 5 ms longer, the same text selected and copied, and
        // no frame cost above run-to-run noise for a screenful deep in history
        // or a fling through all of it.
        var compressHistory = true
        ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_COMPRESS_HISTORY, &compressHistory)
        var restored: GhosttyTerminal?
        guard ghostty_snapshot_decoder_ready(decoder, &restored) == GHOSTTY_SUCCESS, let restored else {
            ghostty_snapshot_decoder_free(decoder)
            throw SSHTerminalError.snapshotUnreadable
        }
        // The selection gesture tracks places in the old terminal's pages. The
        // render state copies what it reads on every update and is rebuilt in
        // full below (`forceFullRebuild`), so it carries over.
        var gesture: GhosttySelectionGesture?
        guard ghostty_selection_gesture_new(nil, &gesture) == GHOSTTY_SUCCESS else {
            ghostty_snapshot_decoder_free(decoder)
            ghostty_terminal_free(restored)
            throw SSHTerminalError.engineUnavailable
        }
        ghostty_selection_gesture_free(selectionGesture, terminal)
        ghostty_terminal_free(terminal)
        terminal = restored
        selectionGesture = gesture
        snapshotDecoder = decoder
        snapshotFeed = feed
        var columns: UInt16 = 0
        ghostty_terminal_get(restored, GHOSTTY_TERMINAL_DATA_COLS, &columns)
        restoringColumns = Int(columns)
        configureTerminal(restored: true)
        if let colors = defaultColors {
            setColors(colors)
        }
        // What the program reported lived in the terminal that was dropped,
        // and the snapshot carries none of it: a pane swapped in must not show
        // the status, progress, or OSC 7 machine of the one before. Its own
        // program reports again, as at the first open.
        programStatus.removeAll()
        progress.reset()
        workingDirectoryHost = nil
        heldSince = nil
        following = true
        cachedRows = []
        cachedCursor = nil
        cachedRowsChangeCount = -1
        kittySnapshot = nil
        kittyStoreGeneration = .max
        kittyStoreScreenIsAlternate = nil
        primaryKittyImageIDs = []
        alternateKittyImageIDs = []
        forceFullRebuild = true
        // The snapshot carries the title and folder; no callback announces them.
        titleChanged = true
        pwdChanged = true
        readTitleAndFolder()
        notePictureChange(output: true)
    }

    /// Adds whole snapshot records that follow READY (older history pages,
    /// image pixels), decoding every one whose bytes are all here. True once
    /// the snapshot is complete, or when no restore is in progress. A record
    /// that does not decode ends the restore and throws; the terminal keeps the
    /// screen and whatever history came before it.
    @discardableResult
    func continueRestore(_ records: Data) throws -> Bool {
        guard let decoder = snapshotDecoder, let feed = snapshotFeed else { return true }
        feed.append(records: records)
        var stepped = false
        defer {
            if stepped {
                forceFullRebuild = true
                notePictureChange()
            }
        }
        while feed.canStep {
            let result = ghostty_snapshot_decoder_next(decoder)
            stepped = true
            if result == GHOSTTY_NO_VALUE {
                abandonRestore()
                return true
            }
            guard result == GHOSTTY_SUCCESS else {
                abandonRestore()
                throw SSHTerminalError.snapshotUnreadable
            }
            feed.stepped()
        }
        return false
    }

    /// Ends a restore in progress, keeping the history it brought, and gives
    /// the terminal this screen's width if it was held for the decoder.
    private func abandonRestore() {
        guard let decoder = snapshotDecoder else { return }
        ghostty_snapshot_decoder_free(decoder)
        snapshotDecoder = nil
        snapshotFeed = nil
        if let columns = restoringColumns {
            restoringColumns = nil
            guard columns != geometry.columns else { return }
            applyTerminalSize()
            forceFullRebuild = true
        }
    }

    /// Sizes the terminal to `geometry`, but at the width a snapshot was
    /// restored at while its history is still arriving (`restoringColumns`).
    private func applyTerminalSize() {
        ghostty_terminal_resize(terminal, UInt16(restoringColumns ?? geometry.columns), UInt16(geometry.rows),
                                UInt32(geometry.cellWidth), UInt32(geometry.cellHeight))
    }

    isolated deinit {
        // The decoder borrows the terminal.
        ghostty_snapshot_decoder_free(snapshotDecoder)
        ghostty_selection_gesture_event_free(selectionRelease)
        ghostty_selection_gesture_event_free(selectionDrag)
        ghostty_selection_gesture_event_free(selectionPress)
        ghostty_selection_gesture_free(selectionGesture, terminal)
        ghostty_mouse_encoder_free(mouseEncoder)
        ghostty_key_encoder_free(encoder)
        ghostty_render_state_row_cells_free(cells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(render)
        ghostty_terminal_free(terminal)
    }

    func close() {
        live = false
        // Nothing reads the history still arriving: drop the decoder and its buffered records.
        abandonRestore()
        replies.removeAll()
        pendingCopy = nil
        programStatus.processEnded()
        progress.reset()
    }

    private func notePictureChange(output: Bool = false) {
        changeCount &+= 1
        if output { outputChangeCount &+= 1 }
        onPictureChange?()
    }

    func receive(_ bytes: Data) {
        guard live else { return }
        notePictureChange(output: true)
        bytes.withUnsafeBytes { buffer in
            ghostty_terminal_vt_write(terminal, buffer.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        readTitleAndFolder()
        // Callbacks copy only. No channel write, await, blocking or vt reentry
        // occurs until the triggering vt_write has returned.
        flushReplies()
        if let text = pendingCopy {
            pendingCopy = nil
            if live { copied(text) }
        }
    }

    /// Reads the title and OSC 7 folder the terminal's callbacks flagged as changed.
    private func readTitleAndFolder() {
        if titleChanged {
            var value = GhosttyString()
            if ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_TITLE, &value) == GHOSTTY_SUCCESS {
                if let ptr = value.ptr, value.len > 0 {
                    let raw = String(decoding: UnsafeBufferPointer(start: ptr, count: value.len), as: UTF8.self)
                    title = SSHTerminalDisplayText.sanitized(raw, limit: SSHTerminalDisplayText.titleLimit)
                } else {
                    title = ""
                }
            }
            titleChanged = false
        }
        if pwdChanged {
            var value = GhosttyString()
            if ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_PWD, &value) == GHOSTTY_SUCCESS,
               let report = SSHTerminalWorkingDirectory.report(from: Self.copy(value)) {
                if workingDirectoryHost == nil, !report.isLocal {
                    workingDirectoryHost = report.host
                }
                workingDirectory = report.folder(firstHost: workingDirectoryHost) ?? ""
                workingDirectoryFromOtherHost = workingDirectory.isEmpty
            } else {
                workingDirectory = ""
                workingDirectoryFromOtherHost = false
            }
            pwdChanged = false
        }
    }

    func resize(_ value: SSHTerminalGeometry) {
        geometry = value
        notePictureChange()
        forceFullRebuild = true
        applyTerminalSize()
        flushReplies()
    }

    /// One set of default colors, so a channel can hold them for panes whose
    /// terminals it opens later (`SSHTerminalChannel.setColors`).
    struct Colors: Sendable {
        var foreground: GhosttyColorRgb
        var background: GhosttyColorRgb
        var dark: Bool
        var palette: [UInt8: GhosttyColorRgb] = [:]
        var cursor: GhosttyColorRgb?
    }

    /// The default colors. `palette` entries replace the built-in 256-color
    /// palette's, `cursor` the cursor's default; nil keeps libghostty's own.
    /// A program's OSC 4, 10 and 11 still change colors on top of these; the renderer does not read OSC 12.
    func setColors(
        foreground: GhosttyColorRgb,
        background: GhosttyColorRgb,
        dark: Bool,
        palette: [UInt8: GhosttyColorRgb] = [:],
        cursor: GhosttyColorRgb? = nil
    ) {
        setColors(Colors(foreground: foreground, background: background, dark: dark, palette: palette, cursor: cursor))
    }

    func setColors(_ colors: Colors) {
        self.dark = colors.dark
        let palette = colors.palette
        defaultColors = colors
        defer {
            notePictureChange()
            forceFullRebuild = true
        }
        var foreground = colors.foreground
        var background = colors.background
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        if var cursor = colors.cursor {
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)
        } else {
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, nil)
        }
        // NULL resets to the built-in palette, which is the base a theme's
        // entries go on top of.
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil)
        guard !palette.isEmpty else { return }
        var colors = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
        guard colors.withUnsafeMutableBufferPointer({ buffer in
            ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, buffer.baseAddress) == GHOSTTY_SUCCESS
        }) else { return }
        for (index, color) in palette { colors[Int(index)] = color }
        colors.withUnsafeMutableBufferPointer { buffer in
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, buffer.baseAddress)
        }
    }

    func scroll(rows: Int) {
        following = false // A drag, not output, owns follow state.
        notePictureChange()
        forceFullRebuild = true
        var value = GhosttyTerminalScrollViewportValue()
        value.delta = rows
        ghostty_terminal_scroll_viewport(terminal, .init(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, value: value))
    }

    /// Absolute row in the same space as `scrollbar.offset`.
    func scrollToRow(_ row: Int) {
        notePictureChange()
        forceFullRebuild = true
        var value = GhosttyTerminalScrollViewportValue()
        value.row = max(0, row)
        ghostty_terminal_scroll_viewport(terminal, .init(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, value: value))
        var active = false
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active)
        following = active
    }

    func backToLive() {
        following = true
        notePictureChange()
        forceFullRebuild = true
        ghostty_terminal_scroll_viewport(terminal, .init(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, value: .init()))
    }

    var scrollbar: GhosttyTerminalScrollbar {
        var value = GhosttyTerminalScrollbar()
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &value)
        return value
    }

    var alternateScreen: Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    func mode(_ mode: GhosttyMode) -> Bool {
        var config = GhosttyTerminalModeConfig(mode: mode, value: false)
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &config)
        return config.value
    }

    var alternateScroll: Bool { mode(ghostty_mode_new(1007, false)) }

    var scrollAction: SSHTerminalScrollAction {
        SSHTerminalScrollAction.resolve(
            altScreen: alternateScreen,
            mouseReporting: mouseTracking,
            alternateScroll: alternateScroll
        )
    }

    func frame() -> SSHTerminalFrame {
        if let since = heldSince, since.duration(to: .now) >= .seconds(1) {
            var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2026, false), value: false)
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &mode)
            heldSince = nil
        }
        if heldSince == nil { ghostty_render_state_update(render, terminal) }
        var background = GhosttyColorRgb()
        var foreground = GhosttyColorRgb()
        var cursor = GhosttyRenderStateCursor()
        cursor.size = MemoryLayout<GhosttyRenderStateCursor>.size
        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        var cols: UInt16 = 0
        var rowCount: UInt16 = 0
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND, &background)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND, &foreground)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_COLS, &cols)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_ROWS, &rowCount)
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator)
        var overscan = GhosttyRenderStateOverscan()
        ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_OVERSCAN, &overscan)
        let captured = Int(rowCount) + Int(overscan.below)
        let full = forceFullRebuild || cachedRows.isEmpty || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL
            || cachedRows.count != captured || (cachedRows.first?.count ?? 0) != Int(cols)
        var rebuilt = IndexSet()
        if full {
            var rows = [[SSHTerminalCell]]()
            rows.reserveCapacity(captured)
            var y = 0
            while ghostty_render_state_row_iterator_next(rowIterator) {
                rows.append(readRow(foreground: foreground, background: background))
                rebuilt.insert(y)
                y += 1
            }
            cachedRows = rows
            forceFullRebuild = false
        } else if dirty == GHOSTTY_RENDER_STATE_DIRTY_PARTIAL {
            var y: UInt16 = 0
            while ghostty_render_state_row_iterator_next_dirty(rowIterator, &y) {
                let row = readRow(foreground: foreground, background: background)
                let index = Int(y)
                if cachedRows.indices.contains(index) {
                    cachedRows[index] = row
                    rebuilt.insert(index)
                }
            }
        }
        cachedRowsChangeCount = changeCount
        if let old = cachedCursor, !Self.sameCursor(old, cursor) {
            if old.viewport_has_value { rebuilt.insert(Int(old.viewport_y)) }
            if cursor.viewport_has_value { rebuilt.insert(Int(cursor.viewport_y)) }
        }
        let held = heldSince != nil
        // The store handle dies with any terminal mutation, so every frame fetches
        // its own and hands it to the renderer alongside the snapshot. A held frame
        // passes none: a cache miss then retries after the release rather than
        // resolving pixels through a store that may already be freed.
        var graphics: GhosttyKittyGraphics?
        if !held,
           ghostty_terminal_get(
               terminal, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &graphics
           ) != GHOSTTY_SUCCESS {
            graphics = nil
        }
        cachedCursor = cursor
        ghostty_render_state_clean(render)
        return .init(
            rows: cachedRows, rowsBelowViewport: cachedRows.count - Int(rowCount),
            cursor: cursor, background: background, rebuiltRows: rebuilt,
            kitty: held ? kittySnapshot : kittyGraphics(graphics, rowsRebuilt: !rebuilt.isEmpty),
            kittyGraphics: held ? nil : graphics
        )
    }

    // MARK: - Kitty graphics

    /// Placements for this viewport. Re-read only when the image store changed,
    /// the viewport moved, the geometry changed, or rows were rebuilt (text
    /// scrolling carries pinned placements with it). Synchronized output holds
    /// the whole picture, so a held frame reuses the snapshot it already shows
    /// and `frame()` passes it no store handle at all.
    private func kittyGraphics(
        _ graphics: GhosttyKittyGraphics?, rowsRebuilt: Bool
    ) -> SSHTerminalKittySnapshot? {
        guard let graphics else { return nil }
        var generation: UInt64 = 0
        guard ghostty_kitty_graphics_get(
            graphics, GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION, &generation
        ) == GHOSTTY_SUCCESS else { return nil }
        let screen = alternateScreen
        if generation == 0 {
            // A reset (RIS) empties the active screen's store and stamps
            // generation zero; a screen that has never carried an image reads the
            // same. Report the reset once as an empty snapshot so the renderer
            // prunes its textures, and leave the other screen's images alone.
            let sameScreen = kittyStoreScreenIsAlternate == screen
            let wasReset = sameScreen && kittyStoreGeneration != 0 && kittyStoreGeneration != .max
            kittyStoreScreenIsAlternate = screen
            kittyStoreGeneration = 0
            kittyViewportTop = Int(scrollbar.offset)
            activeKittyImageIDs.removeAll()
            kittySnapshot = wasReset ? emptyKittySnapshot() : nil
            return kittySnapshot
        }
        kittyStoreScreenIsAlternate = screen
        let viewportTop = Int(scrollbar.offset)
        let stored = kittySnapshot
        let storeChanged = generation != kittyStoreGeneration
        let reread = storeChanged || viewportTop != kittyViewportTop
            || geometry.columns != kittyStoreColumns || geometry.rows != kittyStoreRows
            || geometry.cellWidth != kittyStoreCellWidth || geometry.cellHeight != kittyStoreCellHeight
            || (rowsRebuilt && !(stored?.placements.isEmpty ?? true))
        if reread {
            if storeChanged {
                // Textures may leave only when libghostty dropped the image from
                // this screen's store; an image whose placements are merely off
                // screen, or whose screen is not the active one, is still stored.
                var storedIDs = activeKittyImageIDs
                storedIDs = Set(storedIDs.filter {
                    ghostty_kitty_graphics_image(graphics, $0) != nil
                })
                activeKittyImageIDs = storedIDs
            }
            kittyStoreGeneration = generation
            kittyViewportTop = viewportTop
            kittyStoreColumns = geometry.columns
            kittyStoreRows = geometry.rows
            kittyStoreCellWidth = geometry.cellWidth
            kittyStoreCellHeight = geometry.cellHeight
            kittySnapshot = readKittyGraphics(graphics, generation: generation)
        }
        return kittySnapshot
    }

    /// The snapshot a reset screen reports: no placements and no stored images,
    /// which is what lets the renderer drop every texture at once.
    private func emptyKittySnapshot() -> SSHTerminalKittySnapshot {
        SSHTerminalKittySnapshot(
            generation: 0, placements: [], images: [], imagesByID: [:], storedImageIDs: [],
            cellWidth: geometry.cellWidth, cellHeight: geometry.cellHeight
        )
    }

    /// One walk of the image store into value types the renderer can place.
    /// Only real placements carry geometry; Unicode-placeholder (virtual)
    /// placements are skipped because libghostty reports no position for them.
    ///
    /// Placements come back grouped by libghostty's own z-layer classification
    /// (the iterator's layer filter, so the thresholds live in libghostty only)
    /// and sorted by image ID inside a layer, which lets the renderer pack them
    /// in one linear pass with one draw call per image and layer.
    private func readKittyGraphics(
        _ graphics: GhosttyKittyGraphics, generation: UInt64
    ) -> SSHTerminalKittySnapshot {
        kittyPlacementReadCount &+= 1
        var placements = [SSHTerminalKittyPlacement]()
        var images = [SSHTerminalKittyImage]()
        var seenImageIDs = Set<UInt32>()
        var iterator: GhosttyKittyGraphicsPlacementIterator?
        if ghostty_kitty_graphics_placement_iterator_new(nil, &iterator) == GHOSTTY_SUCCESS {
            for layer in SSHTerminalKittyLayer.allCases {
                var filter = layer.ghosttyLayerMask
                guard ghostty_kitty_graphics_placement_iterator_set(
                    iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_ITERATOR_OPT_LAYER, &filter
                ) == GHOSTTY_SUCCESS,
                    ghostty_kitty_graphics_get(
                        graphics, GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR, &iterator
                    ) == GHOSTTY_SUCCESS else { continue }
                var inLayer = [SSHTerminalKittyPlacement]()
                while ghostty_kitty_graphics_placement_next(iterator) {
                    var imageID: UInt32 = 0
                    var virtual = false
                    var xOffset: UInt32 = 0
                    var yOffset: UInt32 = 0
                    ghostty_kitty_graphics_placement_get(
                        iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IMAGE_ID, &imageID
                    )
                    ghostty_kitty_graphics_placement_get(
                        iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_VIRTUAL, &virtual
                    )
                    guard !virtual, let image = ghostty_kitty_graphics_image(graphics, imageID) else { continue }
                    var info = GhosttyKittyGraphicsPlacementRenderInfo()
                    info.size = MemoryLayout<GhosttyKittyGraphicsPlacementRenderInfo>.size
                    guard ghostty_kitty_graphics_placement_render_info(
                        iterator, image, terminal, &info
                    ) == GHOSTTY_SUCCESS, info.viewport_visible else { continue }
                    ghostty_kitty_graphics_placement_get(
                        iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_X_OFFSET, &xOffset
                    )
                    ghostty_kitty_graphics_placement_get(
                        iterator, GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_Y_OFFSET, &yOffset
                    )
                    inLayer.append(.init(
                        imageID: imageID, layer: layer,
                        xOffset: Int(xOffset), yOffset: Int(yOffset),
                        pixelWidth: Int(info.pixel_width), pixelHeight: Int(info.pixel_height),
                        viewportColumn: Int(info.viewport_col), viewportRow: Int(info.viewport_row),
                        sourceX: Int(info.source_x), sourceY: Int(info.source_y),
                        sourceWidth: Int(info.source_width), sourceHeight: Int(info.source_height)
                    ))
                    if seenImageIDs.insert(imageID).inserted {
                        images.append(SSHTerminalKittySnapshot.image(image))
                    }
                }
                inLayer.sort { $0.imageID < $1.imageID }
                placements.append(contentsOf: inLayer)
            }
        }
        ghostty_kitty_graphics_placement_iterator_free(iterator)
        activeKittyImageIDs.formUnion(seenImageIDs)
        return SSHTerminalKittySnapshot(
            generation: generation, placements: placements, images: images,
            imagesByID: Dictionary(images.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            storedImageIDs: primaryKittyImageIDs.union(alternateKittyImageIDs),
            cellWidth: geometry.cellWidth, cellHeight: geometry.cellHeight
        )
    }

    /// One row of cells. A single scalar is stored as `UInt32`; only combining
    /// graphemes allocate a `String`.
    ///
    /// The raw cell values come in one borrowed view per row and one batched
    /// decode per cell (codepoint, content tag, width, styling), which is all a
    /// plain cell needs: no style means the default foreground, and the
    /// background is the default unless the cell is a background-color-only
    /// cell. Only styled, background-color and multi-codepoint cells select the
    /// cell in libghostty's row state, which owns style lookup, palette
    /// resolution and grapheme storage.
    private func readRow(foreground: GhosttyColorRgb, background: GhosttyColorRgb) -> [SSHTerminalCell] {
        ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells)
        var view = GhosttyCellsView()
        guard ghostty_render_state_row_get(
            rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW, &view
        ) == GHOSTTY_SUCCESS, let raws = view.ptr else { return [] }
        let reads = cellReads
        let count = view.len
        let keyCount = SSHTerminalCellReads.cellKeyCount
        let codepointTag = GHOSTTY_CELL_CONTENT_CODEPOINT.rawValue
        let graphemeTag = GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME.rawValue
        let wideTag = GHOSTTY_CELL_WIDE_WIDE.rawValue
        let narrowTag = GHOSTTY_CELL_WIDE_NARROW.rawValue
        let success = GHOSTTY_SUCCESS.rawValue
        // Written in place: no per-cell uniqueness or capacity check.
        return [SSHTerminalCell](unsafeUninitializedCapacity: count) { buffer, initialized in
            guard let out = buffer.baseAddress else { return }
            var x = 0
            while x < count {
                guard ghostty_cell_get_multi(
                    (raws + x).pointee, keyCount, reads.cellKeys, reads.cellValues, nil
                ).rawValue == success else {
                    // A rejected decode would leave the previous cell's values in
                    // the slots; draw a blank cell instead of repeating them.
                    (out + x).initialize(to: SSHTerminalCell(
                        scalar: 0, cluster: nil, columns: 1,
                        foreground: foreground, background: background, style: SSHTerminalCellStyle()
                    ))
                    x += 1
                    continue
                }
                let cell = reads.decoded.pointee
                (out + x).initialize(to: readCell(
                    cell, x: x, foreground: foreground, background: background,
                    codepointTag: codepointTag, graphemeTag: graphemeTag,
                    columns: cell.wide == wideTag ? 2 : (cell.wide == narrowTag ? 1 : 0)
                ))
                x += 1
            }
            initialized = count
        }
    }

    /// One decoded cell; selects it in the row state only when it needs the
    /// style, a resolved background, or its grapheme.
    private func readCell(
        _ cell: SSHTerminalCellReads.Decoded, x: Int,
        foreground: GhosttyColorRgb, background: GhosttyColorRgb,
        codepointTag: UInt32, graphemeTag: UInt32, columns: UInt8
    ) -> SSHTerminalCell {
        guard cell.styled || cell.tag != codepointTag else {
            return SSHTerminalCell(
                scalar: cell.codepoint, cluster: nil, columns: columns,
                foreground: foreground, background: background, style: SSHTerminalCellStyle()
            )
        }
        let reads = cellReads
        var scalar = cell.codepoint
        var cluster: String?
        var fg = foreground
        var bg = background
        var style = SSHTerminalCellStyle()
        ghostty_render_state_row_cells_select(cells, UInt16(x))
        if cell.styled {
            // The batch stops at the first unset color (written counts the
            // values read), so bg needs its own read only when fg is unset.
            var written = 0
            ghostty_render_state_row_cells_get_multi(
                cells, SSHTerminalCellReads.styleKeyCount, reads.styleKeys, reads.styleValues, &written
            )
            // Nothing written (the select failed) keeps the default style
            // rather than the previous styled cell's.
            if written >= 1 { style = SSHTerminalCellStyle(reads.style.pointee) }
            if written >= 2 { fg = reads.foreground.pointee }
            if written == 3 {
                bg = reads.background.pointee
            } else if written == 1, ghostty_render_state_row_cells_get(
                cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, reads.background
            ) == GHOSTTY_SUCCESS {
                bg = reads.background.pointee
            }
        } else if cell.tag != graphemeTag, ghostty_render_state_row_cells_get(
            cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, reads.background
        ) == GHOSTTY_SUCCESS {
            // A background-color-only cell, palette or RGB.
            bg = reads.background.pointee
        }
        if cell.tag == graphemeTag, let text = readCluster() {
            scalar = 0
            cluster = text
        }
        return SSHTerminalCell(
            scalar: scalar, cluster: cluster, columns: columns,
            foreground: fg, background: bg, style: style
        )
    }

    /// The selected cell's grapheme when it has more than one codepoint.
    private func readCluster() -> String? {
        var length: UInt32 = 0
        ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length)
        guard length > 1 else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: Int(length)) { codepoints in
            var buffer = GhosttyCodepointBuffer(ptr: codepoints.baseAddress, cap: codepoints.count, len: 0)
            guard ghostty_render_state_row_cells_get(
                cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &buffer
            ) == GHOSTTY_SUCCESS else { return nil }
            var scalars = String.UnicodeScalarView()
            for value in codepoints.prefix(buffer.len) {
                if let scalar = Unicode.Scalar(value) { scalars.append(scalar) }
            }
            return String(scalars)
        }
    }

    private static func sameCursor(_ a: GhosttyRenderStateCursor, _ b: GhosttyRenderStateCursor) -> Bool {
        a.visible == b.visible && a.viewport_has_value == b.viewport_has_value
            && a.viewport_x == b.viewport_x && a.viewport_y == b.viewport_y
            && a.wide_tail == b.wide_tail && a.visual_style == b.visual_style
    }

    func key(_ key: GhosttyKey, text: String = "", modifiers: GhosttyMods = 0) -> Data {
        guard live else { return Data() }
        var event: GhosttyKeyEvent?
        guard ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS else { return Data() }
        defer { ghostty_key_event_free(event) }
        ghostty_key_encoder_set_from_terminal(encoder, terminal)
        // Option is Alt (Meta), like Ghostty's `macos-option-as-alt = true`.
        // The terminal-state call above resets this, so it is set per key.
        var optionAsAlt = GHOSTTY_OPTION_AS_ALT_TRUE
        ghostty_key_encoder_set(encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &optionAsAlt)
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, key)
        ghostty_key_event_set_mods(event, modifiers)
        ghostty_key_event_set_unshifted_codepoint(event, text.lowercased().unicodeScalars.first?.value ?? 0)
        var text = text; return text.withUTF8 { input in
            ghostty_key_event_set_utf8(event, GhosttyString(ptr: input.baseAddress, len: input.count))
            var length = 0
            ghostty_key_encoder_encode(encoder, event, nil, 0, &length)
            var output = [CChar](repeating: 0, count: length)
            let result = output.withUnsafeMutableBufferPointer {
                ghostty_key_encoder_encode(encoder, event, $0.baseAddress, $0.count, &length)
            }
            guard result == GHOSTTY_SUCCESS else { return Data() }
            return output.withUnsafeBytes { Data($0.prefix(length)) }
        }
    }

    /// True while libghostty reports the cursor in the shell's own input
    /// (OSC 133 A/B): what is typed there is a command line, not a secret.
    var cursorAtPrompt: Bool {
        var value = false
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_AT_PROMPT, &value)
        return live && value
    }

    /// The text left of the cursor on the cursor's row, from the live viewport
    /// snapshot. nil when the viewport is scrolled into history, when the
    /// cursor is hidden (a half-drawn frame, or a program that hides it), and
    /// until a paint has snapshotted the newest output: the caller keeps its
    /// state rather than acting on a row the user is not looking at.
    var cursorLineBeforeCursor: String? {
        guard live, following, cachedRowsChangeCount == changeCount else { return nil }
        guard let cursor = cachedCursor, cursor.viewport_has_value, cursor.visible else { return nil }
        let row = Int(cursor.viewport_y)
        guard cachedRows.indices.contains(row) else { return nil }
        return cachedRows[row].prefix(Int(cursor.viewport_x)).map(\.text).joined()
    }

    /// The text left of the cursor on its row, read from the terminal now, not
    /// from the last painted snapshot. A paint can lag the output by any amount
    /// (the display link stops while the app is inactive, as under Face ID), so
    /// a decision that must hold at this instant reads here. Reading does not
    /// touch the render state the next paint consumes. nil when the viewport is
    /// in history, the cursor is hidden, or the row cannot be read.
    func liveCursorLineBeforeCursor() -> String? {
        guard live, following else { return nil }
        var visible = false
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible)
        guard visible else { return nil }
        let cursor = cursorCell
        guard cursor.column > 0 else { return "" }
        guard let start = gridRef(.init(x: 0, y: UInt32(cursor.row)), tag: GHOSTTY_POINT_TAG_ACTIVE),
              let end = gridRef(.init(x: UInt16(cursor.column - 1), y: UInt32(cursor.row)), tag: GHOSTTY_POINT_TAG_ACTIVE)
        else { return nil }
        var selection = GhosttySelection()
        selection.start = start
        selection.end = end
        selection.rectangle = false
        return formatSelection(selection)
    }

    /// Whether the password prompt that was on screen at `row` with `text`
    /// (what `SSHTerminalPasswordPrompt` matched) is still what the cursor
    /// sits at, on the live screen. Output elsewhere does not matter (another
    /// Herdr pane may redraw while the person is on Face ID); what matters is
    /// the cursor's own row. Every condition has to hold: a cursor that moved
    /// to another row, a row that now says something else, a shell prompt, a
    /// viewport in history, and a screen that cannot be read all answer no.
    func isShowingPasswordPrompt(row: Int, text: String) -> Bool {
        guard live, following, !cursorAtPrompt,
              cursorCell.row == row, let line = liveCursorLineBeforeCursor() else { return false }
        func normalized(_ value: some StringProtocol) -> Substring {
            Substring(value).drop { $0.isWhitespace }
        }
        return normalized(SSHTerminalPasswordPrompt.trimmingEcho(line)).hasPrefix(normalized(text))
    }

    /// The cursor's cell in the active area.
    var cursorCell: (column: Int, row: Int) {
        var x: UInt16 = 0
        var y: UInt16 = 0
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y)
        return (Int(x), Int(y))
    }

    /// ⌘K, as Ghostty does it: never on the alternate screen, where a full-
    /// screen app owns every row. Local history goes. At a shell prompt known
    /// from OSC 133 the screen is cleared and a form feed is returned for the
    /// caller to send, so the shell redraws its prompt. Elsewhere the rows
    /// above the cursor go, the cursor row moves to the top, and nothing is
    /// sent. The local sequences are written only between remote sequences.
    func clearScreen() -> Data {
        guard live, !alternateScreen else { return Data() }
        var ground = false
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_VT_GROUND, &ground)
        guard ground else { return Data() }
        let atPrompt = cursorAtPrompt
        let row = cursorCell.row
        // ED 2 at a prompt moves the screen into history, so ED 3 runs last.
        let local = if atPrompt {
            "\u{1b}[2J\u{1b}[3J"
        } else if row > 0 {
            "\u{1b}[\(row)S\u{1b}[\(row)A\u{1b}[3J"
        } else {
            "\u{1b}[3J"
        }
        let bytes = Data(local.utf8)
        bytes.withUnsafeBytes { buffer in
            ghostty_terminal_vt_write(terminal, buffer.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        backToLive()
        return atPrompt ? Data([0x0C]) : Data()
    }

    /// True while the remote application asked for mouse reports (Herdr, tmux
    /// with `mouse on`, vim, …). Touches then belong to it, not local history.
    var mouseTracking: Bool {
        var value = false
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &value)
        return live && value
    }

    enum MouseInput {
        case click
        case press
        case motion
        case release
        case wheelUp
        case wheelDown
    }

    /// Encodes a touch as mouse report(s) at a viewport cell, in the protocol
    /// and tracking mode the application selected. Empty when it did not ask.
    func mouse(_ input: MouseInput, column: Int, row: Int) -> Data {
        guard mouseTracking else { return Data() }
        ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal)
        var size = GhosttyMouseEncoderSize()
        size.size = MemoryLayout<GhosttyMouseEncoderSize>.size
        size.screen_width = UInt32(geometry.pixelWidth)
        size.screen_height = UInt32(geometry.pixelHeight)
        size.cell_width = UInt32(max(1, geometry.cellWidth))
        size.cell_height = UInt32(max(1, geometry.cellHeight))
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)
        let column = min(max(0, column), geometry.columns - 1)
        let row = min(max(0, row), geometry.rows - 1)
        let position = GhosttyMousePosition(x: Float((Double(column) + 0.5) * Double(geometry.cellWidth)),
                                            y: Float((Double(row) + 0.5) * Double(geometry.cellHeight)))
        let events: [(GhosttyMouseAction, GhosttyMouseButton, Bool)] = switch input {
        case .click: [
            (GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_BUTTON_LEFT, true),
            (GHOSTTY_MOUSE_ACTION_RELEASE, GHOSTTY_MOUSE_BUTTON_LEFT, false),
        ]
        case .press: [(GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_BUTTON_LEFT, true)]
        case .motion: [(GHOSTTY_MOUSE_ACTION_MOTION, GHOSTTY_MOUSE_BUTTON_LEFT, true)]
        case .release: [(GHOSTTY_MOUSE_ACTION_RELEASE, GHOSTTY_MOUSE_BUTTON_LEFT, false)]
        case .wheelUp: [(GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_BUTTON_FOUR, false)]
        case .wheelDown: [(GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_BUTTON_FIVE, false)]
        }
        var output = Data()
        for (action, button, pressed) in events {
            var event: GhosttyMouseEvent?
            guard ghostty_mouse_event_new(nil, &event) == GHOSTTY_SUCCESS else { return Data() }
            defer { ghostty_mouse_event_free(event) }
            ghostty_mouse_event_set_action(event, action)
            ghostty_mouse_event_set_button(event, button)
            ghostty_mouse_event_set_position(event, position)
            var anyPressed = pressed
            ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &anyPressed)
            var buffer = [CChar](repeating: 0, count: 64)
            var length = 0
            let result = buffer.withUnsafeMutableBufferPointer {
                ghostty_mouse_encoder_encode(mouseEncoder, event, $0.baseAddress, $0.count, &length)
            }
            guard result == GHOSTTY_SUCCESS else { continue }
            output.append(buffer.withUnsafeBytes { Data($0.prefix(length)) })
        }
        return output
    }

    /// Ghostty default word boundaries except `:`. `/` was never a boundary,
    /// so paths stay one word. Dropping colon keeps `https://…` as one word.
    private static let wordBoundaries: [UInt32] = [
        0,
        0x20, 0x09, 0x27, 0x22, 0x2502, 0x60, 0x7C,
        0x3B, 0x2C, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x3C, 0x3E, 0x24,
    ]

    /// Word under a viewport cell. Paths and URLs count as one word.
    func selectWord(column: Int, row: Int) -> SSHTerminalSelectionSnapshot? {
        guard let ref = viewportRef(column: column, row: row) else { return nil }
        return Self.wordBoundaries.withUnsafeBufferPointer { buffer in
            var options = GhosttyTerminalSelectWordOptions()
            options.size = MemoryLayout<GhosttyTerminalSelectWordOptions>.size
            options.ref = ref
            options.boundary_codepoints = buffer.baseAddress
            options.boundary_codepoints_len = buffer.count
            var selection = GhosttySelection()
            guard ghostty_terminal_select_word(terminal, &options, &selection) == GHOSTTY_SUCCESS else {
                return nil
            }
            guard let snapshot = snapshot(selection) else { return nil }
            return SSHTerminalWordCopy.applyingTrailingColonTrim(snapshot)
        }
    }

    /// The cell under a hold, with the same word the double tap would copy and
    /// the OSC 8 hyperlink it carries, if any.
    func heldCell(column: Int, row: Int) -> SSHTerminalHeldCell? {
        let word = selectWord(column: column, row: row)
        let link = hyperlink(column: column, row: row)
        guard word != nil || link != nil else { return nil }
        return SSHTerminalHeldCell(
            text: word?.text ?? "", spans: word?.spans ?? [], hyperlink: link
        )
    }

    /// The OSC 8 URI of a viewport cell. Empty when the cell has no link.
    func hyperlink(column: Int, row: Int) -> String? {
        guard var ref = viewportRef(column: column, row: row) else { return nil }
        var length = 0
        _ = ghostty_grid_ref_hyperlink_uri(&ref, nil, 0, &length)
        guard length > 0, length <= 4096 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        var written = 0
        guard ghostty_grid_ref_hyperlink_uri(&ref, &buffer, length, &written) == GHOSTTY_SUCCESS,
              written > 0 else { return nil }
        return String(decoding: buffer[..<written], as: UTF8.self)
    }

    func beginSelection(column: Int, row: Int, surfacePoint: CGPoint) {
        guard let selectionGesture, let selectionPress else { return }
        ghostty_selection_gesture_reset(selectionGesture, terminal)
        guard var ref = viewportRef(column: column, row: row) else { return }
        ghostty_selection_gesture_event_set(
            selectionPress, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref
        )
        var position = GhosttySurfacePosition(x: surfacePoint.x, y: surfacePoint.y)
        ghostty_selection_gesture_event_set(
            selectionPress, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position
        )
        _ = ghostty_selection_gesture_event(selectionGesture, terminal, selectionPress, nil)
    }

    func dragSelection(column: Int, row: Int, surfacePoint: CGPoint) -> SSHTerminalSelectionSnapshot? {
        guard let selectionGesture, let selectionDrag else { return nil }
        guard var ref = viewportRef(column: column, row: row) else { return nil }
        ghostty_selection_gesture_event_set(
            selectionDrag, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref
        )
        var position = GhosttySurfacePosition(x: surfacePoint.x, y: surfacePoint.y)
        ghostty_selection_gesture_event_set(
            selectionDrag, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position
        )
        var gestureGeometry = GhosttySelectionGestureGeometry(
            columns: UInt32(max(1, self.geometry.columns)),
            cell_width: UInt32(max(1, self.geometry.cellWidth)),
            padding_left: 0,
            screen_height: UInt32(max(1, self.geometry.pixelHeight))
        )
        ghostty_selection_gesture_event_set(
            selectionDrag, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &gestureGeometry
        )
        var selection = GhosttySelection()
        guard ghostty_selection_gesture_event(
            selectionGesture, terminal, selectionDrag, &selection
        ) == GHOSTTY_SUCCESS else { return nil }
        return snapshot(selection)
    }

    func endSelection(column: Int, row: Int) {
        guard let selectionGesture, let selectionRelease else { return }
        if var ref = viewportRef(column: column, row: row) {
            ghostty_selection_gesture_event_set(
                selectionRelease, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref
            )
        } else {
            ghostty_selection_gesture_event_set(
                selectionRelease, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, nil
            )
        }
        _ = ghostty_selection_gesture_event(selectionGesture, terminal, selectionRelease, nil)
    }

    func cancelSelection() {
        guard let selectionGesture else { return }
        ghostty_selection_gesture_reset(selectionGesture, terminal)
    }

    /// A row past the bottom is the history row drawn in the strip under the
    /// viewport while history rests between rows. At live there is none, and
    /// it falls back to the last viewport row.
    private func viewportRef(column: Int, row: Int) -> GhosttyGridRef? {
        let column = min(max(0, column), max(0, geometry.columns - 1))
        if row >= geometry.rows,
           let below = gridRef(.init(x: UInt16(column), y: UInt32(scrollbar.offset) + UInt32(geometry.rows)), tag: GHOSTTY_POINT_TAG_SCREEN) {
            return below
        }
        let row = min(max(0, row), max(0, geometry.rows - 1))
        return gridRef(.init(x: UInt16(column), y: UInt32(row)), tag: GHOSTTY_POINT_TAG_VIEWPORT)
    }

    private func gridRef(_ coordinate: GhosttyPointCoordinate, tag: GhosttyPointTag) -> GhosttyGridRef? {
        var value = GhosttyPointValue()
        value.coordinate = coordinate
        let point = GhosttyPoint(tag: tag, value: value)
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS else { return nil }
        return ref
    }

    private func snapshot(_ selection: GhosttySelection) -> SSHTerminalSelectionSnapshot? {
        guard let text = formatSelection(selection), !text.isEmpty else { return nil }
        return SSHTerminalSelectionSnapshot(text: text, spans: viewportSpans(selection))
    }

    private func formatSelection(_ selection: GhosttySelection) -> String? {
        var selection = selection
        // Plain text, unwrapped and trimmed: what Ghostty copies. The formatter
        // keeps its own copy of the selection, so one is made per call. Its
        // default extras only apply to VT output.
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        var enabled = true
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &enabled) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &enabled) == GHOSTTY_SUCCESS,
              ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS
        else { return nil }
        var output: UnsafeMutablePointer<UInt8>?
        var length = 0
        let result = ghostty_formatter_format_alloc(formatter, nil, &output, &length)
        defer { ghostty_free(nil, output, length) }
        guard result == GHOSTTY_SUCCESS, let output, length > 0 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: output, count: length), as: UTF8.self)
    }

    private func viewportSpans(_ selection: GhosttySelection) -> [SSHTerminalSelectionSpan] {
        var selection = selection
        var ordered = GhosttySelection()
        guard ghostty_terminal_selection_ordered(
            terminal, &selection, GHOSTTY_SELECTION_ORDER_FORWARD, &ordered
        ) == GHOSTTY_SUCCESS else { return [] }
        // Screen rows less the viewport's top, so a selection reaching the
        // strip under the viewport (see `viewportRef`) highlights there too.
        let viewportTop = Int(scrollbar.offset)
        func visible(_ ref: inout GhosttyGridRef) -> (x: Int, y: Int)? {
            var point = GhosttyPointCoordinate()
            guard ghostty_terminal_point_from_grid_ref(
                terminal, &ref, GHOSTTY_POINT_TAG_SCREEN, &point
            ) == GHOSTTY_SUCCESS else { return nil }
            return (Int(point.x), Int(point.y) - viewportTop)
        }
        let lastCol = max(0, geometry.columns - 1)
        let lastRow = max(0, geometry.rows)
        guard let start = visible(&ordered.start), let end = visible(&ordered.end),
              start.y <= lastRow, end.y >= 0 else { return [] }
        let (startX, startY) = start.y < 0 ? (0, 0) : start
        let (endX, endY) = end.y > lastRow ? (lastCol, lastRow) : end
        let top = startY
        let bottom = endY
        if top == bottom {
            let lo = max(0, min(startX, endX))
            let hi = min(lastCol, max(startX, endX))
            return [SSHTerminalSelectionSpan(row: top, startColumn: lo, endColumn: hi)]
        }
        var spans = [SSHTerminalSelectionSpan]()
        spans.append(SSHTerminalSelectionSpan(row: top, startColumn: startX, endColumn: lastCol))
        if bottom > top + 1 {
            for row in (top + 1)..<bottom {
                spans.append(SSHTerminalSelectionSpan(row: row, startColumn: 0, endColumn: lastCol))
            }
        }
        spans.append(SSHTerminalSelectionSpan(row: bottom, startColumn: 0, endColumn: endX))
        return spans
    }

    static func pasteIsSafe(_ text: String) -> Bool {
        text.utf8CString.withUnsafeBufferPointer { ghostty_paste_is_safe($0.baseAddress, $0.count - 1) }
    }

    /// `ghostty_paste_is_safe` rejects only LF, CR, and the bracketed-paste
    /// terminator. Other C0 bytes are silently blanked, so those need consent
    /// too. Tab is the only control character that is ordinary pasted text.
    static func pasteNeedsConfirmation(_ text: String) -> Bool {
        !pasteIsSafe(text) || text.unicodeScalars.contains { ($0.value < 32 && $0 != "\t") || $0.value == 127 }
    }

    /// Lines the paste would submit: CR, LF and CRLF each end one, and a
    /// trailing terminator does not start another.
    static func pasteLineCount(_ text: String) -> Int {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return max(1, lines.count)
    }

    /// The program asked for pasted text to arrive bracketed (DEC mode 2004).
    var bracketedPaste: Bool {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2004, false), value: false)
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode)
        return live && mode.value
    }

    func paste(_ text: String, confirmed: Bool) throws -> Data {
        guard live else { throw SSHTerminalError.disconnected }
        guard text.utf8.count <= Self.maximumPasteBytes else { throw SSHTerminalError.pasteTooLarge }
        guard confirmed || !Self.pasteNeedsConfirmation(text) else { throw SSHTerminalError.unsafePaste }
        var input = text.utf8CString
        var output = [CChar](repeating: 0, count: input.count + 12)
        var written = 0
        let result = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                ghostty_paste_encode(source.baseAddress, source.count - 1, bracketedPaste,
                                     destination.baseAddress, destination.count, &written)
            }
        }
        guard result == GHOSTTY_SUCCESS else { throw SSHTerminalError.engineUnavailable }
        return output.withUnsafeBytes { Data($0.prefix(written)) }
    }

    /// The only bytes that may reach the PTY from the terminal's own replies.
    /// The NULL clipboard read callback can still generate an empty OSC 52 or
    /// denied Kitty reply upstream, so the families are fixed: CSI status/size/mode
    /// reports, DCS DA/version reports, Kitty graphics APC replies (the `OK` or
    /// `EINVAL` a program waits for after a transmission or `a=q` query), and
    /// the OSC 7501 support reply
    /// `ESC ] 7501 ; ? (: key=value)* ST` (ST = `ESC \` or BEL). Revision 0.4
    /// lets the reply list what the terminal accepts, such as
    /// `?:states=idle,working,done,blocked,error:kinds=permission,question,auth`;
    /// keys are `[a-z]+` and values use the spec's value set, which has no
    /// control bytes, `;`, or `:`. No other OSC response (including clipboard)
    /// is forwarded.
    nonisolated static func isApprovedReply(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count >= 2, bytes[0] == 0x1b else { return false }
        if bytes[1] == 0x5b || bytes[1] == 0x50 { return true }
        // Kitty graphics reply: APC `ESC _ G ... ESC \`.
        if bytes[1] == 0x5f {
            guard bytes.count >= 4, bytes[2] == 0x47 else { return false }
            return bytes[bytes.count - 2] == 0x1b && bytes[bytes.count - 1] == 0x5c
        }
        let query: [UInt8] = [0x1b, 0x5d, 0x37, 0x35, 0x30, 0x31, 0x3b, 0x3f] // ESC ] 7501 ; ?
        guard bytes.count <= 512, bytes.starts(with: query) else { return false }
        var body = bytes.dropFirst(query.count)
        if body.last == 0x07 {
            body = body.dropLast()
        } else if body.count >= 2, body[body.endIndex - 2] == 0x1b, body.last == 0x5c {
            body = body.dropLast(2)
        } else {
            return false
        }
        guard !body.isEmpty else { return true }
        guard body.first == 0x3a else { return false } // ':'
        return body.dropFirst().split(separator: 0x3a, omittingEmptySubsequences: false).allSatisfy(isProgramStatusPair)
    }

    /// `key=value` with key `[a-z]+` and value `[A-Za-z0-9_.,+/=-]*`.
    nonisolated private static func isProgramStatusPair(_ pair: UnsafeBufferPointer<UInt8>.SubSequence) -> Bool {
        guard let equals = pair.firstIndex(of: 0x3d) else { return false }
        let key = pair[pair.startIndex..<equals]
        guard !key.isEmpty, key.allSatisfy({ (0x61...0x7a).contains($0) }) else { return false }
        return pair[pair.index(after: equals)...].allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5a, 0x61...0x7a: true
            case UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: ","), UInt8(ascii: "+"),
                 UInt8(ascii: "/"), UInt8(ascii: "="), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    nonisolated private static func copy(_ string: GhosttyString) -> String {
        guard let ptr = string.ptr else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: string.len), as: UTF8.self)
    }

    private func flushReplies() {
        let pending = replies
        replies.removeAll(keepingCapacity: true)
        guard live else { return }
        for reply in pending { sink(reply) }
    }

    private func installEffects() {
        let write: GhosttyTerminalWritePtyFn = { _, context, bytes, count in
            MainActor.assumeIsolated {
                guard let context, let bytes else { return }
                // C function pointers cannot capture dynamic Self.
                // swiftlint:disable:next prefer_self_in_static_references
                guard SSHTerminalEngine.isApprovedReply(UnsafeBufferPointer(start: bytes, count: count)) else { return }
                let owner = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue()
                if owner.live { owner.replies.append(Data(bytes: bytes, count: count)) }
            }
        }
        let attributes: GhosttyTerminalDeviceAttributesFn = { _, _, out in
            guard let out else { return false }
            out.pointee = GhosttyDeviceAttributes()
            out.pointee.primary.conformance_level = 62
            out.pointee.primary.features.0 = 22 // ANSI color, not clipboard support.
            out.pointee.primary.num_features = 1
            out.pointee.secondary.device_type = 1
            return true
        }
        let size: GhosttyTerminalSizeFn = { _, context, out in
            MainActor.assumeIsolated {
                guard let context, let out else { return false }
                let geometry = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().geometry
                out.pointee = .init(rows: UInt16(geometry.rows), columns: UInt16(geometry.columns),
                                    cell_width: UInt32(geometry.cellWidth), cell_height: UInt32(geometry.cellHeight))
                return true
            }
        }
        let version: GhosttyTerminalXtversionFn = { _, _ in
            // StaticString owns a process-lifetime literal. No borrowed engine
            // data or non-Sendable C struct crosses an isolation boundary.
            let value: StaticString = "Oppi"
            return GhosttyString(ptr: value.utf8Start, len: value.utf8CodeUnitCount)
        }
        let scheme: GhosttyTerminalColorSchemeFn = { _, context, out in
            MainActor.assumeIsolated {
                guard let context, let out else { return false }
                let owner = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue()
                out.pointee = owner.dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
                return true
            }
        }
        let title: GhosttyTerminalTitleChangedFn = { _, context in
            MainActor.assumeIsolated {
                guard let context else { return }
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().titleChanged = true
            }
        }
        let pwd: GhosttyTerminalPwdChangedFn = { _, context in
            MainActor.assumeIsolated {
                guard let context else { return }
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().pwdChanged = true
            }
        }
        let hold: GhosttyTerminalRenderHoldFn = { terminal, context, held in
            MainActor.assumeIsolated {
                guard let context else { return }
                let owner = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue()
                if held { ghostty_render_state_update(owner.render, terminal) }
                owner.heldSince = held ? .now : nil
            }
        }
        // Both copy into a pure-Swift store; strings are valid only during the call.
        let status: GhosttyTerminalProgramStatusFn = { _, context, report in
            MainActor.assumeIsolated {
                guard let context, let report else { return }
                let value = report.pointee
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().programStatus.apply(.init(
                    state: value.state, kind: value.kind, progress: Int(value.progress),
                    // swiftlint:disable:next prefer_self_in_static_references
                    id: SSHTerminalEngine.copy(value.id), app: SSHTerminalEngine.copy(value.app),
                    // swiftlint:disable:next prefer_self_in_static_references
                    title: SSHTerminalEngine.copy(value.title), message: SSHTerminalEngine.copy(value.message)))
            }
        }
        // OSC 9;4. REMOVE clears; the store owns the stale timeout.
        let progress: GhosttyTerminalProgressReportFn = { _, context, report in
            MainActor.assumeIsolated {
                guard let context, let report else { return }
                let value = report.pointee
                let store = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().progress
                // A percentage is -1 when the program sent none; a plain "set" then means 0.
                let percent = value.progress >= 0 ? Int(value.progress) : nil
                switch value.state {
                case GHOSTTY_TERMINAL_PROGRESS_STATE_REMOVE: store.reset()
                case GHOSTTY_TERMINAL_PROGRESS_STATE_SET: store.apply(.init(state: .set, percent: percent ?? 0))
                case GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR: store.apply(.init(state: .error, percent: percent))
                case GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE: store.apply(.init(state: .indeterminate, percent: nil))
                case GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE: store.apply(.init(state: .paused, percent: percent))
                default: break // A state this build does not know is ignored.
                }
            }
        }
        // Copy into the alert feed only; the screen decides what to show.
        let notification: GhosttyTerminalDesktopNotificationFn = { _, context, request in
            MainActor.assumeIsolated {
                guard let context, let request else { return }
                let value = request.pointee
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().alerts.notify(
                    // swiftlint:disable:next prefer_self_in_static_references
                    title: SSHTerminalEngine.copy(value.title), body: SSHTerminalEngine.copy(value.body))
            }
        }
        let bell: GhosttyTerminalBellFn = { _, context in
            MainActor.assumeIsolated {
                guard let context else { return }
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().alerts.ring()
            }
        }
        let prompt: GhosttyTerminalSemanticPromptFn = { _, context, event in
            MainActor.assumeIsolated {
                guard let context, let event, event.pointee.kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START else { return }
                Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue().programStatus.promptStarted()
            }
        }
        // Standard clipboard, non-empty UTF-8 text only. Clearing, the X11
        // selection/primary buffers, and other MIME types are refused, so a
        // remote program cannot wipe the clipboard or write binary to it.
        let clipboard: GhosttyTerminalClipboardWriteFn = { _, context, write in
            MainActor.assumeIsolated {
                guard let context, let write else { return }
                let request = write.pointee
                var reply = GhosttyClipboardWriteReply()
                reply.size = MemoryLayout<GhosttyClipboardWriteReply>.size
                reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED
                defer { request.reply?(write, &reply) }
                guard request.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD, let contents = request.contents else { return }
                // swiftlint:disable:next prefer_self_in_static_references
                let text = UnsafeBufferPointer(start: contents, count: request.contents_len).first { SSHTerminalEngine.copy($0.mime) == "text/plain" }
                guard let text else {
                    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED
                    return
                }
                // swiftlint:disable:next prefer_self_in_static_references
                guard let ptr = text.data.ptr, text.data.len > 0, text.data.len <= SSHTerminalEngine.maximumCopyBytes,
                      let value = String(bytes: UnsafeBufferPointer(start: ptr, count: text.data.len), encoding: .utf8) else {
                    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA
                    return
                }
                let owner = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue()
                guard owner.live else { return }
                owner.pendingCopy = value
                reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
            }
        }
        // A full reset also reports a status clear first; this keeps RIS clearing
        // records even if that report were ever missing. libghostty clears its
        // title on RIS without calling TITLE_CHANGED, so the shown title resets here.
        let reset: GhosttyTerminalResetFn = { _, context in
            MainActor.assumeIsolated {
                guard let context else { return }
                let owner = Unmanaged<SSHTerminalEngine>.fromOpaque(context).takeUnretainedValue()
                owner.programStatus.removeAll()
                owner.progress.reset()
                owner.title = ""
                owner.titleChanged = false
                owner.workingDirectory = ""
                owner.workingDirectoryFromOtherHost = false
                owner.workingDirectoryHost = nil
                owner.pwdChanged = false
            }
        }
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, unsafeBitCast(status, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, unsafeBitCast(progress, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, unsafeBitCast(notification, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bell, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, unsafeBitCast(prompt, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_RESET, unsafeBitCast(reset, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(write, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES, unsafeBitCast(attributes, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(size, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_XTVERSION, unsafeBitCast(version, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(scheme, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(title, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, unsafeBitCast(pwd, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, unsafeBitCast(hold, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, unsafeBitCast(clipboard, to: UnsafeRawPointer.self))
        // The write callback enables Kitty clipboard (OSC 5522) writes, which
        // buffer up to 64 MiB by default before the callback sees them.
        var copyLimit = Self.maximumCopyBytes
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_MAX_BYTES, &copyLimit)
    }
}

/// Repeats a held hardware key. UIKit delivers pressesBegan once, so the owner
/// re-sends the encoded key after an initial delay and then at a fixed rate
/// until `stop()` or the action returns false (e.g. the session ended).
@MainActor
final class SSHTerminalKeyRepeater {
    private let initialDelay: Duration
    private let interval: Duration
    private var task: Task<Void, Never>?

    init(initialDelay: Duration = .milliseconds(400), interval: Duration = .milliseconds(50)) {
        self.initialDelay = initialDelay
        self.interval = interval
    }

    func start(_ action: @escaping @MainActor () -> Bool) {
        task?.cancel()
        task = Task { [initialDelay, interval] in
            try? await Task.sleep(for: initialDelay)
            while !Task.isCancelled {
                guard action() else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Shared by both terminal bars: modifiers affect one key, not a paste or
/// the whole chord. Switching keyboards does not lose the pending modifier.
/// A locked modifier (a double tap) stays on for every key until a tap turns it off.
struct SSHTerminalModifierLatch {
    private(set) var modifiers: GhosttyMods = 0
    private(set) var locked: GhosttyMods = 0

    func isArmed(_ modifier: GhosttyMods) -> Bool { modifiers & modifier != 0 }
    func isLocked(_ modifier: GhosttyMods) -> Bool { locked & modifier != 0 }
    /// Turns `modifier` on for one key, or off (lock included).
    mutating func toggle(_ modifier: GhosttyMods) {
        modifiers ^= modifier
        locked &= ~modifier
    }
    mutating func lock(_ modifier: GhosttyMods) {
        modifiers |= modifier
        locked |= modifier
    }

    mutating func take() -> GhosttyMods {
        defer { modifiers = locked }
        return modifiers
    }
}

enum SSHTerminalError: Error {
    case engineUnavailable, disconnected, pasteTooLarge, unsafePaste
    /// A Ghostty snapshot (a Rex pane's screen) this libghostty cannot decode.
    case snapshotUnreadable
}

/// Ghostty's snapshot framing (`ghostty/vt/snapshot.h`): a ten-byte envelope,
/// "GHOSTSNP" and a little-endian u16 version, then records of a u16 tag, a
/// u32 payload length, a u32 CRC32C, and the payload. Reading the framing is
/// enough to cut a stream into whole records; the decoder checks the rest.
enum SSHTerminalSnapshotFormat {
    /// Why a terminal whose snapshot does not decode closes.
    static let unreadable = "This pane's screen could not be read. Its Rex may be newer than this Oppi."
    /// Why a terminal closes when its screen restored but a later history record does not decode.
    static let unreadableHistory = "This pane's history could not be read. Its Rex may be newer than this Oppi."
    static let magic = Data("GHOSTSNP".utf8)
    static let version: UInt16 = 1
    static let envelopeBytes = 10
    static let headerBytes = 10

    enum Tag: UInt16 {
        case page = 3, history = 4, ready = 5, finish = 6
        case kittyImagePayload = 9, kittyImagePagePlacements = 10
    }
    /// Tags this format version defines; the decoder skips records of any other.
    static let knownTags: ClosedRange<UInt16> = 1...10

    /// Whether `bytes` start with a snapshot envelope this client can frame.
    /// Nil until all ten bytes are in.
    static func envelopeIsReadable(_ bytes: Data) -> Bool? {
        guard bytes.count >= envelopeBytes else {
            // A stream that already differs from the magic is no snapshot.
            let head = bytes.prefix(magic.count)
            return head.elementsEqual(magic.prefix(head.count)) ? nil : false
        }
        let start = bytes.startIndex
        return bytes[start..<(start + 8)].elementsEqual(magic)
            && UInt16(bytes[start + 8]) | UInt16(bytes[start + 9]) << 8 == version
    }

    /// The tag and whole length (header and payload) of the record starting
    /// `offset` bytes into `bytes`. Nil until its header is in.
    static func record(in bytes: Data, at offset: Int) -> (tag: UInt16, length: Int)? {
        guard bytes.count - offset >= headerBytes else { return nil }
        let start = bytes.startIndex + offset
        let tag = UInt16(bytes[start]) | UInt16(bytes[start + 1]) << 8
        let payload = (0..<4).reduce(0) { $0 | Int(bytes[start + 2 + $1]) << ($1 * 8) }
        return (tag, headerBytes + payload)
    }
}

/// The bytes an incremental snapshot decode reads, as whole records arrive
/// after READY. Ghostty reads them synchronously inside `ready` and `next`,
/// and a read that finds nothing is permanent end-of-file. So `next` is only
/// called once every record it will read is here (`canStep`): one call
/// consumes the HISTORY manifests before a page, the page, and the header of
/// the record after it (and that record too when it is the page's Kitty
/// placements); or one image's pixels; or FINISH.
private final class SSHTerminalSnapshotFeed {
    private var bytes: Data
    private var read = 0
    /// Tags of the whole records after READY that `next` has not consumed.
    private var pending: [UInt16] = []
    private var finished = false

    init(prefix: Data) { bytes = prefix }

    func append(records: Data) {
        // Drop what the decoder has read once it is a large share of the buffer.
        if read > 1 << 20, read * 2 > bytes.count {
            bytes.removeSubrange(bytes.startIndex..<(bytes.startIndex + read))
            read = 0
        }
        var offset = 0
        while let record = SSHTerminalSnapshotFormat.record(in: records, at: offset), offset + record.length <= records.count {
            pending.append(record.tag)
            if record.tag == SSHTerminalSnapshotFormat.Tag.finish.rawValue { finished = true }
            offset += record.length
        }
        bytes.append(records)
    }

    /// The number of pending records the next `next` call consumes, or nil
    /// when a record it reads has not arrived.
    private var nextUnit: Int? {
        typealias Tag = SSHTerminalSnapshotFormat.Tag
        let ends: Set<UInt16> = [Tag.page.rawValue, Tag.finish.rawValue, Tag.kittyImagePayload.rawValue]
        // HISTORY manifests, and records of kinds the decoder skips, come before the record that ends the call.
        guard let end = pending.firstIndex(where: { ends.contains($0) }) else { return nil }
        guard pending[end] == Tag.page.rawValue else { return end + 1 }
        // After a page the decoder reads the header of the next record of a
        // kind it knows (skipping any other), to see whether it is the page's placements.
        guard let following = pending[(end + 1)...].firstIndex(where: SSHTerminalSnapshotFormat.knownTags.contains) else { return nil }
        return pending[following] == Tag.kittyImagePagePlacements.rawValue ? following + 1 : end + 1
    }

    /// Whether `next` can run without reading past what has arrived.
    var canStep: Bool { finished ? !pending.isEmpty : nextUnit != nil }

    /// `next` returned for one call's worth of records.
    func stepped() {
        guard let unit = nextUnit else {
            // With FINISH in, every record is here; the decoder's end decides.
            pending.removeAll()
            return
        }
        pending.removeFirst(unit)
    }

    /// Ghostty's reader callback.
    func fill(_ destination: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        let count = min(capacity, bytes.count - read)
        guard count > 0 else { return 0 }
        let start = bytes.startIndex + read
        bytes.copyBytes(to: destination, from: start..<(start + count))
        read += count
        return count
    }
}

/// Feeds Ghostty's decoder from the engine's `SSHTerminalSnapshotFeed`. Running
/// out is a fatal read, not end-of-file: the feed only lets the decoder go on
/// when its records are all in, so an empty read would be a framing bug.
private let snapshotFeedRead: GhosttyReaderFn = { userdata, buffer, capacity, read in
    guard let userdata, let buffer, let read else { return false }
    let feed = Unmanaged<SSHTerminalSnapshotFeed>.fromOpaque(userdata).takeUnretainedValue()
    let count = feed.fill(buffer, capacity: capacity)
    read.pointee = count
    return count > 0
}
