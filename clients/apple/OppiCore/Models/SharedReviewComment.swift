import Foundation

/// A comment on a diff that the server keeps for everyone in the session (`capabilities.reviewComments`): this app and
/// the server's own page show and change the same ones.
struct SharedReviewComment: Decodable, Sendable, Equatable, Identifiable {
    enum State: String, Decodable, Sendable { case draft, open, resolved }
    enum Side: String, Codable, Sendable { case old, new }

    let id: String
    /// The comment this one answers; nil starts a thread.
    var thread: String?
    let path: String
    let side: Side
    let line: Int
    let endLine: Int
    /// The lines' text as the commenter saw them: it finds them again once they moved.
    let quote: [String]
    var body: String
    /// `person` or `agent`.
    let author: String
    let name: String
    let mine: Bool
    let at: Int64
    var state: State
    /// On another repository than the one this chat works in.
    var elsewhere: Bool?
}

/// One change of a session's comments, as the server takes it.
struct SharedReviewChange: Encodable, Sendable {
    let action: String
    var comment: String?
    var body: String?
    var path: String?
    var side: SharedReviewComment.Side?
    var line: Int?
    var quote: [String]?
    /// The commit the lines are of; nil for uncommitted changes.
    var commit: String?
    var resolved: Bool?
    var requestId: String?
    var sharing: AISharing?
}

/// A comment and its answers, oldest first.
struct SharedReviewThread: Equatable, Sendable {
    let start: SharedReviewComment
    var replies: [SharedReviewComment] = []

    /// The threads on `path` in this chat's repository.
    static func on(_ path: String, in comments: [SharedReviewComment]) -> [Self] {
        comments.filter { $0.thread == nil && $0.path == path && $0.elsewhere != true }
            .map { start in Self(start: start, replies: comments.filter { $0.thread == start.id }) }
    }

    /// Which of a diff's `lines` it stands under: its last one, by number while the text is still the same, else
    /// where its lines stand together now. Nil: outdated. The server's page goes by the same rule.
    func row(in lines: [WorkspaceReviewDiffLine]) -> Int? {
        let (side, quote) = (start.side, start.quote)
        if let row = lines.firstIndex(where: { $0.number(on: side) == start.endLine && (quote.isEmpty || $0.text == quote.last) }) {
            return row
        }
        let onSide = lines.indices.filter { lines[$0].number(on: side) != nil }
        guard !quote.isEmpty, onSide.count >= quote.count else { return nil }
        return (0...(onSide.count - quote.count)).first { from in
            quote.indices.allSatisfy { lines[onSide[from + $0]].text == quote[$0] }
        }.map { onSide[$0 + quote.count - 1] }
    }
}

/// The lines of one side of a diff a new comment is on.
struct SharedReviewLines: Equatable, Sendable {
    /// The most lines a comment quotes.
    static let most = 50

    let side: SharedReviewComment.Side
    let line: Int
    let quote: [String]

    /// The selected `rows`, by kind and shown number: the new side unless only removed lines are selected, and within
    /// one hunk, so the lines stand together.
    init?(rows: [(kind: WorkspaceReviewDiffLine.Kind, number: Int)], in hunks: [WorkspaceReviewDiffHunk]) {
        let side: SharedReviewComment.Side = rows.allSatisfy { $0.kind == .removed } ? .old : .new
        let numbers = rows.filter { side == .old || $0.kind != .removed }.map(\.number)
        guard let first = numbers.min(), let last = numbers.max(),
              let hunk = hunks.first(where: { $0.lines.contains { $0.number(on: side) == first } }) else { return nil }
        self.side = side
        line = first
        quote = Array(hunk.lines.filter { (first...last).contains($0.number(on: side) ?? 0) }.map(\.text).prefix(Self.most))
    }
}

extension WorkspaceReviewDiffLine {
    /// Its number on `side`; nil where it isn't there.
    func number(on side: SharedReviewComment.Side) -> Int? {
        switch side {
        case .old: kind == .added ? nil : oldLine
        case .new: kind == .removed ? nil : newLine
        }
    }
}
