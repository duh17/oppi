import Foundation

struct SessionModelSummary: Identifiable, Equatable, Sendable {
    let rawModel: String
    let provider: String
    let label: String
    /// What the server's person calls the provider ("omlx"): the fallback letter when it has no logo.
    let providerName: String?

    var id: String { rawModel }
}

enum SessionModelSummaryBuilder {
    static func summaries(
        primaryModel: String?,
        descendantModels: [String] = [],
        catalogModels: [ModelInfo] = []
    ) -> [SessionModelSummary] {
        let catalogNames = displayNamesByID(from: catalogModels)
        let candidates = [primaryModel] + descendantModels.map(Optional.some)
        var seen: Set<String> = []
        var result: [SessionModelSummary] = []

        for candidate in candidates {
            guard let normalized = normalize(candidate), seen.insert(normalized).inserted else {
                continue
            }

            let resolved = ModelCatalogLookup.model(matching: normalized, in: catalogModels)
            let displayID = resolved.map(ModelCatalogLookup.fullID) ?? normalized
            result.append(
                SessionModelSummary(
                    rawModel: normalized,
                    provider: resolved?.provider ?? provider(from: normalized),
                    label: displayLabel(for: displayID, catalogNames: catalogNames),
                    providerName: resolved?.providerName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                )
            )
        }

        return result
    }

    static func displayLabel(for rawModel: String, catalogModels: [ModelInfo] = []) -> String {
        displayLabel(for: rawModel, catalogNames: displayNamesByID(from: catalogModels))
    }

    /// Short list label for any model id.
    /// Prefers the catalog `name` when it is a real display string; otherwise the
    /// last `/` segment so HuggingFace-style `provider/org/model` ids do not keep
    /// the org prefix.
    static func displayLabel(for rawModel: String, catalogNames: [String: String]) -> String {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }

        if let name = catalogNames[trimmed], isShortDisplayName(name) {
            return name
        }

        return SessionFormatting.shortModelName(trimmed) ?? trimmed
    }

    private static func normalize(_ rawModel: String?) -> String? {
        guard let rawModel else { return nil }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func provider(from rawModel: String) -> String {
        guard let slashIndex = rawModel.firstIndex(of: "/"), slashIndex != rawModel.startIndex else {
            return ""
        }
        return String(rawModel[rawModel.startIndex..<slashIndex])
    }

    private static func displayNamesByID(from models: [ModelInfo]) -> [String: String] {
        var map: [String: String] = [:]
        for model in models {
            let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isShortDisplayName(name) else { continue }
            map[model.id] = name
            if !model.provider.isEmpty, !model.id.hasPrefix("\(model.provider)/") {
                map["\(model.provider)/\(model.id)"] = name
            }
        }
        return map
    }

    private static func isShortDisplayName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("/")
    }
}

struct SessionWorktreeIndicatorPresentation: Equatable, Sendable {
    let worktreeId: String
    let accessibilityLabel: String

    init?(session: Session) {
        guard let worktreeId = Self.normalizedWorktreeId(session.worktreeId) else { return nil }
        self.worktreeId = worktreeId
        accessibilityLabel = "Worktree session"
    }

    private static func normalizedWorktreeId(_ rawWorktreeId: String?) -> String? {
        guard let rawWorktreeId else { return nil }
        let trimmed = rawWorktreeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != WorkspaceWorktree.mainId else { return nil }
        return trimmed
    }
}

enum SessionRowMetricsFormatting {
    /// `approximate`: a session in a shared checkout, whose count is its
    /// edit and write calls' record, not Git's.
    static func filesTouchedAccessibilityLabel(_ filesChanged: Int, approximate: Bool = false) -> String {
        if approximate {
            return filesChanged == 1
                ? String(localized: "Approximately 1 file touched")
                : String(localized: "Approximately \(filesChanged) files touched")
        }
        return filesChanged == 1 ? String(localized: "1 file touched") : String(localized: "\(filesChanged) files touched")
    }

    static func compactionAccessibilityLabel(_ compactionCount: Int) -> String {
        compactionCount == 1 ? "1 compaction" : "\(compactionCount) compactions"
    }
}

/// Immutable row inputs shared by workspace session surfaces.
///
/// Platform rows own visual layout. This type keeps the presentation data
/// that feeds them consistent across home, workspace detail, and stopped
/// history without making the row read observable stores directly.
struct SessionRowPresentation: Equatable, Sendable {
    let session: Session
    let pendingAskCount: Int
    let attentionText: String?
    let workspaceContext: String?
    let modelSummaries: [SessionModelSummary]
    /// When this device last saw the session; nil if never.
    let seenAt: Date?
    let searchSnippet: AttributedString?

    var statusKind: SessionStatusKind {
        SessionStatusKind.resolve(session: session, pendingAskCount: pendingAskCount, seenAt: seenAt)
    }

    var visibleModelSummaries: [SessionModelSummary] {
        if !modelSummaries.isEmpty {
            return modelSummaries
        }
        return SessionModelSummaryBuilder.summaries(primaryModel: session.model)
    }
}

enum SessionRowPresentationBuilder {
    static func make(
        session: Session,
        pendingAskCount: Int = 0,
        pendingAsk: AskRequest? = nil,
        workspaceContext: String? = nil,
        seenAt: Date? = nil,
        searchSnippet: AttributedString? = nil,
        catalogModels: [ModelInfo] = []
    ) -> SessionRowPresentation {
        let status = SessionStatusKind.resolve(session: session, pendingAskCount: pendingAskCount, seenAt: seenAt)
        // A server that marks its sessions says why one failed; what it waits for is its mark.
        let attention = if let standing = session.standing {
            status == .error ? standing.reason : nil
        } else {
            attentionText(for: pendingAsk) ?? attentionText(forPendingAskCount: pendingAskCount, status: status)
        }
        return SessionRowPresentation(
            session: session,
            pendingAskCount: pendingAskCount,
            attentionText: attention,
            workspaceContext: normalizedWorkspaceContext(workspaceContext),
            modelSummaries: modelSummaries(for: session, catalogModels: catalogModels),
            seenAt: seenAt,
            searchSnippet: searchSnippet
        )
    }

    static func attentionCounts(
        sessionId: String,
        pendingAskCountForSession: (String) -> Int
    ) -> SessionListAttentionCounts {
        SessionListAttentionCounts(askCount: pendingAskCountForSession(sessionId))
    }

    static func attentionText(for pendingAsk: AskRequest?) -> String? {
        guard let question = pendingAsk?.questions.first?.question else { return nil }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let truncated = trimmed.count > 40 ? String(trimmed.prefix(40)) + "..." : trimmed
        return "question: \(truncated)"
    }

    /// What a waiting session's row says under its name: the same kind of wait its status
    /// badge names, so an approval never reads as a question.
    static func attentionText(forPendingAskCount pendingAskCount: Int, status: SessionStatusKind) -> String? {
        guard pendingAskCount > 0 else { return nil }
        switch status {
        case .needsApproval: return "approval pending"
        case .signIn: return "sign-in pending"
        default: return "question pending"
        }
    }

    static func modelSummaries(
        for session: Session,
        catalogModels: [ModelInfo] = []
    ) -> [SessionModelSummary] {
        SessionModelSummaryBuilder.summaries(
            primaryModel: session.model,
            descendantModels: [],
            catalogModels: catalogModels
        )
    }

    static func normalizedWorkspaceContext(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    static func allSessionsWorkspaceContext(
        for session: Session,
        workspaceName: String? = nil
    ) -> String? {
        normalizedWorkspaceContext(session.workspaceName ?? workspaceName)
    }
}
