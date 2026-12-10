import UIKit

/// Whoever shows a document and so can load its live data: the reader, a
/// plugin page's document row, a chat message. A source block's "Load live
/// data" button asks the nearest one (`enclosingLiveDocumentHost`).
@MainActor
protocol LiveDocumentHost: AnyObject {
    /// The person asked for the document's live data: its source blocks read.
    func loadLiveData()
}

extension UIView {
    /// The nearest document host above this view.
    var enclosingLiveDocumentHost: LiveDocumentHost? {
        var current = superview
        while let view = current {
            if let host = view as? LiveDocumentHost { return host }
            current = view.superview
        }
        return nil
    }
}

/// One shown document's live data: whether the person has loaded it, and the
/// values of its controls.
///
/// A document reads a source only after "Load live data": the app cannot tell
/// who wrote a note, a file, or a reply, and any of them can name any source
/// the server has enabled. The one exception is a page the server itself
/// ships (`loadsOnOpen`). The choice is kept for the app's run by `key`, so a
/// document scrolled away and back does not ask again, and never on disk.
///
/// A document opens at its controls' defaults, every time: nothing remembers
/// a value per document or device. Its host reads `reads` into the resource
/// access it hands its blocks (`MarkdownResourceAccess.reading`) and applies
/// again on `onChange`, which is how a control change re-asks every source.
@MainActor
final class LiveDocumentModel {
    let frontMatter: LiveDocumentFrontMatter?
    /// False for a chat reply: its blocks keep what they first read.
    let refreshes: Bool
    private let key: String?
    private(set) var isLoaded: Bool
    /// The value each control has now, by name; nil sends nothing.
    private var values: [String: String?] = [:]
    /// Each `from` picker's choices as last read, by control name.
    private var options: [String: [LiveDocumentControl.Choice]] = [:]
    private var optionsTask: Task<Void, Never>?
    /// The reads `options` were last asked with.
    private var optionsReads: LiveDocumentReads?
    /// What the blocks read changed: the host applies its document again.
    var onChange: (() -> Void)?
    /// A picker's choices arrived: the bar draws again.
    var onChoicesChange: (() -> Void)?

    /// - Parameters:
    ///   - frontMatter: the document's, when its host reads front matter (a
    ///     note, a file, a plugin page's row; never a chat message).
    ///   - key: names the document for the run's memory of "Load live data".
    init(frontMatter: LiveDocumentFrontMatter?, refreshes: Bool, loadsOnOpen: Bool, key: String?) {
        self.frontMatter = frontMatter
        self.refreshes = refreshes
        self.key = key
        isLoaded = loadsOnOpen || key.map(Self.loadedDocuments.contains) == true
    }

    /// Documents whose live data the person loaded in this run of the app.
    private static var loadedDocuments: Set<String> = []

    /// Names a document for `loadedDocuments`: where it is read from and what it says.
    static func key(identity: MarkdownResourceAccess.Identity, sourceFilePath: String?, document: String) -> String {
        var hasher = Hasher()
        hasher.combine(document)
        return [identity.serverID, identity.workspaceID, identity.sessionID, sourceFilePath].map { $0 ?? "-" }
            .joined(separator: "|") + "|\(hasher.finalize())"
    }

    var controls: [LiveDocumentControl] { frontMatter?.controls ?? [] }

    /// What the document's `datasource:` paths may read now.
    var reads: LiveDocumentReads {
        isLoaded ? .loaded(defaults: defaults(excluding: nil), refreshes: refreshes) : .notLoaded
    }

    func loadLiveData() {
        guard !isLoaded else { return }
        isLoaded = true
        if let key {
            if Self.loadedDocuments.count >= 512 { Self.loadedDocuments.removeAll(keepingCapacity: true) }
            Self.loadedDocuments.insert(key)
        }
        onChange?()
    }

    /// The control's value now: what the person chose, else its default.
    func value(of control: LiveDocumentControl) -> String? {
        if let chosen = values[control.name] { return chosen }
        return control.defaultValue
    }

    /// The control's choices: the document's own, then a `from` source's rows.
    func choices(of control: LiveDocumentControl) -> [LiveDocumentControl.Choice] {
        options[control.name] ?? control.choices
    }

    func select(_ value: String?, for control: LiveDocumentControl) {
        guard value != self.value(of: control) else { return }
        values[control.name] = .some(value)
        onChange?()
    }

    /// The values sent as defaults, without `excluded`'s own: a picker's
    /// options are asked with the other controls' values.
    private func defaults(excluding excluded: String?) -> [String: String] {
        var defaults: [String: String] = [:]
        for control in controls where control.name != excluded {
            if let value = value(of: control) { defaults[control.name] = value }
        }
        return defaults
    }

    /// Reads each `from` picker's options through `access`, with the other
    /// controls' values, so a picker that depends on another follows it. A
    /// value no longer offered goes back to the default. Call whenever the
    /// document is drawn: it asks only when `reads` changed since, and a read
    /// the next change overtakes is dropped.
    func loadChoices(access: MarkdownResourceAccess) {
        let pickers = controls.filter { $0.optionsSource != nil }
        guard isLoaded, !pickers.isEmpty, reads != optionsReads else { return }
        optionsReads = reads
        optionsTask?.cancel()
        optionsTask = Task { [weak self] in
            for control in pickers {
                guard let self, let source = control.optionsSource, !Task.isCancelled else { return }
                let embed = MarkdownDataEmbed(
                    reference: ResourceReference(
                        target: source.written, sourceServerID: access.identity.serverID, workspaceID: nil,
                        sourceSessionID: nil, fileCandidatePath: source.written
                    ),
                    kind: .csv
                )
                // Asked each time: a snapshot's reads would keep the first answer of the app's run,
                // and a picker offers the source's rows as they are now.
                let reads = LiveDocumentReads.loaded(defaults: self.defaults(excluding: control.name), refreshes: true)
                guard case .success(let rows) = await VegaLiteChartLoader.loadTable(embed, access: access.reading(reads), fresh: true),
                      !Task.isCancelled else { continue }
                let choices = control.choices(adding: rows)
                guard choices != self.options[control.name] else { continue }
                self.options[control.name] = choices
                let current = self.value(of: control)
                if !choices.contains(where: { $0.value == current }) {
                    let fallback = choices.contains { $0.value == control.defaultValue } ? control.defaultValue : choices.first?.value
                    self.values[control.name] = .some(fallback)
                    self.onChange?()
                }
                self.onChoicesChange?()
            }
        }
    }
}

/// Asks a block's source again when its answer's `max-age` passes, while the
/// block is in a window and the app is active, and never sooner than
/// `LiveDocumentGrammar.refreshFloor` after its last answer. One per block view:
/// blocks that share a path ask together and the loader joins their reads.
@MainActor
final class LiveSourceRefresh {
    /// The block asks its source again (a conditional read: an unchanged
    /// answer redraws nothing). It schedules the next deadline when that read ends.
    var onFire: (() -> Void)?
    private weak var view: UIView?
    private var deadline: ContinuousClock.Instant?
    /// When the block last had an answer: when it scheduled this wait.
    private var answered: ContinuousClock.Instant = .now
    private var clock: LiveSourceClock = .live
    private var task: Task<Void, Never>?
    private var activeObserver: NSObjectProtocol?

    /// Past the server's own expiry, so the read finds the new answer.
    private static let margin: Duration = .milliseconds(300)

    init() {
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume() }
        }
    }

    isolated deinit {
        task?.cancel()
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    /// Waits for `deadline` (nil: the block has nothing to ask again) on behalf of `view`.
    func schedule(at deadline: ContinuousClock.Instant?, for view: UIView, clock: LiveSourceClock = .live) {
        self.view = view
        self.deadline = deadline
        self.clock = clock
        answered = clock.now()
        resume()
    }

    func cancel() {
        deadline = nil
        task?.cancel()
        task = nil
    }

    /// The block came on screen, or the app came forward: wait again, or ask now if it is due.
    func resume() {
        task?.cancel()
        task = nil
        guard let deadline, isOnScreen else { return }
        let due = max(deadline + Self.margin, answered + LiveDocumentGrammar.refreshFloor)
        let sleepUntil = clock.sleepUntil
        task = Task { [weak self] in
            try? await sleepUntil(due)
            guard !Task.isCancelled, let self, self.isOnScreen else { return }
            self.task = nil
            self.deadline = nil
            self.onFire?()
        }
    }

    private var isOnScreen: Bool {
        view?.window != nil && UIApplication.shared.applicationState == .active
    }
}
