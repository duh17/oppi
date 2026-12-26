import Foundation
import UIKit

/// Which paths in code spans name something, as their server says (`capabilities.namedPaths` 2): only such a path is a
/// link with a file's icon, and every other code span stays code.
///
/// A chat's messages come with the answers (`ConversationEntryView.paths`), so a row has them when it is laid out; the rest
/// is asked. They are kept while the chat is open and stored beside its trace. A row keeps the icons it was laid out with
/// until the chat is opened again: a path found later gets its link and colour in place, which moves nothing.
@MainActor
final class NamedPaths {
    static let shared = NamedPaths()

    struct Question: Hashable, Encodable, Sendable {
        let path: String
        let near: [String]
    }

    enum Kind: String, Codable, Sendable {
        case file, directory
        /// The server looks there only at a tap, as macOS might ask on the computer: drawn by its form.
        case unseen
    }

    struct Answer: Codable, Equatable, Sendable {
        /// Nil: nothing the person may open here.
        var kind: Kind?
        /// The folders near it that it was looked for in.
        var near: [String]
    }

    /// What a server can be asked. `asksMany` is nil until it said what it can.
    struct Server {
        let asksMany: Bool?
        let ask: @MainActor (_ questions: [Question], _ workspaceID: String, _ sessionID: String?) async throws -> [String]
    }

    /// A chat, or a project whose documents are read.
    private struct Place: Hashable {
        let serverID: String
        let workspaceID: String
        let sessionID: String?
    }

    private struct Held {
        var answers: [String: Answer] = [:]
        /// Those answered since the chat was opened.
        var current: Set<String> = []
        var asked: Set<Question> = []
        var queue: [Question] = []
        /// The round of requests under way; another one takes over when the server is back.
        var sending: UUID?
        /// By page (`PathLooks`): the paths it was laid out with an icon for.
        var icons: [String: [String: PathLook]] = [:]
    }

    private static let questionsAtOnce = 100

    private let cache: TimelineCache
    private var held: [Place: Held] = [:]
    private let shown = NSHashTable<UIView>.weakObjects()
    var server: (_ serverID: String) -> Server? = { _ in nil }
    /// Whether a server is remembered as one with places, a Pi Roam, also while it can't be reached.
    var hasPlaces: (_ serverID: String) -> Bool = SharedConstants.serverHasPlaces

    init(cache: TimelineCache = .shared) {
        self.cache = cache
    }

    // MARK: - Reading

    /// How `reference` is drawn in a text laid out now.
    func look(_ reference: ResourceReference) -> PathLook {
        guard let place = Self.place(of: reference), let path = reference.fileCandidatePath else { return .plain }
        let byForm: PathLook = path.hasSuffix("/") ? .directory : .file
        // An Oppi server and an older plugin say nothing of many paths at once, but a tap looks for one.
        guard server(place.serverID)?.asksMany ?? hasPlaces(place.serverID) else { return byForm }
        switch held[place]?.answers[path]?.kind {
        case .file: return .file
        case .directory: return .directory
        case .unseen: return byForm
        case nil: return .plain
        }
    }

    /// The same on `page`, a message's or document's text, with the icons it was laid out with first.
    func look(_ reference: ResourceReference, on page: String) -> PathLook {
        let look = look(reference)
        guard let place = Self.place(of: reference), let icons = held[place]?.icons[page] else { return look }
        return icons[reference.fileCandidatePath ?? ""] ?? (look.opens ? .link : .plain)
    }

    func forgetLayout(of page: String) {
        for place in held.keys { held[place]?.icons[page] = nil }
    }

    /// `page` was laid out with `looks`.
    func laidOut(_ page: String, as looks: [(reference: ResourceReference, look: PathLook)]) {
        guard let place = looks.first.flatMap({ Self.place(of: $0.reference) }), held[place]?.icons[page] == nil else { return }
        held[place, default: Held()].icons[page] = Dictionary(
            looks.compactMap { $0.look.hasIcon ? ($0.reference.fileCandidatePath ?? "", $0.look) : nil }
        ) { first, _ in first }
    }

    // MARK: - Answers

    /// What the server says of the paths in the messages of a chat (`ConversationEntryView.paths`), before they are drawn.
    func learn(from entries: [ConversationEntryView], serverID: String, workspaceID: String, sessionID: String) {
        let place = Place(serverID: serverID, workspaceID: workspaceID, sessionID: sessionID)
        var learned = false
        for entry in entries {
            for text in entry.saidTexts {
                for reference in Self.references(in: text, serverID: serverID, workspaceID: workspaceID, sessionID: sessionID) {
                    guard let path = reference.fileCandidatePath else { continue }
                    if let kinds = entry.paths {
                        learn(kinds[reference.target].flatMap(Kind.init), Question(path: path, near: reference.nearFolders), place)
                        learned = true
                    } else if held[place]?.answers[path]?.kind == nil {
                        // What wasn't there may have been made for this message.
                        held[place]?.current.remove(path)
                    }
                }
            }
        }
        guard learned else { return }
        store(place)
        redraw()
    }

    private func learn(_ kind: Kind?, _ question: Question, _ place: Place) {
        var here = held[place] ?? Held()
        var answer = Answer(kind: kind, near: question.near)
        if here.current.contains(question.path), let known = here.answers[question.path] {
            // Another message names other folders near it: found there, it is found.
            if known.kind != nil, kind == nil { return }
            if known.kind == nil, kind == nil { answer.near = Array(Set(known.near).union(answer.near)) }
        }
        here.answers[question.path] = answer
        here.current.insert(question.path)
        held[place] = here
    }

    /// Asks for those not answered since the chat was opened.
    func ask(_ references: [ResourceReference]) {
        for reference in references {
            guard let place = Self.place(of: reference), let path = reference.fileCandidatePath else { continue }
            let question = Question(path: path, near: reference.nearFolders)
            var here = held[place] ?? Held()
            if let answer = here.answers[path], here.current.contains(path),
               answer.kind != nil || question.near.allSatisfy(answer.near.contains) { continue }
            guard here.asked.insert(question).inserted else { continue }
            here.queue.append(question)
            held[place] = here
            if here.sending == nil { start(place) }
        }
    }

    /// Asks for every path message `text` of a chat writes.
    func ask(in text: String, serverID: String, workspaceID: String, sessionID: String) {
        ask(Self.references(in: text, serverID: serverID, workspaceID: workspaceID, sessionID: sessionID))
    }

    private static func references(
        in text: String, serverID: String, workspaceID: String, sessionID: String
    ) -> [ResourceReference] {
        guard text.utf8.contains(UInt8(ascii: "`")) else { return [] }
        let folders = NearFolders(in: text)
        return Set(folders.spans.map(\.code)).compactMap { code in
            MarkdownWikiLinkRewriter.pathReference(
                code, serverID: serverID, workspaceID: workspaceID, sessionID: sessionID, sourceDirectory: nil
            )?.near(folders.folders(near: code))
        }
    }

    private func start(_ place: Place) {
        let round = UUID()
        held[place]?.sending = round
        Task {
            await send(place, round)
            if held[place]?.sending == round { held[place]?.sending = nil }
        }
    }

    private func send(_ place: Place, _ round: UUID) async {
        // Without a connection they wait for it (`connected`).
        guard let server = server(place.serverID), server.asksMany != nil else { return }
        while held[place]?.sending == round, let queue = held[place]?.queue, !queue.isEmpty {
            let questions = Array(queue.prefix(Self.questionsAtOnce))
            held[place]?.queue.removeFirst(questions.count)
            guard server.asksMany == true else { continue }
            let kinds = (try? await server.ask(questions, place.workspaceID, place.sessionID)) ?? []
            // Those that got no answer go with the next that are asked for, or when the server is back.
            guard !kinds.isEmpty else {
                if held[place]?.sending == round { held[place]?.queue.insert(contentsOf: questions, at: 0) }
                return
            }
            held[place]?.asked.subtract(questions)
            for (question, kind) in zip(questions, kinds) where kind != "unknown" {
                learn(Kind(rawValue: kind), question, place)
            }
            store(place)
            redraw()
        }
    }

    private func store(_ place: Place) {
        guard let sessionID = place.sessionID, let answers = held[place]?.answers else { return }
        Task { [cache] in await cache.saveNamedPaths(answers, sessionId: sessionID, serverId: place.serverID) }
    }

    // MARK: - Life of a chat

    /// The answers of a chat as stored, before its first row is drawn.
    func load(serverID: String, workspaceID: String, sessionID: String) async {
        let place = Place(serverID: serverID, workspaceID: workspaceID, sessionID: sessionID)
        guard held[place] == nil, let answers = await cache.loadNamedPaths(sessionId: sessionID, serverId: serverID) else { return }
        held[place, default: Held()].answers.merge(answers) { now, _ in now }
    }

    /// A chat is opened: its rows are laid out anew, and what it knows is asked again.
    func opened(sessionID: String) {
        for (place, here) in held where place.sessionID == sessionID { held[place] = Held(answers: here.answers) }
    }

    /// The server said what it can, or is back.
    func connected(to serverID: String) {
        for (place, here) in held where place.serverID == serverID && !here.asked.isEmpty {
            held[place]?.queue = Array(here.asked)
            start(place)
        }
        redraw()
    }

    /// `view` shows paths, so it is told of answers (`PathShowing`).
    func shows(_ view: some PathShowing) {
        shown.add(view)
    }

    private func redraw() {
        for case let view as any PathShowing in shown.allObjects { view.linkPaths(by: look) }
    }

    private static func place(of reference: ResourceReference) -> Place? {
        guard let serverID = reference.sourceServerID, !serverID.isEmpty,
              let workspaceID = reference.workspaceID, !workspaceID.isEmpty else { return nil }
        let sessionID = reference.sourceSessionID.flatMap { $0.isEmpty ? nil : $0 }
        return Place(serverID: serverID, workspaceID: workspaceID, sessionID: sessionID)
    }
}

/// A view that shows paths in code spans.
@MainActor
protocol PathShowing: UIView {
    /// Makes links, in place, of those found since they were drawn.
    func linkPaths(by look: (ResourceReference) -> PathLook)
}

extension UIView {
    /// `linkPaths` for every text below this view.
    func linkPathsBelow(by look: (ResourceReference) -> PathLook) {
        for view in subviews {
            switch view {
            case let text as UITextView: text.linkPaths(by: look)
            case let grid as MarkdownTableGridView: grid.linkPaths(by: look)
            default: view.linkPathsBelow(by: look)
            }
        }
    }
}

private extension UITextView {
    func linkPaths(by look: (ResourceReference) -> PathLook) {
        guard textStorage.hasPathsToLink(by: look) else { return }
        withoutActuallyEscaping(look) { look in
            let edit = { [textStorage] in
                textStorage.beginEditing()
                textStorage.linkPaths(by: look)
                textStorage.endEditing()
            }
            if let content = textLayoutManager?.textContentManager as? NSTextContentStorage {
                content.performEditingTransaction(edit)
            } else {
                edit()
            }
        }
    }
}
