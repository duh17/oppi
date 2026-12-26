import Foundation

/// Tokenizing HTML rewriter for hosted `oppi-view://` documents.
///
/// Replaces blanket text search-and-replace with a real HTML scanner that:
/// 1. Skips HTML comments (`<!-- ... -->`), doctypes, and raw-text element bodies
///    (`<style>`, `<textarea>`, `<title>`, non-importmap `<script>`, etc.) so
///    commented-out markup and `</script>` inside JS strings are never misparsed.
/// 2. Rewrites ONLY `<script src>` and `<link href>` attributes pointing at the
///    four allowlisted CDN origins (`unpkg.com`, `cdn.jsdelivr.net`, `esm.sh`,
///    `cdnjs.cloudflare.com`) to `oppi-cdn://<host>/...` when offline.
///    Why: HTML import maps only cover ES module specifiers (`import` / `import()`),
///    never classic `<script src>` or `<link href>` stylesheets/preloads.
/// 3. Has the page ask for its own pictures, media, scripts and styles with `crossorigin` when offline.
/// 4. Extracts all valid JSON `<script type="importmap">` blocks (handling odd
///    attribute whitespace/quoting, `>` in attribute values, multiple maps,
///    `<\/script>` inside JSON strings, scopes, and maps after module scripts),
///    rewrites CDN origins in their `imports`/`scopes`/`integrity` entries when
///    offline, folds them with `hostImports` (earlier page maps win over later
///    ones; page entries win over host defaults), and injects one merged map
///    along with viewport defaults and the load-error notice at head start.
enum SandboxWebHTMLRewriter {
    private struct Attribute {
        let name: String
        let valueRange: Range<String.Index>?
        let value: String
    }

    private struct Edit {
        let range: Range<String.Index>
        let replacement: String
        /// Zero-length insertions sort after non-empty edits at the same `lowerBound`
        /// when applying from back to front so the insertion lands before removed tags.
        let isInsertion: Bool
    }

    private static let rawTextElements: Set<String> = [
        "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript",
    ]

    /// Whether the tag loads a file beside the page that the page may want to look into: a picture's pixels, a style's
    /// rules, the words of a script's error. The page has an origin nothing shares, so it must ask for them that way.
    private static func asksForOwnFile(_ tagName: String, _ attributes: [Attribute]) -> Bool {
        func value(_ name: String) -> String? {
            attributes.first { $0.name == name }?.value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard value("crossorigin") == nil else { return false }
        let address: String? = switch tagName {
        case "img", "video", "audio", "script": value("src")
        case "link" where value("rel")?.lowercased() == "stylesheet": value("href")
        default: nil
        }
        guard let address, !address.isEmpty, !address.hasPrefix("//") else { return false }
        return !address.prefix { $0 != "/" && $0 != "?" && $0 != "#" }.contains(":")
    }

    static func hostedPage(
        _ html: String,
        viewHost: String,
        hostImports: [String: String],
        allowInternet: Bool = false
    ) -> String {
        var edits: [Edit] = []
        var parsedMaps: [[String: Any]] = []
        var hasViewportMeta = false
        var firstHeadEnd: String.Index?
        var firstHTMLEnd: String.Index?
        var leadingDoctypeEnd: String.Index?
        var seenNonWhitespaceBeforeDoctype = false

        var cursor = html.startIndex
        let end = html.endIndex

        while cursor < end {
            guard let lt = html[cursor...].firstIndex(of: "<") else {
                break
            }
            if !seenNonWhitespaceBeforeDoctype {
                let prefix = html[cursor..<lt]
                if !prefix.allSatisfy(Self.isASCIIWhitespace) {
                    seenNonWhitespaceBeforeDoctype = true
                }
            }

            let afterLT = html.index(after: lt)
            guard afterLT < end else { break }

            // HTML comment: <!-- ... -->, plus HTML-spec short forms <!--> and <!--->
            if html[afterLT...].hasPrefix("!--") {
                let commentBodyStart = html.index(afterLT, offsetBy: 3)
                if html[commentBodyStart...].hasPrefix(">") {
                    cursor = html.index(after: commentBodyStart)
                } else if html[commentBodyStart...].hasPrefix("->") {
                    cursor = html.index(commentBodyStart, offsetBy: 2)
                } else if let close = html[commentBodyStart...].range(of: "-->") {
                    cursor = close.upperBound
                } else {
                    break
                }
                continue
            }

            // Doctype, CDATA, or declaration: <! ... >
            let firstChar = html[afterLT]
            if firstChar == "!" {
                if let gt = html[afterLT...].firstIndex(of: ">") {
                    let next = html.index(after: gt)
                    if !seenNonWhitespaceBeforeDoctype,
                       leadingDoctypeEnd == nil,
                       html[afterLT..<gt].dropFirst().prefix(7).lowercased() == "doctype" {
                        leadingDoctypeEnd = next
                        seenNonWhitespaceBeforeDoctype = true
                    }
                    cursor = next
                } else {
                    break
                }
                continue
            }

            // Processing instruction: <? ... >
            if firstChar == "?" {
                if let gt = html[afterLT...].firstIndex(of: ">") {
                    cursor = html.index(after: gt)
                } else {
                    break
                }
                continue
            }

            // Closing tag: </ ... >
            if firstChar == "/" {
                if let gt = html[afterLT...].firstIndex(of: ">") {
                    cursor = html.index(after: gt)
                } else {
                    break
                }
                continue
            }

            // Opening tag name must start with an ASCII letter.
            guard isASCIILetter(firstChar) else {
                cursor = afterLT
                continue
            }
            seenNonWhitespaceBeforeDoctype = true

            var nameEnd = afterLT
            while nameEnd < end, isTagNameChar(html[nameEnd]) {
                nameEnd = html.index(after: nameEnd)
            }
            let tagName = html[afterLT..<nameEnd].lowercased()

            let (attributes, tagEnd) = parseAttributes(in: html, from: nameEnd)
            guard let tagEnd else { break }
            let afterOpenTag = html.index(after: tagEnd)

            if !allowInternet, asksForOwnFile(tagName, attributes) {
                edits.append(Edit(range: nameEnd..<nameEnd, replacement: #" crossorigin="anonymous""#, isInsertion: true))
            }

            switch tagName {
            case "head":
                if firstHeadEnd == nil {
                    firstHeadEnd = afterOpenTag
                }
                cursor = afterOpenTag

            case "html":
                if firstHTMLEnd == nil {
                    firstHTMLEnd = afterOpenTag
                }
                cursor = afterOpenTag

            case "meta":
                if let nameAttr = attributes.first(where: { $0.name == "name" }),
                   nameAttr.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "viewport" {
                    hasViewportMeta = true
                }
                cursor = afterOpenTag

            case "link":
                if !allowInternet {
                    // Rewrite only `<link href>` for the four allowlisted CDN origins;
                    // import maps do not apply to stylesheets, preloads, or icons.
                    let relValue = attributes.first(where: { $0.name == "rel" })?
                        .value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    let isPreconnect = relValue == "preconnect" || relValue == "dns-prefetch"
                    if !isPreconnect,
                       let href = attributes.first(where: { $0.name == "href" }),
                       let valueRange = href.valueRange {
                        let rewritten = SandboxWebCDN.rewriteCDNOriginPrefix(href.value)
                        if rewritten != href.value {
                            edits.append(Edit(range: valueRange, replacement: rewritten, isInsertion: false))
                        }
                    }
                }
                cursor = afterOpenTag

            case "script":
                let closeRange = findClosingRawTextTag(named: "script", in: html, from: afterOpenTag)
                let bodyEnd = closeRange?.lowerBound ?? end
                let scriptEnd = closeRange?.upperBound ?? end

                let srcAttr = attributes.first(where: { $0.name == "src" })
                let typeValue = attributes.first(where: { $0.name == "type" })?
                    .value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                if typeValue == "importmap", srcAttr == nil {
                    let body = html[afterOpenTag..<bodyEnd]
                    if let map = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
                        parsedMaps.append(map)
                        edits.append(Edit(range: lt..<scriptEnd, replacement: "", isInsertion: false))
                    }
                } else if !allowInternet, let srcAttr, let valueRange = srcAttr.valueRange {
                    // Rewrite only `<script src>` for the four allowlisted CDN origins;
                    // import maps do not govern `<script src>` element URLs.
                    let rewritten = SandboxWebCDN.rewriteCDNOriginPrefix(srcAttr.value)
                    if rewritten != srcAttr.value {
                        edits.append(Edit(range: valueRange, replacement: rewritten, isInsertion: false))
                    }
                }
                cursor = scriptEnd

            default:
                if rawTextElements.contains(tagName) {
                    if let closeRange = findClosingRawTextTag(named: tagName, in: html, from: afterOpenTag) {
                        cursor = closeRange.upperBound
                    } else {
                        cursor = end
                    }
                } else {
                    cursor = afterOpenTag
                }
            }
        }

        let mergedMapJSON = buildMergedImportMapJSON(
            hostImports: hostImports,
            pageMaps: parsedMaps,
            allowInternet: allowInternet
        )

        var headContent = ""
        if !hasViewportMeta {
            headContent += #"<meta name="viewport" content="width=device-width, initial-scale=1">"#
        }
        headContent += "<style>\(SandboxWebHost.hostedPageDefaults)</style>"
        // Escape `</` (`<\/`) and HTML comment openers (`<` + `!--`) so no JSON string
        // can close the script tag or enter script-data-escaped state prematurely.
        let safeMapJSON = mergedMapJSON
            .replacingOccurrences(of: "</", with: #"<\/"#)
            .replacingOccurrences(of: "<!--", with: #"\u003c\u0021--"#)
        headContent += #"<script type="importmap">"# + safeMapJSON + "</script>"
        if !allowInternet {
            headContent += "<script>\(SandboxWebHost.loadErrorNoticeScript)</script>"
        }

        let insertIndex: String.Index
        let wrappedHead: String
        if let firstHeadEnd {
            insertIndex = firstHeadEnd
            wrappedHead = headContent
        } else if let firstHTMLEnd {
            insertIndex = firstHTMLEnd
            wrappedHead = "<head>\(headContent)</head>"
        } else if let leadingDoctypeEnd {
            insertIndex = leadingDoctypeEnd
            wrappedHead = headContent
        } else {
            insertIndex = html.startIndex
            wrappedHead = headContent
        }
        edits.append(Edit(range: insertIndex..<insertIndex, replacement: wrappedHead, isInsertion: true))

        // Apply from back to front. At the same lowerBound, apply non-insertions first
        // (so a removed tag right after `<head>` is deleted before inserting headContent).
        edits.sort { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound > rhs.range.lowerBound
            }
            return !lhs.isInsertion && rhs.isInsertion
        }

        var result = html
        for edit in edits {
            result.replaceSubrange(edit.range, with: edit.replacement)
        }
        return result
    }

    private static func buildMergedImportMapJSON(
        hostImports: [String: String],
        pageMaps: [[String: Any]],
        allowInternet: Bool
    ) -> String {
        var imports = hostImports
        var scopes: [String: [String: String]] = [:]
        var integrity: [String: String] = [:]

        func rewriteValue(_ value: String) -> String {
            allowInternet ? value : SandboxWebCDN.rewriteCDNOriginPrefix(value)
        }

        // Apply in reverse order so earlier page maps win over later ones,
        // and all page entries win over host defaults. Merge entry by entry so
        // one non-string value never drops the rest of the map.
        for map in pageMaps.reversed() {
            if let pageImports = map["imports"] as? [String: Any] {
                for (specifier, rawTarget) in pageImports {
                    guard let target = rawTarget as? String else { continue }
                    imports[rewriteValue(specifier)] = rewriteValue(target)
                }
            }
            if let pageScopes = map["scopes"] as? [String: Any] {
                for (scopePrefix, rawEntries) in pageScopes {
                    guard let entries = rawEntries as? [String: Any] else { continue }
                    let rewrittenPrefix = rewriteValue(scopePrefix)
                    var mergedScope = scopes[rewrittenPrefix] ?? [:]
                    for (specifier, rawTarget) in entries {
                        guard let target = rawTarget as? String else { continue }
                        mergedScope[rewriteValue(specifier)] = rewriteValue(target)
                    }
                    if !mergedScope.isEmpty {
                        scopes[rewrittenPrefix] = mergedScope
                    }
                }
            }
            if let pageIntegrity = map["integrity"] as? [String: Any] {
                for (urlKey, rawHash) in pageIntegrity {
                    guard let hash = rawHash as? String else { continue }
                    integrity[rewriteValue(urlKey)] = hash
                }
            }
        }

        var merged: [String: Any] = ["imports": imports]
        if !scopes.isEmpty { merged["scopes"] = scopes }
        if !integrity.isEmpty { merged["integrity"] = integrity }

        return (try? JSONSerialization.data(
            withJSONObject: merged,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )).map { String(decoding: $0, as: UTF8.self) } ?? #"{"imports":{}}"#
    }

    /// Parses HTML tag attributes starting after the tag name until the closing `>`.
    private static func parseAttributes(
        in html: String,
        from start: String.Index
    ) -> ([Attribute], String.Index?) {
        var attributes: [Attribute] = []
        var i = start
        let end = html.endIndex

        while i < end {
            while i < end, isASCIIWhitespace(html[i]) {
                i = html.index(after: i)
            }
            guard i < end else { return (attributes, nil) }

            let ch = html[i]
            if ch == ">" {
                return (attributes, i)
            }
            if ch == "/" {
                i = html.index(after: i)
                continue
            }

            let nameStart = i
            while i < end, !isASCIIWhitespace(html[i]), html[i] != "=", html[i] != ">", html[i] != "/" {
                i = html.index(after: i)
            }
            let attrName = html[nameStart..<i].lowercased()

            while i < end, isASCIIWhitespace(html[i]) {
                i = html.index(after: i)
            }

            if i < end, html[i] == "=" {
                i = html.index(after: i)
                while i < end, isASCIIWhitespace(html[i]) {
                    i = html.index(after: i)
                }
                guard i < end else { return (attributes, nil) }

                let quote = html[i]
                if quote == "\"" || quote == "'" {
                    let valueStart = html.index(after: i)
                    if let closeQuote = html[valueStart...].firstIndex(of: quote) {
                        let range = valueStart..<closeQuote
                        attributes.append(Attribute(name: attrName, valueRange: range, value: String(html[range])))
                        i = html.index(after: closeQuote)
                    } else {
                        let range = valueStart..<end
                        attributes.append(Attribute(name: attrName, valueRange: range, value: String(html[range])))
                        return (attributes, nil)
                    }
                } else {
                    let valueStart = i
                    while i < end, !isASCIIWhitespace(html[i]), html[i] != ">" {
                        i = html.index(after: i)
                    }
                    let range = valueStart..<i
                    attributes.append(Attribute(name: attrName, valueRange: range, value: String(html[range])))
                }
            } else if !attrName.isEmpty {
                attributes.append(Attribute(name: attrName, valueRange: nil, value: ""))
            }
        }
        return (attributes, nil)
    }

    /// Finds the closing `</tagName ...>` tag for a raw-text element (`script`, `style`, etc.).
    private static func findClosingRawTextTag(
        named tagName: String,
        in html: String,
        from start: String.Index
    ) -> Range<String.Index>? {
        let needle = "</\(tagName)"
        var search = start
        let end = html.endIndex

        while search < end {
            guard let candidate = html.range(of: needle, options: [.caseInsensitive], range: search..<end) else {
                return nil
            }
            let afterName = candidate.upperBound
            if afterName < end {
                let nextChar = html[afterName]
                if nextChar == ">" {
                    return candidate.lowerBound..<html.index(after: afterName)
                }
                if isASCIIWhitespace(nextChar) || nextChar == "/" {
                    if let gt = html[afterName...].firstIndex(of: ">") {
                        return candidate.lowerBound..<html.index(after: gt)
                    }
                    return nil
                }
            }
            search = candidate.upperBound
        }
        return nil
    }

    private static func isASCIIWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{0C}"
    }

    private static func isASCIILetter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar >= "A" && scalar <= "Z") || (scalar >= "a" && scalar <= "z")
    }

    private static func isTagNameChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar >= "A" && scalar <= "Z")
            || (scalar >= "a" && scalar <= "z")
            || (scalar >= "0" && scalar <= "9")
            || scalar == "-" || scalar == ":"
    }
}
