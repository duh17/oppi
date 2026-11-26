import CryptoKit
import Foundation

/// A chart with its data read and prepared: what the inline card, the
/// full-screen reader, and export draw. `identity` stands for the spec and
/// every byte it read, so the render pipeline's caches never mix two charts.
struct VegaLiteChartDocument: Sendable {
    let source: String
    let chart: VegaLiteChart
    let identity: String
}

/// What a block shows when it does not draw: its title, why, and its spec.
struct VegaLiteFallback: Sendable {
    let title: String?
    let failure: VegaLiteFailure
    let source: String
}

enum VegaLiteBlockOutcome: Sendable {
    case chart(VegaLiteChartDocument)
    case fallback(VegaLiteFallback)
}

/// Reads a ` ```vega-lite ` block's data and prepares its chart, off the main
/// thread and under the client budgets (view grammar §7.7).
///
/// `data.url` resolves like a Markdown file link in the same document: against
/// the document's folder when there is one, else the workspace root; `/`,
/// `~/`, and `file://` paths read the owner host's file. Bytes come from the
/// document's `MarkdownResourceAccess`, so a chart reads exactly what the
/// document's links and images may read. A file over its load cap is never
/// parsed, and preparation stops at the time budget.
@MainActor
enum VegaLiteChartLoader {
    struct Source {
        let resourceAccess: MarkdownResourceAccess
        let sourceDirectory: String?

        fileprivate var cacheKey: String {
            let identity = resourceAccess.identity
            return [identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID, sourceDirectory]
                .map { $0 ?? "-" }.joined(separator: "|")
        }
    }

    private final class Entry: @unchecked Sendable {
        let outcome: VegaLiteBlockOutcome
        init(_ outcome: VegaLiteBlockOutcome) { self.outcome = outcome }
    }

    private final class Cache: @unchecked Sendable {
        let store: NSCache<NSString, Entry> = {
            let cache = NSCache<NSString, Entry>()
            cache.totalCostLimit = 64 * 1024 * 1024
            cache.name = "org.oppi.VegaLiteChartLoader"
            return cache
        }()
    }

    private static let cache = Cache()

    /// A finished outcome for this block from this source, if one is cached.
    static func cached(code: String, source: Source) -> VegaLiteBlockOutcome? {
        cache.store.object(forKey: "\(source.cacheKey)\u{1}\(code)" as NSString)?.outcome
    }

    static func load(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let key = "\(source.cacheKey)\u{1}\(code)" as NSString
        if let hit = cache.store.object(forKey: key) { return hit.outcome }
        let outcome = await prepare(code: code, source: source)
        guard !Task.isCancelled else { return outcome }
        if case .fallback(let fallback) = outcome, case .unavailable = fallback.failure {
            // A file that could not be read may be there next time.
            return outcome
        }
        cache.store.setObject(Entry(outcome), forKey: key, cost: cost(outcome))
        return outcome
    }

    private static func cost(_ outcome: VegaLiteBlockOutcome) -> Int {
        guard case .chart(let document) = outcome else { return 1024 }
        return max(1024, document.chart.layers.reduce(0) { $0 + $1.table.count * max($1.table.fields.count, 1) * 24 })
    }

    private static func prepare(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let parsed: Result<VegaLiteSpec, VegaLiteSpec.Issue> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteSpec.Issue) { return .success(try VegaLiteSpec.parse(code)) } catch { return .failure(error) }
        }.value
        let spec: VegaLiteSpec
        switch parsed {
        case .success(let value):
            spec = value
        case .failure(.invalid(let reason)):
            return .fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .invalid(reason), source: code))
        case .failure(.outside(let reason)):
            return .fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .outside(reason), source: code))
        }

        var files: [String: Data] = [:]
        var total = 0
        for request in VegaLiteChart.dataRequests(spec) {
            switch await fetch(request.url, source: source) {
            case .success(let data):
                total += data.count
                guard total <= VegaLiteBudget.viewBytes else {
                    return .fallback(VegaLiteFallback(
                        title: spec.title, failure: .tooLarge("its files add up to more than \(VegaLiteBudget.describeBytes(VegaLiteBudget.viewBytes))"),
                        source: code
                    ))
                }
                files[request.url] = data
            case .failure(let failure):
                return .fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code))
            }
        }

        let preparation = Task.detached(priority: .userInitiated) { () -> Result<VegaLiteChartDocument, VegaLiteFailure> in
            let deadline = VegaLiteDeadline(isCancelled: { Task.isCancelled })
            do throws(VegaLiteFailure) {
                let chart = try VegaLiteChart.prepare(spec, files: files, deadline: deadline)
                return .success(VegaLiteChartDocument(source: code, chart: chart, identity: identity(code: code, files: files)))
            } catch {
                return .failure(error)
            }
        }
        let result = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        switch result {
        case .success(let document): return .chart(document)
        case .failure(let failure): return .fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code))
        }
    }

    nonisolated private static func identity(code: String, files: [String: Data]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(code.utf8))
        for url in files.keys.sorted() {
            hasher.update(data: Data(url.utf8))
            if let data = files[url] { hasher.update(data: data) }
        }
        return "vega-lite:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fetch(_ url: String, source: Source) async -> Result<Data, VegaLiteFailure> {
        let name = VegaLiteTable.fileName(url)
        guard let reference = MarkdownWikiLinkRewriter.resolveFileReference(url, sourceDirectory: source.sourceDirectory) else {
            return .failure(.outside("reads `\(url)`; data must be a file in the workspace"))
        }
        let access = source.resourceAccess
        do {
            switch reference.kind {
            case .workspaceFile:
                guard let fetch = access.fetchWorkspaceFile, let workspaceID = access.identity.workspaceID else {
                    return .failure(.unavailable("\(name) is not reachable from here"))
                }
                return .success(try await fetch(workspaceID, reference.path))
            case .hostFile:
                guard let fetch = access.fetchHostFile else {
                    return .failure(.unavailable("\(name) is not reachable from here"))
                }
                return .success(try await fetch(reference.path))
            }
        } catch is CancellationError {
            return .failure(.unavailable("cancelled"))
        } catch {
            return .failure(.unavailable("\(name) could not be read"))
        }
    }
}
