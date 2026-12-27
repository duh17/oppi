import Foundation

/// Token totals from `get_session_stats`.
struct SessionTokenStats: Equatable, Sendable {
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
    let total: Int

    /// Complete prompt volume billed or served from cache.
    var promptInput: Int { input + cacheRead + cacheWrite }

    /// Prompt volume that was not served from cache. Cache writes are uncached work.
    var uncachedInput: Int { input + cacheWrite }

    var cacheHitRate: Double? {
        guard promptInput > 0 else { return nil }
        return Double(cacheRead) / Double(promptInput)
    }
}

struct SessionCacheWasteSnapshot: Equatable, Sendable {
    let missedTokens: Int
    let missedCost: Double
    let missCount: Int
}

struct SessionModelUsageSnapshot: Equatable, Sendable, Identifiable {
    let provider: String?
    let model: String
    let tokens: Int
    let cost: Double

    var id: String { provider.map { "\($0)/\(model)" } ?? model }

    /// Each model once, with all of its use, the most used first.
    static func summed(_ usage: [Self]) -> [Self] {
        Dictionary(usage.map { ($0.id, $0) }, uniquingKeysWith: { one, other in
            Self(provider: one.provider, model: one.model, tokens: one.tokens + other.tokens, cost: one.cost + other.cost)
        }).values.sorted { ($1.tokens, $0.id) < ($0.tokens, $1.id) }
    }
}

struct ContextFileTokenSnapshot: Equatable, Sendable {
    let path: String
    let chars: Int
    let tokens: Int
}

/// One tool the model can reach, with the estimated size of its declaration.
struct ContextToolSnapshot: Equatable, Sendable {
    /// Where the tool comes from. The server decides; clients never infer it from names.
    enum SourceKind: String, Sendable {
        case builtIn = "builtin"
        case piExtension = "extension"
        case mcp
    }

    let name: String
    let tokens: Int
    /// Declared in every request. Otherwise loaded on demand (tool search or code mode).
    let inContext: Bool
    let sourceKind: SourceKind
    /// Extension or MCP server name; empty for built-in tools.
    let sourceName: String
    /// Extension file, when the extension has one.
    let sourcePath: String?
}

/// One section of the session's system prompt, in prompt order. Its text is read on
/// demand (`get_prompt_section`); the stats carry only its size and where it comes from.
struct ContextPromptSectionSnapshot: Equatable, Sendable {
    /// Where the section comes from. The server decides; clients never infer it from keys.
    enum SourceKind: String, Sendable {
        case pi, oppi, plugin, mcp, skills, agents, agent, workspace, extensions, provider
    }

    /// The panel group a provider's reported row belongs to: the panel lists it with the sections
    /// that add that part of the prompt. Nil on every other row, and on a provider row that says
    /// the prompt was rewritten and not reported.
    enum Group: String, Sendable {
        case base, oppi, agents, skills, extensions
    }

    let key: String
    /// Characters of its text. For `extensions`, what extensions' edits added (negative when
    /// they cut). Nil for a `provider` row that says the provider's extension rewrote the prompt
    /// without reporting what it sent: there is no text to size or read.
    let chars: Int?
    var group: Group? = nil
    let sourceKind: SourceKind
    /// The plugin's extension, the Agent, Oppi's text, the provider, a reported section's own
    /// source; empty when the kind says it all.
    let sourceName: String
}

struct SessionContextCompositionSnapshot: Equatable, Sendable {
    let piSystemPromptChars: Int
    let piSystemPromptTokens: Int
    let agentsChars: Int
    let agentsTokens: Int
    let agentsFiles: [ContextFileTokenSnapshot]
    let skillsListingChars: Int
    let skillsListingTokens: Int
    /// Empty when the session's runtime does not report its tools.
    var tools: [ContextToolSnapshot] = []
    /// Free space auto-compaction keeps. Nil when auto-compaction is off or unreported.
    var compactionReserveTokens: Int? = nil
    /// Empty from a server that predates prompt sections.
    var promptSections: [ContextPromptSectionSnapshot] = []
}

struct SessionResourceSnapshot: Equatable, Sendable, Identifiable {
    let name: String
    let description: String?
    let path: String

    var id: String { path.isEmpty ? name : path }
}

struct SessionLoadedResourcesSnapshot: Equatable, Sendable {
    let skills: [SessionResourceSnapshot]
    let extensions: [SessionResourceSnapshot]
}

struct SessionStatsSnapshot: Equatable, Sendable {
    let tokens: SessionTokenStats
    let cost: Double
    let cacheWaste: SessionCacheWasteSnapshot?
    let modelBreakdown: [SessionModelUsageSnapshot]
    let contextComposition: SessionContextCompositionSnapshot?
    let loadedResources: SessionLoadedResourcesSnapshot?
}

extension SessionStatsSnapshot {
    /// Session-row totals when `get_session_stats` has not returned yet.
    static func fallback(from session: Session) -> SessionStatsSnapshot {
        let input = max(session.tokens.input, 0)
        let output = max(session.tokens.output, 0)
        let cacheRead = max(session.tokens.cacheRead ?? 0, 0)
        let cacheWrite = max(session.tokens.cacheWrite ?? 0, 0)
        return SessionStatsSnapshot(
            tokens: SessionTokenStats(
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                total: input + output + cacheRead + cacheWrite
            ),
            cost: max(session.cost, 0),
            cacheWaste: nil,
            modelBreakdown: [],
            contextComposition: nil,
            loadedResources: nil
        )
    }
}
