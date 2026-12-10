/**
 * Read-only parser for an `agy` conversation's `transcript.jsonl`.
 *
 * Privacy and path rules:
 * - Only reads `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl`
 *   for a validated UUID conversation id whose resolved path (and realpath) stays under `brain/`.
 * - Never lists `brain/`.
 * - Never reads or emits `thinking`, raw tool arguments, or `GENERIC` tool output.
 */
import { readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { resolve, sep } from "node:path";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Byte-count truncation marker written by `agy` in compact `transcript.jsonl` lines. */
const TRUNCATED_MARKER_RE = /(?:\.{3}|…)?[ \t]*<truncated \d+ bytes>[\s\S]*/;

export type TranscriptToolStep = {
  name: string;
  summary?: string;
};

export type TranscriptTurn = {
  index: number;
  prompt: string;
  /** True when `agy`'s compact `transcript.jsonl` truncated this turn's prompt. */
  promptCut?: boolean;
  startedAt?: number;
  endedAt?: number;
  model?: string;
  tools: TranscriptToolStep[];
  answer?: string;
  /** True when `agy`'s compact `transcript.jsonl` truncated this turn's answer. */
  answerCut?: boolean;
  inputTokens: number;
  cacheReadTokens: number;
  outputTokens: number;
};

export type ParsedTranscript = {
  turns: TranscriptTurn[];
  /** True when the last non-empty line was cut mid-write and skipped. */
  partial: boolean;
};

export function isUuid(value: unknown): value is string {
  return typeof value === "string" && UUID_RE.test(value);
}

/**
 * The transcript path for `conversationId` under `<home>/.gemini/antigravity-cli/brain/`,
 * or undefined when the id is not UUID-shaped or would escape `brain/`.
 */
export function transcriptPath(
  conversationId: string,
  home = process.env.HOME || homedir(),
): string | undefined {
  if (!isUuid(conversationId)) return undefined;
  const brain = resolve(home, ".gemini", "antigravity-cli", "brain");
  const file = resolve(brain, conversationId, ".system_generated", "logs", "transcript.jsonl");
  if (!file.startsWith(`${brain}${sep}`)) return undefined;
  return file;
}

/** Strips `<USER_REQUEST>` wrappers and trailing metadata blocks from a `USER_INPUT` step. */
export function stripUserRequest(content: string): string {
  const match = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/.exec(content);
  if (match?.[1] !== undefined) return match[1].trim();
  return content
    .replace(/^\s*<USER_REQUEST>\s*/, "")
    .replace(/<ADDITIONAL_METADATA>[\s\S]*?(?:<\/ADDITIONAL_METADATA>|$)/g, "")
    .replace(/<USER_SETTINGS_CHANGE>[\s\S]*?(?:<\/USER_SETTINGS_CHANGE>|$)/g, "")
    .trim();
}

/**
 * Extracts `toolSummary` from a tool call's `args`, unquoting JSON-encoded strings
 * (agy serializes string arg values with surrounding quotes). Never reads any other arg.
 */
function toolSummaryOf(args: unknown): string | undefined {
  if (!args || typeof args !== "object") return undefined;
  const raw = (args as Record<string, unknown>).toolSummary;
  if (typeof raw !== "string") return undefined;
  let value = raw.trim();
  if (value.startsWith('"') && value.endsWith('"')) {
    try {
      const unquoted: unknown = JSON.parse(value);
      if (typeof unquoted === "string") value = unquoted;
    } catch {
      // Keep raw string when not a valid JSON string.
    }
  }
  const cleaned = value.replace(/[\p{Cc}\u2028\u2029]+/gu, " ").trim();
  return cleaned || undefined;
}

function parseTimestamp(value: unknown): number | undefined {
  if (typeof value !== "string" || !value) return undefined;
  const ms = Date.parse(value);
  return Number.isFinite(ms) ? ms : undefined;
}

function nonNegativeInt(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.floor(value) : 0;
}

/**
 * Whether agy cut this line's `content`. A record's `truncated_fields` is authoritative when
 * present, so an answer that merely quotes `<truncated N bytes>` is not treated as cut; the marker
 * is the fallback only for records without that field.
 */
function hasTruncatedContent(record: Record<string, unknown>, content: string): boolean {
  const fields = record.truncated_fields;
  if (Array.isArray(fields)) return fields.includes("content");
  if (fields && typeof fields === "object") return "content" in fields;
  return TRUNCATED_MARKER_RE.test(content);
}

/**
 * Strips `agy`'s compact `<truncated N bytes>` marker (and any spliced tail after it) or cleans
 * a field flagged in `truncated_fields`, ending at a whole Markdown block or word boundary with
 * `"…"` and never joining words.
 */
export function cleanTruncatedContent(content: string, markedTruncated: boolean): string {
  if (!markedTruncated) return content;
  const match = TRUNCATED_MARKER_RE.exec(content);
  const before = (
    match ? content.slice(0, match.index) : content.replace(/(?:\.{3}|…)+$/u, "")
  ).replace(/\r\n/g, "\n");
  if (!before.trim()) return "…";

  // Split into lines and drop any unclosed fenced code block at the end of `before`.
  const lines = before.split("\n");
  let fenceChar: string | undefined;
  let fenceLen = 0;
  let fenceStart = -1;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i] ?? "";
    if (fenceChar === undefined) {
      const open = /^ {0,3}(`{3,}|~{3,})/.exec(line);
      if (open?.[1]) {
        fenceChar = open[1][0];
        fenceLen = open[1].length;
        fenceStart = i;
      }
    } else {
      const close = /^ {0,3}(`{3,}|~{3,})\s*$/.exec(line);
      if (close?.[1]?.[0] === fenceChar && close[1].length >= fenceLen) {
        fenceChar = undefined;
        fenceLen = 0;
        fenceStart = -1;
      }
    }
  }
  const closedText = (fenceStart >= 0 ? lines.slice(0, fenceStart) : lines).join("\n").trimEnd();
  if (!closedText.trim()) return "…";

  // If multiple paragraphs precede the cut, keep only complete earlier blocks (dropping the
  // last block that was sliced mid-sentence by the compact writer, and any dangling heading).
  const dropTrailingHeading = (text: string): string => {
    const blocks = text.split(/\n{2,}/);
    while (blocks.length > 1 && /^ {0,3}#{1,6}(?:\s|$)/.test(blocks[blocks.length - 1] ?? "")) {
      blocks.pop();
    }
    return blocks.join("\n\n").trimEnd();
  };

  const lastBlank = closedText.lastIndexOf("\n\n");
  if (lastBlank > 0 && fenceStart < 0) {
    const earlier = dropTrailingHeading(closedText.slice(0, lastBlank).trimEnd());
    if (earlier.length > 0) return `${earlier}\n\n…`;
  }
  if (fenceStart >= 0) {
    const earlier = dropTrailingHeading(closedText);
    return earlier.length > 0 ? `${earlier}\n\n…` : "…";
  }

  // Single block: back up to the last whitespace boundary so we never end mid-word.
  const trimmed = closedText.trim();
  const lastSpace = trimmed.search(/\s+\S*$/);
  const head = lastSpace > 0 ? trimmed.slice(0, lastSpace).trimEnd() : trimmed;
  return `${head}…`;
}

/**
 * Parses `transcript.jsonl` text into turns. Skips partial/malformed lines; never retains
 * `thinking`, raw tool arguments, or tool outputs.
 */
export function parseTranscript(raw: string): ParsedTranscript {
  const lines = raw.split("\n").filter((line) => line.trim().length > 0);
  const turns: TranscriptTurn[] = [];
  let current: TranscriptTurn | undefined;
  let partial = false;

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (line === undefined) continue;
    let entry: unknown;
    try {
      entry = JSON.parse(line);
    } catch {
      if (i === lines.length - 1) partial = true;
      continue;
    }
    if (!entry || typeof entry !== "object") continue;
    const record = entry as Record<string, unknown>;
    const type = record.type;

    if (type === "USER_INPUT") {
      const content = typeof record.content === "string" ? record.content : "";
      const startedAt = parseTimestamp(record.created_at);
      const truncated = hasTruncatedContent(record, content);
      current = {
        index: turns.length,
        prompt: cleanTruncatedContent(stripUserRequest(content), truncated),
        ...(truncated ? { promptCut: true } : {}),
        ...(startedAt !== undefined ? { startedAt } : {}),
        tools: [],
        inputTokens: 0,
        cacheReadTokens: 0,
        outputTokens: 0,
      };
      turns.push(current);
      continue;
    }

    if (type !== "PLANNER_RESPONSE" || !current) continue;

    if (typeof record.model === "string" && record.model.trim()) {
      current.model = record.model.trim();
    }
    const at = parseTimestamp(record.created_at);
    if (at !== undefined) current.endedAt = at;

    current.inputTokens += nonNegativeInt(record.input_tokens);
    current.cacheReadTokens += nonNegativeInt(record.cache_read_tokens);
    current.outputTokens += nonNegativeInt(record.output_tokens);

    const calls = Array.isArray(record.tool_calls) ? record.tool_calls : [];
    if (calls.length > 0) {
      for (const call of calls) {
        if (!call || typeof call !== "object") continue;
        const { name, args } = call as Record<string, unknown>;
        if (typeof name !== "string" || !name.trim()) continue;
        const summary = toolSummaryOf(args);
        current.tools.push({ name: name.trim(), ...(summary !== undefined ? { summary } : {}) });
      }
      continue;
    }

    if (typeof record.content === "string" && record.content.trim().length > 0) {
      const truncated = hasTruncatedContent(record, record.content);
      current.answer = cleanTruncatedContent(record.content.trim(), truncated);
      if (truncated) current.answerCut = true;
      else delete current.answerCut;
    }
  }

  return { turns, partial };
}

/**
 * Reads and parses `transcript.jsonl` for `conversationId`, or undefined if invalid, missing,
 * or escaping `brain/` via a symlink.
 */
export function readTranscript(
  conversationId: string,
  home = process.env.HOME || homedir(),
): ParsedTranscript | undefined {
  const file = transcriptPath(conversationId, home);
  if (!file) return undefined;
  try {
    const brain = realpathSync(resolve(home, ".gemini", "antigravity-cli", "brain"));
    const realFile = realpathSync(file);
    if (!realFile.startsWith(`${brain}${sep}`)) return undefined;
    const raw = readFileSync(realFile, "utf8");
    return parseTranscript(raw);
  } catch {
    return undefined;
  }
}

export type ReadAnswerOptions = {
  home?: string;
  /** How long to re-read when the final step is missing or cut mid-write; default 1,000 ms. */
  retryMs?: number;
  /** Interval between retries; default 100 ms. */
  pollMs?: number;
};

export type TurnAnswerResult = {
  text: string;
  /** True when `agy`'s compact `transcript.jsonl` truncated this answer. */
  cut: boolean;
};

/**
 * Reads the answer of the turn started at or after `since`, retrying up to `retryMs` if the
 * transcript's final line is missing or cut mid-write. Returns undefined when the transcript is
 * missing, has no answer, or its last `USER_INPUT` is older than `since` (allowing 1 s for
 * whole-second `created_at` timestamps in `transcript.jsonl`).
 */
export async function readTurnAnswer(
  conversationId: string,
  since: number,
  options: ReadAnswerOptions = {},
): Promise<TurnAnswerResult | undefined> {
  const home = options.home ?? (process.env.HOME || homedir());
  const retryMs = options.retryMs ?? 1_000;
  const pollMs = options.pollMs ?? 100;
  // `created_at` in transcript.jsonl has 1-second precision; floor `since` to whole seconds
  // with a 1-second margin so a turn started in the same second is never rejected as stale.
  const minStartedAt = Math.floor(since / 1000) * 1000 - 1_000;
  const deadline = Date.now() + retryMs;

  const extract = (parsed: ParsedTranscript | undefined): TurnAnswerResult | undefined => {
    const last = parsed?.turns.at(-1);
    if (!last?.answer) return undefined;
    if (last.startedAt !== undefined && last.startedAt < minStartedAt) return undefined;
    return { text: last.answer, cut: last.answerCut === true };
  };

  let latest: ParsedTranscript | undefined;
  for (;;) {
    latest = readTranscript(conversationId, home);
    const answer = extract(latest);
    if (answer !== undefined && !latest?.partial) return answer;
    if (Date.now() >= deadline) return answer;
    await new Promise((r) => setTimeout(r, pollMs));
  }
}
