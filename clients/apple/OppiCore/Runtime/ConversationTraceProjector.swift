import Foundation

/// Projects committed conversation entries into the `TraceEvent`s the server's mobile trace
/// route returns for the same entries (`view=full` with presentation segments), so the
/// timeline renders them through its existing committed-history path.
///
/// A port of the per-entry rules of `server/src/durable-history.ts` `projectEntries`,
/// `server/src/trace.ts` `buildSessionContext`, and `session-trace-service.ts`
/// `withMobileRenderSegments`. The server already decided what needs server state: tool
/// presentation, cards, and hidden entries. Entries go in id order, the full trace's order,
/// where a compaction sits after the entries it kept.
enum ConversationTraceProjector {
    static func traceEvents(from entries: [ConversationEntryView]) -> [TraceEvent] {
        let shown = shownEntries(entries)
        return traceEvents(shown: shown, results: toolResults(in: shown))
    }

    /// Entries that render, in id order.
    static func shownEntries(_ entries: some Sequence<ConversationEntryView>) -> [ConversationEntryView] {
        entries.filter { $0.hidden != true }.sorted { $0.id < $1.id }
    }

    /// A call's output presentation and display name come from its result when there is one.
    static func toolResults(in shown: [ConversationEntryView]) -> [String: ConversationToolResultView] {
        var results: [String: ConversationToolResultView] = [:]
        for entry in shown {
            guard let message = entry.model?.first?.objectValue,
                  message["role"]?.stringValue == "toolResult",
                  let callId = message["toolCallId"]?.stringValue, !callId.isEmpty else { continue }
            results[callId] = entry.toolResult ?? ConversationToolResultView()
        }
        return results
    }

    /// What a call row shows from its result: the result's presentation replaces the call's.
    static func callPresentation(
        call: ConversationToolCallView?,
        result: ConversationToolResultView?
    ) -> (output: ToolOutputPresentation?, display: ToolDisplay?) {
        (result.map(\.outputPresentation) ?? call?.outputPresentation, result.map(\.display) ?? call?.display)
    }

    /// `shown` entries projected with `results` from every shown entry.
    static func traceEvents(
        shown: [ConversationEntryView],
        results: [String: ConversationToolResultView]
    ) -> [TraceEvent] {
        var events: [TraceEvent] = []
        for entry in shown {
            if let card = entry.card {
                events.append(cardEvent(entry, card: card))
                continue
            }
            // Like `projectEntries`, only the first model message counts.
            let message = entry.model?.first?.objectValue
            let timestamp = isoTimestamp(milliseconds: message?["timestamp"]?.numberValue ?? 0)
            if entry.kind == "pi.compaction" {
                let summary = message.map(compactionSummary) ?? ""
                events.append(TraceEvent(
                    id: String(entry.id),
                    type: .compaction,
                    timestamp: timestamp,
                    text: "Context compacted: \(summary.isEmpty ? "Previous context was compacted" : summary)"
                ))
                continue
            }
            // Entries without model messages and without a card show nothing.
            guard let message else { continue }
            switch message["role"]?.stringValue {
            case "user":
                // A committed user message names its stored images in `media`; its text has a
                // data URI only for an image the server could not store.
                let projected = userTextAndMedia(message["content"])
                let things = mentionedThings(message["content"])
                if !projected.text.isEmpty || !projected.media.isEmpty || !things.isEmpty {
                    let text: String = if entry.origin != nil {
                        agentMessageText(projected.text, offset: entry.textOffset)
                    } else if entry.context != nil {
                        userInputText(projected.text, offset: entry.textOffset)
                    } else {
                        projected.text
                    }
                    var event = TraceEvent(
                        id: String(entry.id), type: .user, timestamp: timestamp, text: ThingMentions.withoutNamesAfter(text, of: things)
                    )
                    event.origin = entry.origin
                    event.context = things.isEmpty ? entry.context : (entry.context ?? []) + things.map(PromptContextItem.init(thing:))
                    event.media = projected.media.isEmpty ? nil : projected.media
                    events.append(event)
                }
            case "assistant":
                appendAssistant(entry, message: message, timestamp: timestamp, results: results, to: &events)
                // After the whole answer, tool calls included, as `buildSessionContext` places it.
                if let miss = entry.cacheMiss {
                    events.append(TraceEvent(
                        id: miss.id,
                        type: .system,
                        timestamp: timestamp,
                        text: miss.message,
                        cacheMiss: true
                    ))
                }
            case "toolResult":
                events.append(toolResultEvent(entry, message: message, timestamp: timestamp))
            default:
                break
            }
        }
        return events
    }

    // MARK: - Entry kinds

    /// `agentMessageText` in `server/src/shared/agent-message.ts`: the text after
    /// the model-only header (`offset` in UTF-16 units), or the whole text when that is empty.
    private static func agentMessageText(_ text: String, offset: Int?) -> String {
        let units = text.utf16
        guard let offset, offset > 0, offset <= units.count else { return text }
        let tail = String(decoding: units[units.index(units.startIndex, offsetBy: offset)...], as: UTF16.self)
        let body = String(tail.drop { $0.isWhitespace })
        return body.isEmpty ? text : body
    }

    /// `userInputText` in `server/src/shared/prompt-context.ts`: the typed text after the context
    /// block (`offset` in UTF-16 units), which may be empty.
    private static func userInputText(_ text: String, offset: Int?) -> String {
        let units = text.utf16
        guard let offset, offset >= 0, offset <= units.count else { return text }
        let tail = String(decoding: units[units.index(units.startIndex, offsetBy: offset)...], as: UTF16.self)
        return String(tail.drop { $0.isWhitespace })
    }

    /// The things a message mentions, each a block of its own (`ThingBlock` in `protocol.ts`).
    static func mentionedThings(_ content: JSONValue?) -> [ThingCard] {
        guard case .array(let blocks)? = content else { return [] }
        return blocks.compactMap { block in
            guard let block = block.objectValue, block["type"]?.stringValue == "thing", let thing = block["thing"]?.objectValue,
                  let title = thing["title"]?.stringValue, let symbol = thing["symbol"]?.stringValue,
                  let type = thing["type"]?.stringValue, let link = thing["link"]?.stringValue else { return nil }
            return ThingCard(title: title, symbol: symbol, type: type, link: link, still: thing["still"]?.stringValue)
        }
    }

    private static func cardEvent(_ entry: ConversationEntryView, card: ConversationEntryCard) -> TraceEvent {
        let inputCard = entry.inputCard == true
        let output = inputCard ? card.output.map {
            TraceEventPresentation.Output(
                kind: $0.kind,
                entryId: String(entry.id),
                command: $0.command,
                truncated: $0.truncated
            )
        } : nil
        let presentation = TraceEventPresentation(
            kind: card.kind,
            title: card.title,
            subtitle: card.subtitle,
            status: card.status,
            body: card.body,
            fields: card.fields,
            accent: card.accent,
            output: output,
            actions: card.actions,
            answers: card.answers,
            thing: card.thing
        )
        // One sent from a thing has its name for a title, which only the thing's own card may say (`ThingCard.isBehindLock`).
        var lines = [card.thing == nil ? card.title : card.status].compactMap(\.self)
        if let subtitle = card.subtitle, !subtitle.isEmpty { lines.append(subtitle) }
        if let body = card.body, !body.isEmpty { lines.append(contentsOf: ["", body]) }
        for field in card.fields ?? [] { lines.append("\(field.label): \(field.value)") }
        return TraceEvent(
            id: String(entry.id),
            type: .system,
            timestamp: isoTimestamp(milliseconds: card.at),
            text: lines.joined(separator: "\n"),
            presentation: presentation
        )
    }

    private static func appendAssistant(
        _ entry: ConversationEntryView,
        message: [String: JSONValue],
        timestamp: String,
        results: [String: ConversationToolResultView],
        to events: inout [TraceEvent]
    ) {
        let id = String(entry.id)
        switch message["content"] {
        case .string(let text) where !text.isEmpty:
            events.append(TraceEvent(id: id, type: .assistant, timestamp: timestamp, text: text))
        case .array(let content):
            var runOrdinal = 0
            var pending: [String] = []
            var pendingIndex = 0
            func flushText() {
                let text = joinTextBlocks(pending)
                if !text.isEmpty {
                    events.append(TraceEvent(
                        id: "\(id)-text-\(pendingIndex)",
                        type: .assistant,
                        timestamp: timestamp,
                        text: text,
                        contentIndex: pendingIndex,
                        runOrdinal: runOrdinal
                    ))
                    runOrdinal += 1
                }
                pending = []
            }
            for (index, part) in content.enumerated() {
                let block = part.objectValue
                let type = block?["type"]?.stringValue
                if type == "text" || type == "output_text", let text = block?["text"]?.stringValue {
                    if pending.isEmpty { pendingIndex = index }
                    pending.append(text)
                    continue
                }
                flushText()
                guard let block else { continue }
                if type == "thinking", let thinking = block["thinking"]?.stringValue, !thinking.isEmpty {
                    events.append(TraceEvent(
                        id: "\(id)-think-\(index)",
                        type: .thinking,
                        timestamp: timestamp,
                        thinking: thinking
                    ))
                } else if type == "toolCall" {
                    events.append(toolCallEvent(entry, block: block, index: index, timestamp: timestamp, results: results))
                }
            }
            flushText()
        default:
            break
        }
    }

    private static func toolCallEvent(
        _ entry: ConversationEntryView,
        block: [String: JSONValue],
        index: Int,
        timestamp: String,
        results: [String: ConversationToolResultView]
    ) -> TraceEvent {
        let callId = block["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let eventId = callId ?? "\(entry.id)-tool-\(index)"
        let name = block["name"]?.stringValue ?? ""
        // The server resolves `arguments` from `arguments` and `partialJson` once, so a
        // tool call arrives with its arguments or with none.
        let args = block["arguments"]?.objectValue
        let call = callId.flatMap { entry.toolCalls?[$0] }
        let presentation = callPresentation(call: call, result: results[eventId])
        return TraceEvent(
            id: eventId,
            type: .toolCall,
            timestamp: timestamp,
            tool: name.isEmpty ? "unknown" : name,
            args: args,
            callSegments: call?.callSegments,
            outputPresentation: presentation.output,
            inputPresentation: call?.inputPresentation,
            display: presentation.display
        )
    }

    private static func toolResultEvent(
        _ entry: ConversationEntryView,
        message: [String: JSONValue],
        timestamp: String
    ) -> TraceEvent {
        let details = message["details"].flatMap { $0 == .null ? nil : $0 }
        let view = entry.toolResult
        var event = TraceEvent(
            id: "result-\(entry.id)",
            type: .toolResult,
            timestamp: timestamp,
            output: extractText(message["content"]),
            // A preview (`attach.previewBytes`): the reducer stores it preview-only, so expanding
            // the row fetches the whole text.
            outputTruncated: view?.outputTruncated,
            outputTotalBytes: view?.outputTotalBytes,
            toolCallId: message["toolCallId"]?.stringValue,
            toolName: message["toolName"]?.stringValue,
            isError: message["isError"]?.boolValue == true,
            resultSegments: view?.resultSegments,
            details: details,
            outputPresentation: view?.outputPresentation,
            outputAvailability: view?.outputAvailability,
            nestedCalls: view?.nestedCalls
        )
        event.apps = view?.apps
        return event
    }

    // MARK: - Text

    /// `extractText` in `trace.ts`: text blocks, and media as data URIs, one per line.
    static func extractText(_ content: JSONValue?) -> String {
        switch content {
        case .string(let text):
            return text
        case .array(let blocks):
            return blocks.compactMap { part -> String? in
                guard let block = part.objectValue else { return nil }
                return textPart(block)
            }.joined(separator: "\n")
        default:
            return ""
        }
    }

    /// A user message's display text and images. An image block arrives as a reference
    /// (`attachment`, from `storeUserMessageImages` on the server) or, when it could not be
    /// stored, as inline `data` that stays a data URI. `media` lists the message's images in
    /// content order, with a placeholder for each inline one, so the client keeps that order
    /// when a message mixes both.
    static func userTextAndMedia(_ content: JSONValue?) -> (text: String, media: [TraceMediaAttachment]) {
        switch content {
        case .string(let text):
            return (text, [])
        case .array(let blocks):
            var parts: [String] = []
            var stored: [Int: TraceMediaAttachment] = [:]
            var inline: Set<Int> = []
            var media: [TraceMediaAttachment] = []
            for (index, part) in blocks.enumerated() {
                guard let block = part.objectValue else { continue }
                if block["type"]?.stringValue == "image",
                   let record = block["attachment"]?.objectValue,
                   let attachment = storedAttachment(record) {
                    stored[index] = attachment
                    continue
                }
                if block["type"]?.stringValue == "image" { inline.insert(index) }
                if let text = textPart(block) { parts.append(text) }
            }
            guard !stored.isEmpty else { return (parts.joined(separator: "\n"), []) }
            for index in blocks.indices {
                if let attachment = stored[index] { media.append(attachment) }
                else if inline.contains(index), let block = blocks[index].objectValue {
                    media.append(TraceMediaAttachment(
                        kind: "image",
                        mimeType: block["mimeType"]?.stringValue ?? "image/png",
                        inline: true
                    ))
                }
            }
            return (parts.joined(separator: "\n"), media)
        default:
            return ("", [])
        }
    }

    /// One content block as trace text: a text block, or a media block's data URI.
    private static func textPart(_ block: [String: JSONValue]) -> String? {
        let type = block["type"]?.stringValue
        if type == "text" || type == "output_text" {
            guard let text = block["text"]?.stringValue, !text.isEmpty else { return nil }
            return text
        }
        guard let data = block["data"]?.stringValue, !data.isEmpty else { return nil }
        let mimeType = block["mimeType"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        switch type {
        case "image": return "data:\(mimeType ?? "image/png");base64,\(data)"
        case "audio", "output_audio": return "data:\(mimeType ?? "audio/wav");base64,\(data)"
        default: return nil
        }
    }

    /// The attachment fields a stored image reference carries, as the server's record holds them.
    private static func storedAttachment(_ record: [String: JSONValue]) -> TraceMediaAttachment? {
        guard let kind = record["kind"]?.stringValue,
              let id = record["id"]?.stringValue, !id.isEmpty,
              let mimeType = record["mimeType"]?.stringValue else { return nil }
        return TraceMediaAttachment(
            kind: kind,
            id: id,
            mimeType: mimeType,
            sessionId: record["sessionId"]?.stringValue,
            fileName: record["fileName"]?.stringValue,
            sizeBytes: record["sizeBytes"]?.numberValue.map { Int($0) },
            sha256: record["sha256"]?.stringValue,
            width: record["width"]?.numberValue.map { Int($0) },
            height: record["height"]?.numberValue.map { Int($0) },
            durationSeconds: record["durationSeconds"]?.numberValue
        )
    }

    /// `joinAssistantTextBlocks`: adjacent text blocks, with a paragraph break where joining
    /// them directly would run two words or Markdown tokens together.
    static func joinTextBlocks(_ parts: [String]) -> String {
        var joined = ""
        for part in parts where !part.isEmpty {
            if let last = joined.unicodeScalars.last, !last.properties.isWhitespace,
               let first = part.unicodeScalars.first, !first.properties.isWhitespace {
                joined += "\n\n"
            }
            joined += part
        }
        return joined
    }

    /// `compactionSummary`: the text inside `<summary>`, or the whole text, trimmed.
    private static func compactionSummary(_ message: [String: JSONValue]) -> String {
        guard message["role"]?.stringValue == "user" else { return "" }
        let text: String = switch message["content"] {
        case .string(let text): text
        case .array(let blocks):
            blocks.compactMap { block in
                block.objectValue?["type"]?.stringValue == "text" ? block.objectValue?["text"]?.stringValue : nil
            }.joined()
        default: ""
        }
        let summary = text.firstMatch(of: /<summary>\n?([\s\S]*?)\n?<\/summary>/.matchingSemantics(.unicodeScalar))
            .map { String($0.output.1) } ?? text
        return summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Time

    /// JavaScript `new Date(ms).toISOString()`: UTC with milliseconds.
    static func isoTimestamp(milliseconds: Double) -> String {
        let total = Int64(milliseconds.rounded(.towardZero))
        let msPerDay: Int64 = 86_400_000
        let days = total >= 0 ? total / msPerDay : (total - (msPerDay - 1)) / msPerDay
        let ofDay = total - days * msPerDay
        // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return String(
            format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld.%03lldZ",
            year, month, day,
            ofDay / 3_600_000, ofDay / 60000 % 60, ofDay / 1000 % 60, ofDay % 1000
        )
    }
}

/// The replica's committed rows, kept between frames so an update that only appends
/// entries projects only those entries. Anything else (a snapshot, an older page, an entry
/// restated in place, a result that changes its call's presentation) projects every entry
/// again. Either way `events` equals `ConversationTraceProjector.traceEvents(from:)` of the
/// replica's entries, and unchanged events keep their storage, so the reducer's prefix
/// comparison stays cheap.
struct ConversationCommittedProjection {
    private(set) var events: [TraceEvent] = []
    /// Index in `events` of each tool call row, by call id.
    private var callIndex: [String: Int] = [:]

    mutating func reproject(_ entries: [ConversationEntryView]) {
        events = ConversationTraceProjector.traceEvents(from: entries)
        callIndex.removeAll(keepingCapacity: true)
        indexCalls(from: 0)
    }

    /// Projects `appended`, entries newer than every entry already projected. Returns false,
    /// leaving `events` alone, when a new result restates an earlier call's presentation.
    mutating func append(_ appended: ArraySlice<ConversationEntryView>) -> Bool {
        let shown = ConversationTraceProjector.shownEntries(appended)
        let results = ConversationTraceProjector.toolResults(in: shown)
        for (callId, result) in results {
            guard let index = callIndex[callId] else { continue }
            let presentation = ConversationTraceProjector.callPresentation(call: nil, result: result)
            if events[index].outputPresentation != presentation.output || events[index].display != presentation.display {
                return false
            }
        }
        let start = events.count
        events.append(contentsOf: ConversationTraceProjector.traceEvents(shown: shown, results: results))
        indexCalls(from: start)
        return true
    }

    private mutating func indexCalls(from start: Int) {
        for index in events.indices[start...] where events[index].type == .toolCall {
            callIndex[events[index].id] = index
        }
    }
}
