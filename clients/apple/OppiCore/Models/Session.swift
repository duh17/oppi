import Foundation

/// Session status matching server's `Session.status`.
///
/// A status a later server adds decodes as `.unknown` instead of failing the session.
/// The app treats it as a neutral idle state: not running, not ended.
enum SessionStatus: String, Codable, Sendable {
    case starting
    case ready
    case busy
    case stopping
    case stopped
    case error
    case unknown

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }

    var isRunning: Bool {
        self == .busy || self == .stopping
    }

    var isTerminal: Bool {
        self == .ready || self == .stopped || self == .error
    }
}

/// OSC 7501 program status state, matching the server's `ProgramStatusState`.
///
/// Lifecycle `SessionStatus` drives controls; status surfaces read this. A value a later
/// server adds decodes as `.unknown` instead of failing the session row.
enum ProgramStatusState: Sendable, Hashable, Codable {
    case idle
    case working
    case done
    case blocked
    case error
    case unknown(String)

    init(rawValue: String) {
        switch rawValue {
        case "idle": self = .idle
        case "working": self = .working
        case "done": self = .done
        case "blocked": self = .blocked
        case "error": self = .error
        default: self = .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .idle: "idle"
        case .working: "working"
        case .done: "done"
        case .blocked: "blocked"
        case .error: "error"
        case .unknown(let value): value
        }
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Why a `blocked` program waits, matching the server's `ProgramStatusKind`.
/// Unknown future kinds decode as `.unknown`.
enum ProgramStatusKind: Sendable, Hashable, Codable {
    case permission
    case question
    case auth
    case unknown(String)

    init(rawValue: String) {
        switch rawValue {
        case "permission": self = .permission
        case "question": self = .question
        case "auth": self = .auth
        default: self = .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .permission: "permission"
        case .question: "question"
        case .auth: "auth"
        case .unknown(let value): value
        }
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Server-derived OSC 7501 program status for a session. `message` is one line (session
/// name, dialog title, or first error line) and is never a prompt or model output.
/// `since` arrives as Unix milliseconds.
struct ProgramStatus: Sendable, Equatable, Codable {
    var state: ProgramStatusState
    /// Present for `blocked` only.
    var kind: ProgramStatusKind?
    var message: String?
    var since: Date

    init(
        state: ProgramStatusState,
        kind: ProgramStatusKind? = nil,
        message: String? = nil,
        since: Date
    ) {
        self.state = state
        self.kind = kind
        self.message = message
        self.since = since
    }

    private enum CodingKeys: String, CodingKey {
        case state, kind, message, since
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(ProgramStatusState.self, forKey: .state)
        // A kind that is not a string is malformed; the field is optional detail, so drop it.
        kind = (try? container.decodeIfPresent(ProgramStatusKind.self, forKey: .kind)) ?? nil
        message = try container.decodeIfPresent(String.self, forKey: .message)
        since = Date(
            timeIntervalSince1970: try container.decode(Double.self, forKey: .since) / 1000
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(message, forKey: .message)
        try container.encode(since.timeIntervalSince1970 * 1000, forKey: .since)
    }
}

/// Agent engine behind a managed session. Summaries carry `engine: "durable"`;
/// full `Session` payloads mark the durable engine with `serverDurable`. Absent is classic.
enum SessionEngine: String, Codable, Sendable {
    case classic
    case durable
}

enum SessionRuntimeKind: String, Codable, Sendable {
    case oppi
    case piTui = "pi-tui"

    /// Persist writes Pi user settings. Mirrored TUI sessions cannot do that through Oppi.
    var supportsPersistingDefaults: Bool { self != .piTui }

    static let persistUnsupportedMessage = "Mirrored Pi sessions cannot save a global default."
}

struct PiTuiMirrorTerminalInfo: Codable, Sendable, Equatable {
    var bridgeId: String?
    var hostname: String?
    var pid: Int?
    var cwd: String?
    var connectedAt: Double?
    var lastSeenAt: Double?
    var disconnectedAt: Double?
}

struct PiTuiMirrorSessionMetadata: Codable, Sendable, Equatable {
    var status: String
    var terminal: PiTuiMirrorTerminalInfo?
    var capabilities: [String]?
    var protocolVersion: Int?
}

/// What a guided composer (the Oppi bar, Create with Oppi, Edit with Session) sets up.
enum ControlSessionDomain: String, Codable, Sendable {
    case agents
    case extensions
    case schedules
    case skills
    case themes
    case workspaces

    /// The kind of thing a guided session creates or revises, as titles name it.
    var title: String {
        switch self {
        case .agents: "Agent"
        case .extensions: "Extension"
        case .schedules: "Schedule"
        case .skills: "Skill"
        case .themes: "Theme"
        case .workspaces: "Workspace"
        }
    }
}

enum ControlSessionIntent: String, Codable, Sendable {
    case create
    case revise
}

/// Presentation-only subset of immutable session launch metadata.
/// Execution identity remains server-owned through Agent ID and version.
struct SessionLaunchMetadata: Codable, Sendable, Equatable {
    var agentId: String?
    var agentIcon: IconChoice?
}

/// Selects the server route family for operations on a focused session.
enum SessionRouteScope: Sendable, Hashable {
    case workspace(String)

    var workspaceId: String {
        switch self {
        case .workspace(let id): id
        }
    }

    var composerDraftScopeID: String { workspaceId }
}

/// Session model matching server's `Session` type.
///
/// Server sends timestamps as Unix milliseconds (not ISO 8601).
/// Manual Decodable handles the conversion.
struct Session: Identifiable, Sendable, Equatable {
    let id: String
    var workspaceId: String?
    var workspaceName: String?
    var worktreeId: String? = nil
    var name: String?
    var status: SessionStatus
    let createdAt: Date
    var lastActivity: Date
    var lastAgentReplyAt: Date? = nil
    var currentTurnStartedAt: Date? = nil
    /// Server-derived program status; absent on servers that predate it.
    var programStatus: ProgramStatus? = nil
    /// Nil where the server marks no sessions, or doesn't know this one's.
    var standing: SessionStanding? = nil
    var model: String?

    var messageCount: Int
    var tokens: TokenUsage
    var cost: Double
    var changeStats: SessionChangeStats? = nil

    // Context usage (pi TUI-style status bar)
    var contextTokens: Int?    // context size the server derived from the last message usage
    var contextWindow: Int?    // model's total context window

    var firstMessage: String?
    var lastMessage: String?

    // Agent config state (synced from pi get_state)
    var thinkingLevel: String?

    // Runtime ownership
    var runtime: SessionRuntimeKind? = nil
    var supportsPersistingDefaults: Bool { runtime != .piTui }
    var mirror: PiTuiMirrorSessionMetadata? = nil
    var launch: SessionLaunchMetadata? = nil
    /// Launching session; the inbox groups session threads by this edge.
    var parentSessionId: String? = nil
    /// A subagent on a server that marks its sessions (`standing`): it shows one inside its session,
    /// so the app opens and follows it, and no list has a row or a thread of it.
    var isUnlisted: Bool { parentSessionId != nil && standing != nil }

    // Privacy / persistence
    var ephemeral: Bool?

    /// Non-fatal session notices from the server. Not part of SessionSummary.
    var warnings: [String]? = nil

    var engine: SessionEngine = .classic

    /// Whether the session list shows this session's durable ∞ mark: hidden on a durable-only
    /// server, where every session is durable and the mark says nothing.
    func showsDurableMark(serverOffersClassic: Bool) -> Bool {
        engine == .durable && serverOffersClassic
    }

    /// Route family from session fields alone; nil without a workspace id.
    var routeScope: SessionRouteScope? {
        guard let workspaceId, !workspaceId.isEmpty else { return nil }
        return .workspace(workspaceId)
    }

    /// Display title: name, first message preview, or session ID prefix.
    var displayTitle: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let firstMessage = firstMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !firstMessage.isEmpty {
            return String(firstMessage.prefix(80))
        }
        return "Session \(String(id.prefix(8)))"
    }

    /// Newly created draft session with no prompt sent yet.
    ///
    /// Older servers persisted these as `.starting`, while newer ones return
    /// `.ready`. In both cases the user-facing state is idle / awaiting input,
    /// not actively working.
    var isAwaitingFirstPrompt: Bool {
        guard messageCount == 0 else { return false }
        guard firstMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true else {
            return false
        }
        guard lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true else {
            return false
        }

        switch status {
        case .starting, .ready, .unknown:
            return true
        case .busy, .stopping, .stopped, .error:
            return false
        }
    }
}

struct TokenUsage: Codable, Sendable, Equatable {
    var input: Int
    var output: Int
    var cacheRead: Int?
    var cacheWrite: Int?
}

/// Mirrors `SessionChangeStats` in `server/src/shared/types/session.ts`.
/// `filesChanged`/`changedFiles` are the files this session's own edit/write
/// calls touched (approximate: bash and other tools are not seen).
struct SessionChangeStats: Codable, Sendable, Equatable {
    var mutatingToolCalls: Int
    var compactionCount: Int? = nil
    var filesChanged: Int
    var changedFiles: [String]
    var changedFilesOverflow: Int?
}

struct SessionSummaryAttentionCounts: Sendable, Equatable {
    var pendingAskCount: Int

    static let none = SessionSummaryAttentionCounts(pendingAskCount: 0)

    var hasAttention: Bool {
        pendingAskCount > 0
    }
}

/// Cold-lane projection for workspace lists and cross-session status surfaces.
///
/// Unlike full `Session` state, summaries are intended to be sparse and
/// low-frequency. Timeline deltas should not require this model to change.
struct SessionSummary: Sendable, Equatable {
    let id: String
    var workspaceId: String?
    var workspaceName: String?
    var worktreeId: String? = nil
    var name: String?
    var status: SessionStatus
    let createdAt: Date
    var lastActivity: Date
    var lastAgentReplyAt: Date?
    var currentTurnStartedAt: Date?
    var programStatus: ProgramStatus? = nil
    var standing: SessionStanding? = nil
    var model: String?
    var messageCount: Int
    var tokens: TokenUsage
    var cost: Double
    var changeStats: SessionChangeStats?
    var contextTokens: Int?
    var contextWindow: Int?
    var firstMessage: String?
    var lastMessage: String?
    var thinkingLevel: String?
    var runtime: SessionRuntimeKind? = nil
    var supportsPersistingDefaults: Bool { runtime != .piTui }
    var mirror: PiTuiMirrorSessionMetadata? = nil
    var agentId: String? = nil
    var agentIcon: IconChoice? = nil
    var parentSessionId: String? = nil
    var ephemeral: Bool?
    var engine: SessionEngine = .classic
    var pendingAskCount: Int {
        didSet { hasPendingAskCount = true }
    }
    fileprivate(set) var hasPendingAskCount: Bool

    var attentionCounts: SessionSummaryAttentionCounts {
        SessionSummaryAttentionCounts(pendingAskCount: pendingAskCount)
    }

    var session: Session {
        Session(
            id: id,
            workspaceId: workspaceId,
            workspaceName: workspaceName,
            worktreeId: worktreeId,
            name: name,
            status: status,
            createdAt: createdAt,
            lastActivity: lastActivity,
            lastAgentReplyAt: lastAgentReplyAt,
            currentTurnStartedAt: currentTurnStartedAt,
            programStatus: programStatus,
            standing: standing,
            model: model,
            messageCount: messageCount,
            tokens: tokens,
            cost: cost,
            changeStats: changeStats,
            contextTokens: contextTokens,
            contextWindow: contextWindow,
            firstMessage: firstMessage,
            lastMessage: lastMessage,
            thinkingLevel: thinkingLevel,
            runtime: runtime,
            mirror: mirror,
            launch: agentId.map { SessionLaunchMetadata(agentId: $0, agentIcon: agentIcon) },
            parentSessionId: parentSessionId,
            ephemeral: ephemeral,
            engine: engine
        )
    }
}

extension SessionSummary {
    init(from session: Session) {
        self.id = session.id
        self.workspaceId = session.workspaceId
        self.workspaceName = session.workspaceName
        self.worktreeId = session.worktreeId
        self.name = session.name
        self.status = session.status
        self.createdAt = session.createdAt
        self.lastActivity = session.lastActivity
        self.lastAgentReplyAt = session.lastAgentReplyAt
        self.currentTurnStartedAt = session.currentTurnStartedAt
        self.programStatus = session.programStatus
        self.standing = session.standing
        self.model = session.model
        self.messageCount = session.messageCount
        self.tokens = session.tokens
        self.cost = session.cost
        self.changeStats = session.changeStats
        self.contextTokens = session.contextTokens
        self.contextWindow = session.contextWindow
        self.firstMessage = session.firstMessage
        self.lastMessage = session.lastMessage
        self.thinkingLevel = session.thinkingLevel
        self.runtime = session.runtime
        self.mirror = session.mirror
        self.agentId = session.launch?.agentId
        self.agentIcon = session.launch?.agentIcon
        self.parentSessionId = session.parentSessionId
        self.ephemeral = session.ephemeral
        self.engine = session.engine
        self.pendingAskCount = 0
        self.hasPendingAskCount = false
    }
}

private enum SessionWireCodingKeys: String, CodingKey {
    case id, workspaceId, workspaceName, worktreeId
    case name, status, createdAt, lastActivity, lastAgentReplyAt, currentTurnStartedAt
    case programStatus, mark, reason
    case model, messageCount, tokens, cost, changeStats
    case contextTokens, contextWindow, firstMessage, lastMessage
    case thinkingLevel, runtime, mirror, launch, agentId, agentIcon, parentSessionId, ephemeral, warnings
    case pendingAskCount
    case engine, serverDurable
}

private struct LaunchParentWire: Decodable {
    let parentSessionId: String?
}

private struct DecodedSessionWireFields {
    let id: String
    let workspaceId: String?
    let workspaceName: String?
    let worktreeId: String?
    let name: String?
    let status: SessionStatus
    let createdAt: Date
    let lastActivity: Date
    let lastAgentReplyAt: Date?
    let currentTurnStartedAt: Date?
    let programStatus: ProgramStatus?
    let standing: SessionStanding?
    let model: String?
    let messageCount: Int
    let tokens: TokenUsage
    let cost: Double
    let changeStats: SessionChangeStats?
    let contextTokens: Int?
    let contextWindow: Int?
    let firstMessage: String?
    let lastMessage: String?
    let thinkingLevel: String?
    let runtime: SessionRuntimeKind?
    let mirror: PiTuiMirrorSessionMetadata?
    let launch: SessionLaunchMetadata?
    let agentId: String?
    let agentIcon: IconChoice?
    let parentSessionId: String?
    let ephemeral: Bool?
    let warnings: [String]?
    let engine: SessionEngine

    init(from container: KeyedDecodingContainer<SessionWireCodingKeys>) throws {
        id = try container.decode(String.self, forKey: .id)
        workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId)
        workspaceName = try container.decodeIfPresent(String.self, forKey: .workspaceName)
        worktreeId = try container.decodeIfPresent(String.self, forKey: .worktreeId)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        status = try container.decode(SessionStatus.self, forKey: .status)
        createdAt = try container.decodeUnixMilliseconds(forKey: .createdAt)
        lastActivity = try container.decodeUnixMilliseconds(forKey: .lastActivity)
        lastAgentReplyAt = try container.decodeUnixMillisecondsIfPresent(forKey: .lastAgentReplyAt)
        currentTurnStartedAt = try container.decodeUnixMillisecondsIfPresent(forKey: .currentTurnStartedAt)
        // Malformed program status loses that field, never the row: status surfaces are display-only.
        programStatus = (try? container.decodeIfPresent(ProgramStatus.self, forKey: .programStatus)) ?? nil
        standing = try container.decodeStanding()
        model = try container.decodeIfPresent(String.self, forKey: .model)
        // A server that keeps its own places marks each row, and its lists need not know the totals and the engine.
        let isPlaced = container.contains(.mark)
        messageCount = isPlaced
            ? try container.decodeIfPresent(Int.self, forKey: .messageCount) ?? 0 : try container.decode(Int.self, forKey: .messageCount)
        tokens = isPlaced
            ? try container.decodeIfPresent(TokenUsage.self, forKey: .tokens) ?? TokenUsage(input: 0, output: 0)
            : try container.decode(TokenUsage.self, forKey: .tokens)
        cost = isPlaced ? try container.decodeIfPresent(Double.self, forKey: .cost) ?? 0 : try container.decode(Double.self, forKey: .cost)
        changeStats = try container.decodeIfPresent(SessionChangeStats.self, forKey: .changeStats)
        contextTokens = try container.decodeIfPresent(Int.self, forKey: .contextTokens)
        contextWindow = try container.decodeIfPresent(Int.self, forKey: .contextWindow)
        firstMessage = try container.decodeIfPresent(String.self, forKey: .firstMessage)
        lastMessage = try container.decodeIfPresent(String.self, forKey: .lastMessage)
        thinkingLevel = try container.decodeIfPresent(String.self, forKey: .thinkingLevel)
        runtime = try container.decodeIfPresent(SessionRuntimeKind.self, forKey: .runtime)
        mirror = try container.decodeIfPresent(PiTuiMirrorSessionMetadata.self, forKey: .mirror)
        launch = try container.decodeIfPresent(SessionLaunchMetadata.self, forKey: .launch)
        agentId = try container.decodeIfPresent(String.self, forKey: .agentId)
        agentIcon = try container.decodeIfPresent(IconChoice.self, forKey: .agentIcon)
        // Summaries carry the parent at the top level; full `Session` records
        // (connected/state) carry it under `launch`.
        parentSessionId = try container.decodeIfPresent(String.self, forKey: .parentSessionId)
            ?? container.decodeIfPresent(LaunchParentWire.self, forKey: .launch)?.parentSessionId
        ephemeral = try container.decodeIfPresent(Bool.self, forKey: .ephemeral)
        warnings = try container.decodeIfPresent([String].self, forKey: .warnings)
        let serverDurable = try container.decodeIfPresent([String: JSONValue].self, forKey: .serverDurable)
        // Summaries name the engine; full sessions carry the `serverDurable` enrollment.
        // An unknown future engine is not durable, so it reads as classic.
        if let engineName = try container.decodeIfPresent(String.self, forKey: .engine) {
            engine = SessionEngine(rawValue: engineName) ?? .classic
        } else if serverDurable != nil || isPlaced {
            engine = .durable
        } else {
            engine = .classic
        }
    }
}

private extension DecodedSessionWireFields {
    func makeSession() -> Session {
        let presentationLaunch = launch ?? agentId.map {
            SessionLaunchMetadata(agentId: $0, agentIcon: agentIcon)
        }
        return Session(
            id: id,
            workspaceId: workspaceId,
            workspaceName: workspaceName,
            worktreeId: worktreeId,
            name: name,
            status: status,
            createdAt: createdAt,
            lastActivity: lastActivity,
            lastAgentReplyAt: lastAgentReplyAt,
            currentTurnStartedAt: currentTurnStartedAt,
            programStatus: programStatus,
            standing: standing,
            model: model,
            messageCount: messageCount,
            tokens: tokens,
            cost: cost,
            changeStats: changeStats,
            contextTokens: contextTokens,
            contextWindow: contextWindow,
            firstMessage: firstMessage,
            lastMessage: lastMessage,
            thinkingLevel: thinkingLevel,
            runtime: runtime,
            mirror: mirror,
            launch: presentationLaunch,
            parentSessionId: parentSessionId,
            ephemeral: ephemeral,
            warnings: warnings,
            engine: engine
        )
    }

    func makeSummary(pendingAskCount: Int?) -> SessionSummary {
        var summary = SessionSummary(from: makeSession())
        summary.pendingAskCount = pendingAskCount ?? 0
        summary.hasPendingAskCount = pendingAskCount != nil
        return summary
    }
}

private extension KeyedDecodingContainer where Key == SessionWireCodingKeys {
    /// `mark: null` says the session is at rest; without the field, or with a mark this app does
    /// not know, the server said nothing.
    func decodeStanding() throws -> SessionStanding? {
        guard contains(.mark) else { return nil }
        guard let word = try decodeIfPresent(String.self, forKey: .mark) else { return SessionStanding(mark: nil) }
        guard let mark = SessionMark(rawValue: word) else { return nil }
        return SessionStanding(mark: mark, reason: try decodeIfPresent(String.self, forKey: .reason))
    }

    func decodeUnixMilliseconds(forKey key: Key) throws -> Date {
        let milliseconds = try decode(Double.self, forKey: key)
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    func decodeUnixMillisecondsIfPresent(forKey key: Key) throws -> Date? {
        guard let milliseconds = try decodeIfPresent(Double.self, forKey: key) else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }
}

extension SessionStanding {
    /// The `mark` and `reason` of a session's row, for a payload that is not a whole session.
    static func ofRow(_ decoder: Decoder) throws -> SessionStanding? {
        try decoder.container(keyedBy: SessionWireCodingKeys.self).decodeStanding()
    }
}

private extension KeyedEncodingContainer where Key == SessionWireCodingKeys {
    mutating func encodeStanding(_ standing: SessionStanding?) throws {
        guard let standing else { return }
        try encode(standing.mark, forKey: .mark)
        try encodeIfPresent(standing.reason, forKey: .reason)
    }
}

extension SessionSummary: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SessionWireCodingKeys.self)
        let fields = try DecodedSessionWireFields(from: container)
        self = fields.makeSummary(
            pendingAskCount: try container.decodeIfPresent(Int.self, forKey: .pendingAskCount)
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: SessionWireCodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try c.encodeIfPresent(workspaceName, forKey: .workspaceName)
        try c.encodeIfPresent(worktreeId, forKey: .worktreeId)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(programStatus, forKey: .programStatus)
        try c.encodeStanding(standing)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encode(messageCount, forKey: .messageCount)
        try c.encode(tokens, forKey: .tokens)
        try c.encode(cost, forKey: .cost)
        try c.encodeIfPresent(changeStats, forKey: .changeStats)
        try c.encodeIfPresent(contextTokens, forKey: .contextTokens)
        try c.encodeIfPresent(contextWindow, forKey: .contextWindow)
        try c.encodeIfPresent(firstMessage, forKey: .firstMessage)
        try c.encodeIfPresent(lastMessage, forKey: .lastMessage)
        try c.encodeIfPresent(thinkingLevel, forKey: .thinkingLevel)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(mirror, forKey: .mirror)
        try c.encodeIfPresent(agentId, forKey: .agentId)
        try c.encodeIfPresent(agentIcon, forKey: .agentIcon)
        try c.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try c.encodeIfPresent(ephemeral, forKey: .ephemeral)
        if hasPendingAskCount {
            try c.encode(pendingAskCount, forKey: .pendingAskCount)
        }
        if engine == .durable {
            try c.encode(engine, forKey: .engine)
        }
        try c.encode(createdAt.timeIntervalSince1970 * 1000, forKey: .createdAt)
        try c.encode(lastActivity.timeIntervalSince1970 * 1000, forKey: .lastActivity)
        try c.encodeIfPresent(
            lastAgentReplyAt.map { $0.timeIntervalSince1970 * 1000 },
            forKey: .lastAgentReplyAt
        )
        try c.encodeIfPresent(
            currentTurnStartedAt.map { $0.timeIntervalSince1970 * 1000 },
            forKey: .currentTurnStartedAt
        )
    }
}

// MARK: - Codable (Unix millisecond timestamps)

extension Session: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SessionWireCodingKeys.self)
        let fields = try DecodedSessionWireFields(from: container)
        self = fields.makeSession()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: SessionWireCodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try c.encodeIfPresent(workspaceName, forKey: .workspaceName)
        try c.encodeIfPresent(worktreeId, forKey: .worktreeId)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encode(messageCount, forKey: .messageCount)
        try c.encode(tokens, forKey: .tokens)
        try c.encode(cost, forKey: .cost)
        try c.encodeIfPresent(changeStats, forKey: .changeStats)
        try c.encodeIfPresent(programStatus, forKey: .programStatus)
        try c.encodeStanding(standing)
        try c.encodeIfPresent(contextTokens, forKey: .contextTokens)
        try c.encodeIfPresent(contextWindow, forKey: .contextWindow)
        try c.encodeIfPresent(firstMessage, forKey: .firstMessage)
        try c.encodeIfPresent(lastMessage, forKey: .lastMessage)
        try c.encodeIfPresent(thinkingLevel, forKey: .thinkingLevel)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(mirror, forKey: .mirror)
        try c.encodeIfPresent(launch, forKey: .launch)
        try c.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try c.encodeIfPresent(ephemeral, forKey: .ephemeral)
        try c.encodeIfPresent(warnings, forKey: .warnings)
        if engine == .durable {
            try c.encode(engine, forKey: .engine)
        }

        try c.encode(createdAt.timeIntervalSince1970 * 1000, forKey: .createdAt)
        try c.encode(lastActivity.timeIntervalSince1970 * 1000, forKey: .lastActivity)
        try c.encodeIfPresent(
            lastAgentReplyAt.map { $0.timeIntervalSince1970 * 1000 },
            forKey: .lastAgentReplyAt
        )
        try c.encodeIfPresent(
            currentTurnStartedAt.map { $0.timeIntervalSince1970 * 1000 },
            forKey: .currentTurnStartedAt
        )
    }
}

/// Where text sent to a model or provider goes, supplied by the host as structured parts
/// (`ModelInfo.destination` and `ProviderAuthProviderStatus.destination`) so clients compose
/// UI labels and consent sentences without embedding pre-formatted strings.
struct ModelDestination: Codable, Sendable, Equatable, Hashable {
    enum Kind: Sendable, Equatable, Hashable, Codable {
        case host
        case network
        case cloud
        case unknown(String)

        init(rawValue: String) {
            switch rawValue {
            case "host": self = .host
            case "network": self = .network
            case "cloud": self = .cloud
            default: self = .unknown(rawValue)
            }
        }

        var rawValue: String {
            switch self {
            case .host: "host"
            case .network: "network"
            case .cloud: "cloud"
            case .unknown(let value): value
            }
        }

        init(from decoder: Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    enum Forwarding: Sendable, Equatable, Hashable, Codable {
        case modelHost
        case unknown(String)

        init(rawValue: String) {
            switch rawValue {
            case "modelHost": self = .modelHost
            default: self = .unknown(rawValue)
            }
        }

        var rawValue: String {
            switch self {
            case .modelHost: "modelHost"
            case .unknown(let value): value
            }
        }

        init(from decoder: Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    let kind: Kind
    /// Host name (for `.host`), network host (for `.network`), or service name (for `.cloud`).
    let name: String
    /// Present when the service routes requests onward (for example, to the model's host).
    let forwardsTo: Forwarding?

    init(kind: Kind, name: String, forwardsTo: Forwarding? = nil) {
        self.kind = kind
        self.name = name
        self.forwardsTo = forwardsTo
    }

    /// Composed one-line label for provider rows and model picker section headers:
    /// - `.cloud`: `"Cloud service"` when `name` matches `providerTitle`, else `"Cloud service: <name>"`
    /// - `.host`: `hostLabel` from the active host's `/server/info` name (falling back to `"This server"` / `name`)
    /// - `.network`: `"Your network: <name>"`
    /// - `.unknown`: `"<name>"`
    /// Appends `" · forwards to the model's provider"` when `forwardsTo == .modelHost`.
    func displayLabel(providerTitle: String? = nil, hostLabel: String? = nil) -> String? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = forwardsTo == .modelHost ? " · forwards to the model's provider" : ""
        switch kind {
        case .host:
            let cleanHost = hostLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = cleanHost.flatMap { $0.isEmpty ? nil : $0 } ?? cleanName
            guard !resolved.isEmpty else { return nil }
            return resolved + suffix
        case .network:
            guard !cleanName.isEmpty else { return nil }
            return "Your network: \(cleanName)\(suffix)"
        case .cloud:
            guard !cleanName.isEmpty else { return nil }
            let cleanTitle = providerTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesTitle = cleanTitle.map {
                !$0.isEmpty && $0.caseInsensitiveCompare(cleanName) == .orderedSame
            } ?? false
            let base = matchesTitle ? "Cloud service" : "Cloud service: \(cleanName)"
            return base + suffix
        case .unknown:
            guard !cleanName.isEmpty else { return nil }
            return cleanName + suffix
        }
    }
}

/// Model info returned by `GET /models`.
/// A model a plugin on the server uses beside the chat's own (`GET /models` `sideModels`).
struct SideModel: Decodable, Sendable, Equatable {
    /// `titles` or `suggestions`.
    let use: String
    let provider: String
    let host: String?
    let destination: AISharingConsent.Destination?

    var recipient: AISharingConsent.Recipient? {
        var recipient = AISharingConsent.Recipient.modelProvider(provider, host: host, destination: destination)
        recipient?.isSideModel = true
        return recipient
    }
}

struct ModelInfo: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let name: String
    let provider: String
    let contextWindow: Int
    let thinkingLevels: [ThinkingLevel]?
    let isDefault: Bool
    /// How the server reaches the model: `subscription`, `apiKey`, or `local` for one on the
    /// server's own machine (a loopback endpoint).
    let authKind: String?
    /// Where text sent to this model goes, supplied by the host for picker section headers.
    let destination: ModelDestination?
    /// The host its requests go to, which AI-sharing consent is bound to. Nil from older servers.
    let endpointHost: String?
    /// What the server's person calls the provider ("harbor"). Nil from a server whose provider ids
    /// say enough.
    let providerName: String?
    /// False when the person's short list leaves this model out of the picker; absent from older servers: shown.
    let shown: Bool
    /// Ids this model had before, as a choice saved on this device may still have it; empty from most servers.
    let formerIds: [String]

    init(
        id: String,
        name: String,
        provider: String,
        contextWindow: Int,
        thinkingLevels: [ThinkingLevel]? = nil,
        isDefault: Bool = false,
        authKind: String? = nil,
        destination: ModelDestination? = nil,
        endpointHost: String? = nil,
        providerName: String? = nil,
        shown: Bool = true,
        formerIds: [String] = []
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.contextWindow = contextWindow
        self.thinkingLevels = thinkingLevels
        self.isDefault = isDefault
        self.authKind = authKind
        self.destination = destination
        self.endpointHost = endpointHost
        self.providerName = providerName
        self.shown = shown
        self.formerIds = formerIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        provider = try c.decode(String.self, forKey: .provider)
        contextWindow = try c.decode(Int.self, forKey: .contextWindow)
        if let rawLevels = try c.decodeIfPresent([String].self, forKey: .thinkingLevels) {
            thinkingLevels = rawLevels.compactMap(ThinkingLevel.init(rawValue:))
        } else {
            thinkingLevels = nil
        }
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        authKind = try c.decodeIfPresent(String.self, forKey: .authKind)
        destination = try c.decodeIfPresent(ModelDestination.self, forKey: .destination)
        endpointHost = try c.decodeIfPresent(String.self, forKey: .endpointHost)
        providerName = try c.decodeIfPresent(String.self, forKey: .providerName)
        shown = try c.decodeIfPresent(Bool.self, forKey: .shown) ?? true
        formerIds = try c.decodeIfPresent([String].self, forKey: .formerIds) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, provider, contextWindow, thinkingLevels, isDefault, authKind, destination, endpointHost, providerName, shown, formerIds
    }
}
