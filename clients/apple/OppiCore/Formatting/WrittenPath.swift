import Foundation

/// A path as an agent or a person writes one in a code span: `src/app.ts`,
/// `docs/`, `/full/path/plan.md:12`, `~/x.md`, `plan.md`.
///
/// By form alone, exactly as Pi Roam's page reads it (`pathOf` in its
/// `transcript/answer-mentions.ts`), so nothing is asked while a message is
/// drawn and both show the same spans as paths. `protocol/path-mentions.json`
/// holds both to one table of cases. `origin/main`, `@scope/name`, a word, a
/// lone `/`, an address and code stay code.
struct WrittenPath: Equatable, Sendable {
    /// As written, without its line and without a `file://` before it.
    let path: String
    let lineAnchor: SourceLineAnchor?

    private static let longest = 4_096

    init?(_ written: String) {
        guard !written.isEmpty, written.utf8.count <= Self.longest * 4 else { return nil }
        var scalars = Array(written.unicodeScalars)
        guard written.utf16.count <= Self.longest, scalars.allSatisfy(Self.mayStandInPath) else { return nil }

        let line = Self.trailingLine(in: scalars)
        scalars.removeLast(line.length)
        lineAnchor = line.anchor
        let isAddress = written.hasPrefix("file://")
        if isAddress {
            var text = String.UnicodeScalarView()
            text.append(contentsOf: scalars)
            guard let named = Self.path(ofFileAddress: String(text)) else { return nil }
            scalars = Array(named.unicodeScalars)
        } else if !Self.startsWithDrive(scalars), Self.startsWithScheme(scalars) {
            return nil
        }
        guard Self.isPath(scalars, isAddress: isAddress) else { return nil }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars)
        path = String(text)
    }

    /// `path` without the `:12`, `:12:3` or `:12-20` at its end, and the lines those name.
    static func splittingLine(_ path: String) -> (path: String, anchor: SourceLineAnchor?) {
        var scalars = Array(path.unicodeScalars)
        let line = trailingLine(in: scalars)
        guard line.length > 0, line.length < scalars.count, scalars[scalars.count - line.length] == ":" else { return (path, nil) }
        scalars.removeLast(line.length)
        return (String(String.UnicodeScalarView(scalars)), line.anchor)
    }

    // MARK: - Form

    private static func isPath(_ bare: [Unicode.Scalar], isAddress: Bool) -> Bool {
        guard let first = bare.first else { return false }
        let second = bare.count > 1 ? bare[1] : nil
        if first == "~" { return second == nil || second == "/" || second == "\\" }
        // `//` and `\\` start a network share.
        if isSeparator(first), second == first { return false }
        if first == "/" || startsWithDrive(bare) {
            // A lone `/` or `C:\` names nothing in prose.
            return isAddress || (bare.firstIndex(where: isSeparator).map { $0 + 1 < bare.count } ?? false)
        }
        // A `\` first is an escape in code (`\n`), an `@` first names a package.
        if first == "\\" || first == "@" { return false }
        guard let separator = bare.lastIndex(where: isSeparator) else { return isFileName(bare[...]) }
        guard bare.contains(where: isLetterOrNumber) else { return false }
        return separator == bare.count - 1 || isFileName(bare[(separator + 1)...])
    }

    /// A name with an extension that starts with a letter (`deploy.md`,
    /// `.env.local`), or a dotfile's (`.gitignore`).
    private static func isFileName(_ name: ArraySlice<Unicode.Scalar>) -> Bool {
        let stem = name.first == "." ? name.dropFirst() : name
        guard let start = stem.first, isNameScalar(start), stem.allSatisfy({ isNameScalar($0) || $0 == "." }) else { return false }
        if name.first == "." { return true }
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return false }
        let ending = name[(dot + 1)...]
        guard let letter = ending.first, isLetter(letter) else { return false }
        return ending.count <= 10 && ending.allSatisfy(isLetterOrNumber)
    }

    /// `:12`, `:12:3`, `:12-20`, `#L12` or `#L12-L20` at the end: how long it is,
    /// and the lines it names, when there are such.
    private static func trailingLine(in scalars: [Unicode.Scalar]) -> (length: Int, anchor: SourceLineAnchor?) {
        func digits(before end: Int) -> Int {
            var start = end
            while start > 0, isDigit(scalars[start - 1]) { start -= 1 }
            return start
        }
        func number(_ range: Range<Int>) -> Int? {
            Int(String(String.UnicodeScalarView(scalars[range])))
        }
        func found(from start: Int, _ first: Range<Int>, _ last: Range<Int>) -> (Int, SourceLineAnchor?) {
            guard let from = number(first), let to = number(last) else { return (scalars.count - start, nil) }
            return (scalars.count - start, SourceLineAnchor(startLine: from, endLine: to))
        }
        let end = scalars.count
        let last = digits(before: end)
        guard last > 0, last < end else { return (0, nil) }
        var mark = last - 1
        let isMarked = scalars[mark] == "L"
        if isMarked { mark -= 1 }
        guard mark >= 0 else { return (0, nil) }
        if scalars[mark] == "-" || (scalars[mark] == ":" && !isMarked) {
            let first = digits(before: mark)
            if first < mark, first > 0 {
                if scalars[first - 1] == ":", !isMarked {
                    // `:12:3` is a line and its column, `:12-20` a range.
                    return found(from: first - 1, first ..< mark, scalars[mark] == "-" ? last ..< end : first ..< mark)
                }
                if scalars[mark] == "-", first > 1, scalars[first - 1] == "L", scalars[first - 2] == "#" {
                    return found(from: first - 2, first ..< mark, last ..< end)
                }
            }
        }
        guard scalars[mark] == (isMarked ? "#" : ":") else { return (0, nil) }
        return found(from: mark, last ..< end, last ..< end)
    }

    private static func path(ofFileAddress address: String) -> String? {
        let rest = address.dropFirst("file://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let host = rest[..<slash].lowercased()
        guard host.isEmpty || host == "localhost",
              let path = String(rest[slash...]).removingPercentEncoding else { return nil }
        // `file:///C:/Users` is `C:/Users`.
        return startsWithDrive(Array(path.unicodeScalars.dropFirst().prefix(3))) ? String(path.dropFirst()) : path
    }

    private static func startsWithDrive(_ scalars: [Unicode.Scalar]) -> Bool {
        scalars.count > 2 && isASCIILetter(scalars[0]) && scalars[1] == ":" && isSeparator(scalars[2])
    }

    /// `https:`, `mailto:`: an address.
    private static func startsWithScheme(_ scalars: [Unicode.Scalar]) -> Bool {
        guard let first = scalars.first, isASCIILetter(first), let colon = scalars.firstIndex(of: ":") else { return false }
        return scalars[..<colon].allSatisfy { isASCIILetter($0) || isDigit($0) || $0 == "+" || $0 == "." || $0 == "-" }
    }

    // MARK: - Characters

    /// Not a blank, a quote, a bracket, a glob or a pipe: those are code's.
    private static func mayStandInPath(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case " ", "\t" ... "\r", "\"", "'", "`", "<", ">", "(", ")", "[", "]", "{", "}", "*", "?", "|", "$", ";", "\u{FEFF}": false
        default: scalar.isASCII || scalar == "\u{85}" || !scalar.properties.isWhitespace
        }
    }

    private static func isSeparator(_ scalar: Unicode.Scalar) -> Bool { scalar == "/" || scalar == "\\" }
    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0" ... "9").contains(scalar) }
    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a" ... "z").contains(scalar) || ("A" ... "Z").contains(scalar)
    }
    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "-" || isLetterOrNumber(scalar)
    }
    private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        if isDigit(scalar) || isLetter(scalar) { return true }
        guard !scalar.isASCII else { return false }
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return isASCIILetter(scalar) }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }
}

/// The code spans of a message as written, to say which folders it names near a path: an agent names a folder once, then
/// its files by name alone (`/tmp/shots/`, then `a.png`). As Pi Roam's page finds them (`foldersNear` in its
/// `transcript/answer-mentions.ts`).
struct NearFolders {
    /// The most folders one path is tried in.
    static let limit = 3

    /// Each code span on one line, in order, with where it starts.
    let spans: [(code: String, start: Int)]
    private let folders: [(folder: String, code: String, start: Int)]
    /// Where each code span is first.
    private let starts: [String: Int]

    init(in text: String) {
        let units = Array(text.utf16)
        let (tick, newline) = (UInt16(UInt8(ascii: "`")), UInt16(UInt8(ascii: "\n")))
        var spans: [(code: String, start: Int)] = []
        var at = 0
        while let open = units[at...].firstIndex(of: tick) {
            let start = open + 1
            let end = units[start...].firstIndex { $0 == tick || $0 == newline }
            guard let end, end > start, units[end] == tick else {
                at = start
                continue
            }
            spans.append((String(decoding: units[start ..< end], as: UTF16.self), open))
            at = end + 1
        }
        self.spans = spans
        starts = Dictionary(spans.map { ($0.code, $0.start) }) { first, _ in first }
        folders = spans.compactMap { code, start in
            guard let path = WrittenPath(code)?.path, let last = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return nil }
            return (String(path[...last]), code, start)
        }
    }

    /// The folders named near code span `code`, nearest first.
    func folders(near code: String) -> [String] {
        let at = starts[code] ?? -1
        var after = folders.firstIndex { $0.start >= at } ?? folders.count
        var before = after - 1
        var near: [String] = []
        while near.count < Self.limit, before >= 0 || after < folders.count {
            // Of two as near, the one before it.
            let takesBefore = before >= 0
                && (after == folders.count || at - folders[before].start <= folders[after].start - at)
            let other = folders[takesBefore ? before : after]
            if takesBefore { before -= 1 } else { after += 1 }
            if other.code != code, !near.contains(other.folder) { near.append(other.folder) }
        }
        return near
    }
}

/// How a path in a code span is drawn (`NamedPaths`): only what the server found is a link.
enum PathLook: String, Sendable {
    /// Plain code: nothing is there, or nobody knows yet.
    case plain
    /// Found after its row was laid out: a link, without the icon that would move the words after it.
    case link
    case file
    case directory

    var hasIcon: Bool { self == .file || self == .directory }
    var opens: Bool { self != .plain }
}
