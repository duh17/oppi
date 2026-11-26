import CryptoKit
import Foundation

/// A chart with its data read and prepared: what the inline card, the
/// full-screen reader, and export draw. `identity` stands for the spec and
/// every byte it read, so the render pipeline's caches never mix two charts.
struct VegaLiteChartDocument: Sendable {
    let source: String
    let chart: VegaLiteChart
    let identity: String
    /// What a chart with a `filter {param}` prepares again from when one of
    /// those selections changes; nil for every other chart, so only those
    /// keep their file bytes.
    let inputs: Inputs?

    struct Inputs: Sendable {
        let spec: VegaLiteSpec
        let files: [String: Data]
        let named: VegaLiteNamedData
        /// The identity of the chart prepared with nothing selected.
        let baseIdentity: String
    }

    /// The selections among `selections` that decide this chart's rows.
    func filterSelections(_ selections: VegaLiteSelections) -> VegaLiteSelections {
        selections.filter { chart.filterParams.contains($0.key) }
    }

    /// This chart prepared again for `selections`, off the main thread; nil
    /// when it has no `filter {param}` or the preparation fails.
    func refiltered(_ selections: VegaLiteSelections) -> Self? {
        guard let inputs else { return nil }
        let used = filterSelections(selections)
        do throws(VegaLiteFailure) {
            let chart = try VegaLiteChart.prepare(
                inputs.spec, files: inputs.files, named: inputs.named, deadline: VegaLiteDeadline(), selections: used
            )
            let suffix = used.sorted { $0.key < $1.key }.map { "|\($0.key):\($0.value.signature)" }.joined()
            return Self(source: source, chart: chart, identity: inputs.baseIdentity + suffix, inputs: inputs)
        } catch {
            return nil
        }
    }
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
///
/// A prepared outcome is cached with the `FileVersion` of every data file it
/// read, and only when each read named one. A cached chart shows at once;
/// `revalidated` then asks for each file holding its version, so unchanged
/// files answer `304` and a changed one prepares the chart again.
@MainActor
enum VegaLiteChartLoader {
    struct Source {
        let resourceAccess: MarkdownResourceAccess
        let sourceDirectory: String?
        /// The message's named inline data: what a block reads with `"data": {"name": ...}`.
        let namedData: VegaLiteNamedData

        init(resourceAccess: MarkdownResourceAccess, sourceDirectory: String?, namedData: VegaLiteNamedData = VegaLiteNamedData()) {
            self.resourceAccess = resourceAccess
            self.sourceDirectory = sourceDirectory
            self.namedData = namedData
        }

        /// The named data is part of the scope: two messages can draw the same spec from
        /// different fences.
        fileprivate var cacheKey: String {
            let identity = resourceAccess.identity
            let scope = [identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID, sourceDirectory]
            let named = namedData.isEmpty ? "-" : VegaLiteChartLoader.digest(namedData)
            return (scope.map { $0 ?? "-" } + [named]).joined(separator: "|")
        }
    }

    /// A finished outcome and the versions of the data files it was prepared from.
    private final class Entry: @unchecked Sendable {
        let outcome: VegaLiteBlockOutcome
        /// Each `data.url` the spec read, with the version read.
        let files: [String: FileVersion]
        init(_ outcome: VegaLiteBlockOutcome, files: [String: FileVersion]) {
            self.outcome = outcome
            self.files = files
        }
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

    private static func key(code: String, source: Source) -> NSString {
        "\(source.cacheKey)\u{1}\(code)" as NSString
    }

    /// The outcome last prepared for this block from this source, if one is
    /// cached. It may predate an edit of its files: show it, then `revalidated`.
    static func cached(code: String, source: Source) -> VegaLiteBlockOutcome? {
        cache.store.object(forKey: key(code: code, source: source))?.outcome
    }

    /// The block's outcome: the cached one, else read and prepared.
    static func load(code: String, source: Source) async -> VegaLiteBlockOutcome {
        if let hit = cache.store.object(forKey: key(code: code, source: source)) { return hit.outcome }
        return await prepareAndStore(code: code, source: source)
    }

    /// A new outcome for a cached block whose data files changed since it was
    /// prepared. Each file is asked for holding the version read; nil when
    /// every one answers it is unchanged, when a file cannot be reached now (the
    /// chart stays), or when the new bytes draw the same chart. A file the
    /// server says is gone drops the chart for the card that says so.
    static func revalidated(code: String, source: Source) async -> VegaLiteBlockOutcome? {
        let key = key(code: code, source: source)
        guard let entry = cache.store.object(forKey: key), !entry.files.isEmpty else { return nil }
        for (url, held) in entry.files {
            switch await fetch(url, source: source, holding: held) {
            case .success(.notModified):
                continue
            case .success(.modified):
                guard !Task.isCancelled else { return nil }
                let outcome = await prepareAndStore(code: code, source: source)
                if case .chart(let fresh) = outcome, case .chart(let shown) = entry.outcome, fresh.identity == shown.identity {
                    return nil
                }
                if case .fallback(let fallback) = outcome, case .unavailable = fallback.failure { return nil }
                return outcome
            case .failure(let failure) where failure.isGone:
                cache.store.removeObject(forKey: key)
                return await prepareAndStore(code: code, source: source)
            case .failure:
                return nil
            }
        }
        return nil
    }

    /// Why a data file was not read; `isGone` when the server answered that it
    /// is not there (or not readable from here) rather than failing to answer.
    private struct FetchFailure: Error {
        let failure: VegaLiteFailure
        var isGone = false
    }

    private static func prepareAndStore(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let (outcome, files) = await prepare(code: code, source: source)
        guard !Task.isCancelled else { return outcome }
        if case .fallback(let fallback) = outcome, case .unavailable = fallback.failure {
            // A file that could not be read may be there next time.
            return outcome
        }
        // Bytes without a version could change unseen: never cache them.
        guard let files else { return outcome }
        cache.store.setObject(Entry(outcome, files: files), forKey: key(code: code, source: source), cost: cost(outcome))
        return outcome
    }

    private static func cost(_ outcome: VegaLiteBlockOutcome) -> Int {
        guard case .chart(let document) = outcome else { return 1024 }
        return max(1024, document.chart.layers.reduce(0) { $0 + $1.table.count * max($1.table.fields.count, 1) * 24 })
    }

    /// The outcome, and the version of each file it read: nil when a read
    /// named none.
    private static func prepare(code: String, source: Source) async -> (VegaLiteBlockOutcome, [String: FileVersion]?) {
        let parsed: Result<VegaLiteSpec, VegaLiteSpec.Issue> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteSpec.Issue) { return .success(try VegaLiteSpec.parse(code)) } catch { return .failure(error) }
        }.value
        let spec: VegaLiteSpec
        switch parsed {
        case .success(let value):
            spec = value
        case .failure(.invalid(let reason)):
            return (.fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .invalid(reason), source: code)), [:])
        case .failure(.outside(let reason)):
            return (.fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .outside(reason), source: code)), [:])
        }

        var files: [String: Data] = [:]
        var versions: [String: FileVersion]? = [:]
        var total = 0
        for request in VegaLiteChart.dataRequests(spec) {
            switch await fetch(request.url, source: source, holding: nil) {
            case .success(let read):
                let data = read.data ?? Data()
                if let version = read.version { versions?[request.url] = version } else { versions = nil }
                total += data.count
                guard total <= VegaLiteBudget.viewBytes else {
                    return (.fallback(VegaLiteFallback(
                        title: spec.title, failure: .tooLarge("its files add up to more than \(VegaLiteBudget.describeBytes(VegaLiteBudget.viewBytes))"),
                        source: code
                    )), versions)
                }
                files[request.url] = data
            case .failure(let fetchFailure):
                return (.fallback(VegaLiteFallback(title: spec.title, failure: fetchFailure.failure, source: code)), versions)
            }
        }

        let named = source.namedData
        let preparation = Task.detached(priority: .userInitiated) { () -> Result<VegaLiteChartDocument, VegaLiteFailure> in
            let deadline = VegaLiteDeadline(isCancelled: { Task.isCancelled })
            do throws(VegaLiteFailure) {
                let chart = try VegaLiteChart.prepare(spec, files: files, named: named, deadline: deadline)
                let identity = identity(code: code, files: files, named: named)
                let inputs = chart.filterParams.isEmpty
                    ? nil : VegaLiteChartDocument.Inputs(spec: spec, files: files, named: named, baseIdentity: identity)
                return .success(VegaLiteChartDocument(source: code, chart: chart, identity: identity, inputs: inputs))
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
        case .success(let document): return (.chart(document), versions)
        case .failure(let failure): return (.fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code)), versions)
        }
    }

    nonisolated private static func identity(code: String, files: [String: Data], named: VegaLiteNamedData) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(code.utf8))
        for url in files.keys.sorted() {
            hasher.update(data: Data(url.utf8))
            if let data = files[url] { hasher.update(data: data) }
        }
        if !named.isEmpty { hasher.update(data: Data(digest(named).utf8)) }
        return "vega-lite:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A stable key for the message's named data, in name order.
    nonisolated static func digest(_ named: VegaLiteNamedData) -> String {
        var hasher = SHA256()
        for name in named.sources.keys.sorted() {
            guard let source = named.sources[name] else { continue }
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data(source.language.utf8))
            hasher.update(data: Data(source.text.utf8))
        }
        for name in named.duplicates.sorted() { hasher.update(data: Data(name.utf8)) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Named inline data

    /// The named inline data of a message: a ` ```csv id=NAME ` (or `tsv`) fence at the top level
    /// makes its text the data any block in the same message reads with `"data": {"name": "NAME"}`.
    /// A fence still streaming is not data yet, one indented into a list is not read, and a name two
    /// fences share is ambiguous, so neither is read.
    nonisolated static func namedData(in document: String) -> VegaLiteNamedData {
        var data = VegaLiteNamedData()
        let lines = document.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let opener = FenceOpener(line: line) else { continue }
            let bodyStart = index
            while index < lines.count, !opener.closes(lines[index]) { index += 1 }
            guard index < lines.count else { break }
            let body = lines[bodyStart ..< index].joined(separator: "\n")
            index += 1
            guard let name = opener.dataName else { continue }
            data.add(VegaLiteNamedSource(language: opener.language ?? "csv", text: body), name: name)
        }
        return data
    }

    /// An opening code fence of a Markdown document, as the app's parser reads one.
    private struct FenceOpener {
        let character: Character
        let count: Int
        /// The info string's first token, lowercased.
        let language: String?
        /// The `id=NAME` a data fence carries.
        let dataName: String?

        init?(line: String) {
            var rest = Substring(line)
            var indent = 0
            while rest.first == " ", indent < 3 { rest = rest.dropFirst(); indent += 1 }
            guard let character = rest.first, character == "`" || character == "~" else { return nil }
            var count = 0
            while rest.first == character { rest = rest.dropFirst(); count += 1 }
            guard count >= 3 else { return nil }
            let info = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            // A backtick fence's info string cannot hold a backtick (CommonMark).
            guard character == "~" || !info.contains("`") else { return nil }
            self.character = character
            self.count = count
            let tokens = info.split(whereSeparator: \.isWhitespace)
            language = tokens.first.map { $0.lowercased() }
            let id = tokens.dropFirst().first { $0.hasPrefix("id=") }.map { String($0.dropFirst(3)) }
            let isDataFence = language.map { VegaLiteSubset.namedDataFenceLanguages.contains($0) } ?? false
            dataName = isDataFence && id?.isEmpty == false ? id : nil
        }

        /// Whether `line` closes this fence: the same character, at least as many, and nothing else.
        func closes(_ line: String) -> Bool {
            var rest = Substring(line)
            var indent = 0
            while rest.first == " " { rest = rest.dropFirst(); indent += 1; if indent > 3 { return false } }
            var count = 0
            while rest.first == character { rest = rest.dropFirst(); count += 1 }
            guard count >= self.count else { return false }
            return rest.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
        }
    }

    private static func fetch(_ url: String, source: Source, holding held: FileVersion?) async -> Result<FileRead, FetchFailure> {
        let name = VegaLiteTable.fileName(url)
        guard let reference = MarkdownWikiLinkRewriter.resolveFileReference(url, sourceDirectory: source.sourceDirectory) else {
            return .failure(FetchFailure(failure: .outside("reads `\(url)`; data must be a file in the workspace")))
        }
        let access = source.resourceAccess
        do {
            switch reference.kind {
            case .workspaceFile:
                guard let fetch = access.fetchWorkspaceFile, let workspaceID = access.identity.workspaceID else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here")))
                }
                return .success(try await fetch(workspaceID, reference.path, held))
            case .hostFile:
                guard let fetch = access.fetchHostFile else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here")))
                }
                return .success(try await fetch(reference.path, held))
            }
        } catch is CancellationError {
            return .failure(FetchFailure(failure: .unavailable("cancelled")))
        } catch {
            return .failure(FetchFailure(
                failure: .unavailable(VegaLiteReason.fileUnreadable.text(["file": name])),
                isGone: WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error)
            ))
        }
    }
}
