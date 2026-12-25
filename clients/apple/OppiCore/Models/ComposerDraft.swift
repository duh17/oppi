import Foundation

struct ComposerDraftKey: Codable, Hashable, Sendable {
    let serverID: String
    let workspaceID: String
    let sessionID: String

    init?(serverID: String, workspaceID: String, sessionID: String) {
        let normalizedServerID = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedWorkspaceID = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedServerID.isEmpty,
              !normalizedWorkspaceID.isEmpty,
              !normalizedSessionID.isEmpty else {
            return nil
        }

        self.serverID = normalizedServerID
        self.workspaceID = normalizedWorkspaceID
        self.sessionID = normalizedSessionID
    }
}

struct ComposerDraftRepoPointer: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case workspaceFile
        case reviewFile
        case gitCommit
        /// A thing of the server's, `path` being its link. Stored apart (`ComposerDraftPayload`).
        case thing
    }

    let path: String
    let isDirectory: Bool
    let kind: Kind
    let displayPrefix: String?
    let commitMessage: String?
    /// Only of kind `thing`.
    var thing: ThingCard?

    init(thing: ThingCard) {
        self.init(path: thing.link, isDirectory: false, kind: .thing, displayPrefix: thing.type)
        self.thing = thing
    }

    init(
        path: String,
        isDirectory: Bool,
        kind: Kind,
        displayPrefix: String?,
        commitMessage: String? = nil
    ) {
        self.path = path
        self.isDirectory = isDirectory
        self.kind = kind
        self.displayPrefix = displayPrefix
        let trimmedMessage = commitMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.commitMessage = trimmedMessage?.isEmpty == false ? trimmedMessage : nil
    }
}

extension ComposerDraftRepoPointer {
    private enum CodingKeys: String, CodingKey {
        case path, isDirectory, kind, displayPrefix, commitMessage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let path = try container.decode(String.self, forKey: .path)
        let isDirectory = try container.decode(Bool.self, forKey: .isDirectory)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let displayPrefix = try container.decodeIfPresent(String.self, forKey: .displayPrefix)
        let commitMessage = try container.decodeIfPresent(String.self, forKey: .commitMessage)
        self.init(
            path: path,
            isDirectory: isDirectory,
            kind: kind,
            displayPrefix: displayPrefix,
            commitMessage: commitMessage
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encode(isDirectory, forKey: .isDirectory)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(displayPrefix, forKey: .displayPrefix)
        try container.encodeIfPresent(commitMessage, forKey: .commitMessage)
    }
}

struct ComposerDraftAttachment: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case image
        case localFile
        case uploaded
    }

    let id: String
    let displayName: String
    let mimeType: String
    let source: Source
    var relativePath: String?
    let sizeBytes: Int
    let uploadedReference: ChatAttachmentRef?

    init(
        id: String,
        displayName: String,
        mimeType: String,
        source: Source,
        relativePath: String? = nil,
        sizeBytes: Int,
        uploadedReference: ChatAttachmentRef? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.mimeType = mimeType
        self.source = source
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.uploadedReference = uploadedReference
    }
}

/// The host's queued messages this phone is moving into its draft, by item id. Stored with the
/// draft's words in one write, so a lost answer or a relaunch neither drops one nor adds it twice.
struct ReturnedMessageIDs: Codable, Equatable, Sendable {
    /// Waited when this phone pressed Stop and not listed by the host since. A Stop on another
    /// device adds none: its messages are that device's to take.
    var stopped: [String] = []
    /// In the draft, and the host has not confirmed yet that it let go.
    var inDraft: [String] = []

    var isEmpty: Bool { stopped.isEmpty && inDraft.isEmpty }
}

/// A message nobody confirmed, as it was sent: its server may have it. Sent again as this same turn it goes there once.
struct UnconfirmedTurn: Codable, Equatable, Sendable {
    let clientTurnId: String
    /// Nil for one sent while the agent rested.
    let behavior: StreamingBehavior?
    let message: String
    let attachments: [ChatAttachmentRef]?
    let context: [PromptContextItem]?
    /// The newest entry the chat had before it: the message is among later ones, or not there yet.
    let after: Int
}

struct ComposerDraftPayload: Codable, Equatable, Sendable {
    var text: String { didSet { if text != oldValue { unconfirmed = nil } } }
    var repoPointers: [ComposerDraftRepoPointer] { didSet { if repoPointers != oldValue { unconfirmed = nil } } }
    var attachments: [ComposerDraftAttachment] {
        didSet { if attachments.map(\.id) != oldValue.map(\.id) { unconfirmed = nil } }
    }
    /// How this very draft was sent, when it came back because nobody confirmed it. Any change to the draft makes it
    /// another message, and the same words written anew are one too.
    var unconfirmed: UnconfirmedTurn?
    /// Only on a stored draft; nil when there are none.
    var returned: ReturnedMessageIDs?

    /// The draft without `returned`: what a send sends.
    var words: Self {
        var words = self
        words.returned = nil
        return words
    }

    static let empty = Self(text: "", repoPointers: [], attachments: [])

    init(
        text: String,
        repoPointers: [ComposerDraftRepoPointer],
        attachments: [ComposerDraftAttachment] = []
    ) {
        self.text = text
        self.repoPointers = repoPointers
        self.attachments = attachments
    }

    var isEmpty: Bool {
        text.isEmpty && repoPointers.isEmpty && attachments.isEmpty && returned == nil
    }
}

extension ComposerDraftPayload {
    private enum CodingKeys: String, CodingKey {
        case text, repoPointers, things, attachments, returned, unconfirmed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        repoPointers = try container.decode([ComposerDraftRepoPointer].self, forKey: .repoPointers)
            + (container.decodeIfPresent([ThingCard].self, forKey: .things) ?? []).map(ComposerDraftRepoPointer.init(thing:))
        attachments = try container.decodeIfPresent([ComposerDraftAttachment].self, forKey: .attachments) ?? []
        returned = try container.decodeIfPresent(ReturnedMessageIDs.self, forKey: .returned)
        unconfirmed = try container.decodeIfPresent(UnconfirmedTurn.self, forKey: .unconfirmed)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        // Apart from the files: an app from before things couldn't read their kind, and would lose every draft.
        try container.encode(repoPointers.filter { $0.thing == nil }, forKey: .repoPointers)
        let things = repoPointers.compactMap(\.thing)
        if !things.isEmpty { try container.encode(things, forKey: .things) }
        try container.encode(attachments, forKey: .attachments)
        try container.encodeIfPresent(returned, forKey: .returned)
        try container.encodeIfPresent(unconfirmed, forKey: .unconfirmed)
    }
}

struct ComposerDraftRecord: Codable, Equatable, Sendable {
    let key: ComposerDraftKey
    var payload: ComposerDraftPayload
    var revision: UInt64
    var updatedAt: Date
}
