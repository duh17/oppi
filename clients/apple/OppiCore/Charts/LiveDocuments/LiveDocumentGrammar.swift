import Foundation

/// What a live document may say, by name: the `datasource:` path grammar (a
/// plugin's data source on the document's server), the
/// document's controls and stats, and the limits the app keeps. The server and
/// `oppi render` (`server/src/view-check/`) share it as `protocol/live-documents.json`
/// (`LiveDocumentContractTests` compares); change all three together.
enum LiveDocumentGrammar {
    static let scheme = "datasource:"
    /// `<source>/<dataset>`. A name outside it names no data source, and is never
    /// put into a URL: `datasource:../../host/contents` must not reach another route.
    static let namePattern = "^[a-z][a-z0-9-]{0,31}/[a-z][a-z0-9_-]{0,63}$"
    /// A parameter's name, which is also the control that feeds it.
    static let paramPattern = "^[a-z][a-z0-9_]{0,31}$"
    static let durationPattern = "^([1-9][0-9]{0,5})(mo|m|h|d|w|y)$"
    /// The prefix a control's value travels under: the path's own parameter wins.
    static let defaultPrefix = "default."
    /// The spec key that holds what only Oppi reads. Standard Vega-Lite: other
    /// renderers ignore it.
    static let usermetaKey = "usermeta"
    /// `"usermeta": {"live": true}` on a chart, and `::: {.live}` around an embedded
    /// table or map: the block asks again as its answer ages, wherever it is drawn.
    static let liveKey = "live"
    static let liveClass = "live"
    /// `"usermeta": {"headline": {"url": …, "key": …}}` on a chart: its title is the
    /// value of the row with that `key` in the stats table at `url`.
    static let headlineKey = "headline"
    /// The app never asks one path again sooner, whatever `max-age` says.
    static let refreshFloor: Duration = .seconds(5)
    /// Parameters the app fills from the device for every read, as defaults: the
    /// device's time zone, for a source that buckets by local day.
    static let deviceDefaults = ["tz"]

    static let controlsKey = "controls"
    static let maxControls = 6
    /// The most UTF-8 bytes of front matter the app parses; a longer block is not read.
    static let frontMatterBytes = 4096
    /// Said in place of the controls when their YAML is outside what `LiveDocumentYAML` reads.
    static let controlsOutsideProblem = "controls: written in YAML a live document does not read"
    /// Said for `controls: {…}` on the key's own line.
    static let controlsInlineProblem = "controls: write each control on its own line under it"
    /// Said of the second control of one name.
    static let writtenTwiceProblem = "it is written twice"
    static func keyWrittenTwiceProblem(_ key: String) -> String { "\"\(key)\" is written twice" }
    /// Rows of a `from` source read as a picker's options.
    static let pickOptions = 200
    /// The choice a period control always offers, and the one a range may.
    static let autoPeriod = "auto"
    static let allRange = "all"

    /// `::: {.stats}` around a table draws its rows as stats.
    static let statsClass = "stats"
    /// A stat's columns, in this order: what is measured, its value, a line of detail, a tone.
    static let statColumns = ["key", "value", "detail", "tone"]

    /// Whether all of `text` matches `pattern`. The whole range is compared, since `$`
    /// alone also matches before a line break that ends the text.
    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) == text.startIndex ..< text.endIndex
    }

    static func isDuration(_ text: String) -> Bool { matches(text, durationPattern) }
}

/// One `datasource:` data path as a document writes it, in a chart's `data.url`
/// or an embed: `datasource:metrics/series.csv?range=7d`. A plugin's data source
/// on the document's server answers it (`GET /data-sources/{source}/{file}`).
///
/// Parsing is the grammar check: only a name inside `namePattern`, one of the
/// formats the reader takes, and parameter names inside `paramPattern` make a
/// value, so a request built from one can name nothing but a data source read.
struct LiveDocumentSourcePath: Hashable, Sendable {
    /// What the answer is, by the path's extension.
    enum Format: String, Sendable {
        case csv
        case geojson
        /// A track: an audio embed plays it (`NativeMarkdownAudioView`); no chart,
        /// table or map reads one.
        case audio
    }

    /// What a chart, a table, a map or a picker reads.
    static let dataFormats: Set<Format> = [.csv, .geojson]

    struct Param: Hashable, Sendable {
        let name: String
        let value: String
    }

    /// Why a `datasource:` path is not one, in the words a card shows.
    struct Problem: Error, Equatable {
        let reason: String
    }

    /// `<source>/<dataset>`: `metrics/series`.
    let name: String
    let format: Format
    /// The path's own parameters, as written: they win over a control.
    let params: [Param]

    static func isSource(_ url: String) -> Bool {
        url.trimmingCharacters(in: .whitespaces).hasPrefix(LiveDocumentGrammar.scheme)
    }

    /// Parses `url` for a reader of `formats`: a path of another format is refused in words.
    init(_ url: String, formats: Set<Format> = Self.dataFormats) throws(Problem) {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(LiveDocumentGrammar.scheme) else {
            throw Problem(reason: "`\(url)` is not a data source path")
        }
        var rest = Substring(trimmed.dropFirst(LiveDocumentGrammar.scheme.count))
        // A URL would drop a `#…` part without a word, so a path that has one is refused.
        guard !rest.contains("#") else {
            throw Problem(reason: "`\(trimmed)` has a `#` part; a data source path takes none")
        }
        let query: Substring?
        if let question = rest.firstIndex(of: "?") {
            query = rest[rest.index(after: question)...]
            rest = rest[..<question]
        } else {
            query = nil
        }
        guard let dot = rest.lastIndex(of: "."),
              let format = Format(rawValue: String(rest[rest.index(after: dot)...])) else {
            throw Problem(reason: "`\(trimmed)` must end in .csv for a table, .geojson for a map or .audio for a track")
        }
        guard formats.contains(format) else {
            throw Problem(reason: format == .audio
                ? "`\(trimmed)` is audio; a chart, table or map reads .csv or .geojson"
                : "`\(trimmed)` is not a track; an audio embed reads .audio")
        }
        let name = String(rest[..<dot])
        guard LiveDocumentGrammar.matches(name, LiveDocumentGrammar.namePattern) else {
            throw Problem(reason: "`\(trimmed)` names no data source; write datasource:<source>/<dataset>.\(format.rawValue)")
        }
        var params: [Param] = []
        for pair in (query ?? "").split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            guard LiveDocumentGrammar.matches(key, LiveDocumentGrammar.paramPattern) else {
                throw Problem(reason: "`\(trimmed)` has a parameter `\(key)`; a parameter is a lowercase name")
            }
            let raw = parts.count > 1 ? String(parts[1]) : ""
            // As a URL query reads it: `+` is a space, then percent escapes.
            let value = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
            params.append(Param(name: key, value: value))
        }
        self.name = name
        self.format = format
        self.params = params
    }

    /// The file segment of the route: `series.csv`.
    var file: String {
        "\(name[name.index(after: name.firstIndex(of: "/") ?? name.startIndex)...]).\(format.rawValue)"
    }

    /// The source segment of the route: `metrics`.
    var source: String {
        String(name[..<(name.firstIndex(of: "/") ?? name.endIndex)])
    }

    /// `metrics/series.csv`, for a card's title.
    var displayName: String { "\(name).\(format.rawValue)" }

    /// The read's query: the path's own parameters, then each default the path
    /// does not set itself, under `default.` and in name order, so one read has
    /// one address whatever order a document's controls were drawn in. A
    /// default that is not a parameter name is left out.
    func query(defaults: [String: String]) -> [URLQueryItem] {
        let own = Set(params.map(\.name))
        return params.map { URLQueryItem(name: $0.name, value: $0.value) }
            + defaults.keys.sorted().compactMap { key in
                guard !own.contains(key), LiveDocumentGrammar.matches(key, LiveDocumentGrammar.paramPattern),
                      let value = defaults[key] else { return nil }
                return URLQueryItem(name: LiveDocumentGrammar.defaultPrefix + key, value: value)
            }
    }

    /// The `datasource:` paths a chart spec's `data.url`s name, as written and in
    /// order: what its block would read. Read from the text, so a spec that is
    /// still broken JSON answers too.
    static func written(inSpec code: String) -> [String] {
        guard code.contains(LiveDocumentGrammar.scheme),
              let pattern = try? NSRegularExpression(pattern: #""url"\s*:\s*"(datasource:[^"\\]*)""#) else { return [] }
        let text = code as NSString
        return pattern.matches(in: code, range: NSRange(location: 0, length: text.length)).map {
            text.substring(with: $0.range(at: 1))
        }
    }

    /// Names this read for a cache: the path and everything `query` sends.
    func cacheKey(defaults: [String: String]) -> String {
        "datasource:\(displayName)?" + query(defaults: defaults).map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
    }
}

/// What a document's `datasource:` paths may read, set by whoever shows the
/// document (`LiveDocumentModel`) and carried with its resource identity, so
/// every block, prefetch and export of the document reads alike.
enum LiveDocumentReads: Equatable, Sendable {
    /// Nobody has asked for the document's live data: its source blocks show
    /// "Load live data" and the loader reads none of them.
    case notLoaded
    /// The person loaded it. `defaults` are the document's control values;
    /// `refreshes` is false for a chat reply, whose blocks keep what they
    /// first read unless they are marked live (`asking`).
    case loaded(defaults: [String: String], refreshes: Bool)

    var defaults: [String: String]? {
        if case .loaded(let defaults, _) = self { return defaults }
        return nil
    }

    /// The defaults every source read of the document sends: its control values once
    /// loaded, and the device's time zone unless a control is named `tz`.
    var sourceDefaults: [String: String] {
        var defaults = self.defaults ?? [:]
        for name in LiveDocumentGrammar.deviceDefaults where defaults[name] == nil {
            defaults[name] = TimeZone.current.identifier
        }
        return defaults
    }

    /// Whether a block reading this asks again as its answer ages.
    var refreshes: Bool {
        if case .loaded(_, true) = self { return true }
        return false
    }

    /// These reads for a block marked live (`"usermeta": {"live": true}`, a `.live`
    /// div): once loaded, it asks again whatever the document does.
    func asking(live: Bool) -> Self {
        guard live, case .loaded(let defaults, false) = self else { return self }
        return .loaded(defaults: defaults, refreshes: true)
    }
}
