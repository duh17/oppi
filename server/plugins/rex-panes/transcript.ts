/**
 * Read-only parsers for coding-harness conversation transcripts (`agy`, `claude`, `pi`).
 *
 * Privacy and path rules:
 * - Only reads the pane's own transcript for a validated UUID conversation id whose resolved path
 *   and realpath stay under that harness's transcript root (`brain/`, `projects/`, or `sessions/`).
 * - Never lists `~/.gemini/antigravity-cli/brain/`, `~/.claude/projects/`, `~/.pi/agent/sessions/`,
 *   or any project/session subfolder; every reader opens only the single exact path for the
 *   pane's validated UUID.
 * - Never reads or emits `thinking`, raw tool arguments, or tool outputs. For `claude` and `pi`,
 *   extracts only user prompts and the assistant's final text (no thinking, no tool calls, no
 *   tool results).
 */
import { closeSync, fstatSync, openSync, readFileSync, readSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve, sep } from "node:path";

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
  /** True when this turn's final answer carried a terminal stop reason (not a tool-use step). */
  answerTerminal?: boolean;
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

type IncrementalParser = {
  /** Feed one complete parsed JSON object line into committed state. */
  push(record: Record<string, unknown>): void;
  /**
   * Snapshot the current parsed transcript, optionally including one complete trailing entry
   * (from a final line without `\n`) without mutating committed state.
   */
  snapshot(partial: boolean, trailing?: Record<string, unknown>): ParsedTranscript;
};

function parseWith(raw: string, create: () => IncrementalParser): ParsedTranscript {
  const parser = create();
  const lines = raw.split("\n").filter((line) => line.trim().length > 0);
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
    if (entry && typeof entry === "object") {
      parser.push(entry as Record<string, unknown>);
    }
  }

  return parser.snapshot(partial);
}

function applyAgyRecord(
  turns: TranscriptTurn[],
  current: TranscriptTurn | undefined,
  record: Record<string, unknown>,
): TranscriptTurn | undefined {
  const type = record.type;

  if (type === "USER_INPUT") {
    const content = typeof record.content === "string" ? record.content : "";
    const startedAt = parseTimestamp(record.created_at);
    const truncated = hasTruncatedContent(record, content);
    const next: TranscriptTurn = {
      index: turns.length,
      prompt: cleanTruncatedContent(stripUserRequest(content), truncated),
      ...(truncated ? { promptCut: true } : {}),
      ...(startedAt !== undefined ? { startedAt } : {}),
      tools: [],
      inputTokens: 0,
      cacheReadTokens: 0,
      outputTokens: 0,
    };
    turns.push(next);
    return next;
  }

  if (type !== "PLANNER_RESPONSE" || !current) return current;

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
    delete current.answer;
    delete current.answerCut;
    delete current.answerTerminal;
    for (const call of calls) {
      if (!call || typeof call !== "object") continue;
      const { name, args } = call as Record<string, unknown>;
      if (typeof name !== "string" || !name.trim()) continue;
      const summary = toolSummaryOf(args);
      current.tools.push({ name: name.trim(), ...(summary !== undefined ? { summary } : {}) });
    }
    return current;
  }

  if (typeof record.content === "string" && record.content.trim().length > 0) {
    const truncated = hasTruncatedContent(record, record.content);
    current.answer = cleanTruncatedContent(record.content.trim(), truncated);
    if (truncated) current.answerCut = true;
    else delete current.answerCut;
    if (record.status === "DONE") current.answerTerminal = true;
    else delete current.answerTerminal;
  }
  return current;
}

function cloneTurnsWithLast(turns: readonly TranscriptTurn[]): {
  turns: TranscriptTurn[];
  current?: TranscriptTurn;
} {
  const last = turns.at(-1);
  if (!last) return { turns: [] };
  const clonedLast: TranscriptTurn = { ...last, tools: [...last.tools] };
  const copy = turns.slice(0, -1);
  copy.push(clonedLast);
  return { turns: copy, current: clonedLast };
}

function createAgyParser(): IncrementalParser {
  const turns: TranscriptTurn[] = [];
  let current: TranscriptTurn | undefined;
  return {
    push(record) {
      current = applyAgyRecord(turns, current, record);
    },
    snapshot(partial, trailing) {
      if (!trailing) return { turns, partial };
      const copy = cloneTurnsWithLast(turns);
      applyAgyRecord(copy.turns, copy.current, trailing);
      return { turns: copy.turns, partial };
    },
  };
}

/**
 * Parses `transcript.jsonl` text into turns. Skips partial/malformed lines; never retains
 * `thinking`, raw tool arguments, or tool outputs.
 */
export function parseTranscript(raw: string): ParsedTranscript {
  return parseWith(raw, createAgyParser);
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

export type TranscriptReaderOptions = {
  home?: string;
  claudeConfigDir?: string;
  piAgentDir?: string;
  piSessionDir?: string;
  /** Launched command argv, used to honor per-run folder flags such as pi `--session-dir`/`--agent-dir`. */
  launchArgv?: readonly string[];
};

export type ReadAnswerOptions = TranscriptReaderOptions & {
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

export type TerminalAnswerCheck = {
  /** Turn count before this turn began; a new turn must strictly exceed it. */
  priorTurnCount?: number;
};

/** Unified read-only transcript reader returned by `HarnessAdapter.transcript`. */
export type TurnReader = {
  read(): ParsedTranscript | undefined;
  readAnswer(since: number, options?: ReadAnswerOptions): Promise<TurnAnswerResult | undefined>;
  /**
   * Cheap poll for a terminal final answer on the turn started at or after `since`.
   * Stats the transcript file first and re-reads/parses only when its size or mtime changed.
   */
  pollTerminalAnswer(since: number, check?: TerminalAnswerCheck): TurnAnswerResult | undefined;
};

function extractTerminalAnswer(
  parsed: ParsedTranscript | undefined,
  since: number,
  check?: TerminalAnswerCheck,
): TurnAnswerResult | undefined {
  if (!parsed || parsed.partial) return undefined;
  if (check?.priorTurnCount !== undefined && parsed.turns.length <= check.priorTurnCount) {
    return undefined;
  }
  const last = parsed.turns.at(-1);
  if (!last?.answer || last.answerTerminal !== true) return undefined;
  const minStartedAt = Math.floor(since / 1000) * 1000 - 1_000;
  if (last.startedAt !== undefined && last.startedAt < minStartedAt) return undefined;
  return { text: last.answer, cut: last.answerCut === true };
}

const TAIL_CHECK_BYTES = 64;

/**
 * Reads `length` bytes from `fd` starting at `offset`, or returns undefined if EOF is hit early
 * (meaning the file shrank concurrently and the caller should fall back to a full read).
 */
function readRangeFd(fd: number, offset: number, length: number): Buffer | undefined {
  if (length <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(length);
  let total = 0;
  while (total < length) {
    const read = readSync(fd, buf, total, length - total, offset + total);
    if (read === 0) return undefined;
    total += read;
  }
  return buf;
}

/** Reads the entire contents of `fd` from byte 0 using positional reads. */
function readAllFd(fd: number, sizeHint: number): Buffer {
  const chunks: Buffer[] = [];
  let offset = 0;
  let nextSize = Math.max(4096, sizeHint > 0 ? sizeHint : 4096);
  for (;;) {
    const buf = Buffer.allocUnsafe(nextSize);
    const read = readSync(fd, buf, 0, nextSize, offset);
    if (read === 0) break;
    chunks.push(read === nextSize ? buf : buf.subarray(0, read));
    offset += read;
    nextSize = 65_536;
  }
  if (chunks.length === 0) return Buffer.alloc(0);
  const [first] = chunks;
  return chunks.length === 1 && first ? first : Buffer.concat(chunks);
}

/**
 * Builds an incremental `pollTerminalAnswer` function for one transcript file resolver. Opens the
 * file once per poll, `fstat`s that descriptor, keeps the byte offset and last up to 64 bytes
 * before the committed offset, and parses only newly appended bytes; falls back to a full read if
 * the file was replaced, shrank, or was rewritten in place (including a rewrite that grows it).
 */
function createTerminalPoller(
  resolveFile: () => string | undefined,
  createParser: () => IncrementalParser,
): (since: number, check?: TerminalAnswerCheck) => TurnAnswerResult | undefined {
  let cachedFile: string | undefined;
  let cachedDev = -1;
  let cachedIno = -1;
  let cachedSize = -1;
  let cachedMtimeMs = -1;
  let committedOffset = 0;
  let committedTail: Buffer = Buffer.alloc(0);
  let parser: IncrementalParser | undefined;
  let cachedParsed: ParsedTranscript | undefined;

  const reset = (): void => {
    cachedFile = undefined;
    cachedDev = -1;
    cachedIno = -1;
    cachedSize = -1;
    cachedMtimeMs = -1;
    committedOffset = 0;
    committedTail = Buffer.alloc(0);
    parser = undefined;
    cachedParsed = undefined;
  };

  const consumeBuffer = (buf: Buffer): void => {
    if (!parser) parser = createParser();
    const lastNewline = buf.lastIndexOf(0x0a);
    if (lastNewline >= 0) {
      const completeText = buf.subarray(0, lastNewline).toString("utf8");
      for (const line of completeText.split("\n")) {
        if (line.trim().length === 0) continue;
        try {
          const entry: unknown = JSON.parse(line);
          if (entry && typeof entry === "object") {
            parser.push(entry as Record<string, unknown>);
          }
        } catch {
          // Skip malformed complete line.
        }
      }
      const advance = lastNewline + 1;
      const newlyCommitted = buf.subarray(0, advance);
      if (advance >= TAIL_CHECK_BYTES) {
        committedTail = Buffer.from(newlyCommitted.subarray(advance - TAIL_CHECK_BYTES, advance));
      } else {
        const keepOld = TAIL_CHECK_BYTES - advance;
        const oldSlice = committedTail.subarray(Math.max(0, committedTail.length - keepOld));
        committedTail = Buffer.concat([oldSlice, newlyCommitted]);
      }
      committedOffset += advance;
    }

    const tailBuf = lastNewline >= 0 ? buf.subarray(lastNewline + 1) : buf;
    const tailText = tailBuf.toString("utf8");
    if (tailText.trim().length === 0) {
      cachedParsed = parser.snapshot(false);
      return;
    }
    try {
      const entry: unknown = JSON.parse(tailText);
      cachedParsed =
        entry && typeof entry === "object"
          ? parser.snapshot(false, entry as Record<string, unknown>)
          : parser.snapshot(false);
    } catch {
      cachedParsed = parser.snapshot(true);
    }
  };

  return (since, check) => {
    let file = cachedFile;
    let fd: number | undefined;
    if (file !== undefined) {
      try {
        fd = openSync(file, "r");
      } catch {
        file = undefined;
        reset();
      }
    }
    if (file === undefined) {
      file = resolveFile();
      if (!file) return undefined;
      try {
        fd = openSync(file, "r");
      } catch {
        return undefined;
      }
    }
    if (fd === undefined) return undefined;

    try {
      const st = fstatSync(fd);
      const sameIdentity =
        file === cachedFile && st.dev === cachedDev && st.ino === cachedIno && parser !== undefined;
      if (sameIdentity && st.size === cachedSize && st.mtimeMs === cachedMtimeMs) {
        return extractTerminalAnswer(cachedParsed, since, check);
      }

      if (
        sameIdentity &&
        committedOffset > 0 &&
        st.size >= committedOffset &&
        st.size > cachedSize
      ) {
        const tailStart = committedOffset - committedTail.length;
        const currentTail = readRangeFd(fd, tailStart, committedTail.length);
        if (currentTail !== undefined && currentTail.equals(committedTail)) {
          const delta = readRangeFd(fd, committedOffset, st.size - committedOffset);
          if (delta !== undefined) {
            consumeBuffer(delta);
            cachedSize = st.size;
            cachedMtimeMs = st.mtimeMs;
            return extractTerminalAnswer(cachedParsed, since, check);
          }
        }
      }

      const fresh = readAllFd(fd, st.size);
      parser = createParser();
      committedOffset = 0;
      committedTail = Buffer.alloc(0);
      consumeBuffer(fresh);
      cachedFile = file;
      cachedDev = st.dev;
      cachedIno = st.ino;
      cachedSize = fresh.length;
      cachedMtimeMs = st.mtimeMs;
    } catch {
      return undefined;
    } finally {
      closeSync(fd);
    }
    return extractTerminalAnswer(cachedParsed, since, check);
  };
}

function resolveRealAgyFile(conversationId: string, home: string): string | undefined {
  const file = transcriptPath(conversationId, home);
  if (!file) return undefined;
  try {
    const brain = realpathSync(resolve(home, ".gemini", "antigravity-cli", "brain"));
    const realFile = realpathSync(file);
    return realFile.startsWith(`${brain}${sep}`) ? realFile : undefined;
  } catch {
    return undefined;
  }
}

async function readTurnAnswerWith(
  read: () => ParsedTranscript | undefined,
  since: number,
  options: Pick<ReadAnswerOptions, "retryMs" | "pollMs"> = {},
): Promise<TurnAnswerResult | undefined> {
  const retryMs = options.retryMs ?? 1_000;
  const pollMs = options.pollMs ?? 100;
  // Whole-second timestamps in some transcripts need a 1-second margin so a turn started in the
  // same second is never rejected as stale.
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
    latest = read();
    const answer = extract(latest);
    if (answer !== undefined && !latest?.partial) return answer;
    if (Date.now() >= deadline) return answer;
    await new Promise((r) => setTimeout(r, pollMs));
  }
}

/**
 * Reads the answer of the `agy` turn started at or after `since`, retrying up to `retryMs` if the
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
  return readTurnAnswerWith(() => readTranscript(conversationId, home), since, options);
}

/** `TurnReader` for `agy` conversations. */
export function agyTurnReader(
  conversationId: string,
  options: TranscriptReaderOptions = {},
): TurnReader {
  const resolveHome = (override?: string): string =>
    override ?? options.home ?? (process.env.HOME || homedir());
  const pollTerminalAnswer = createTerminalPoller(
    () => resolveRealAgyFile(conversationId, resolveHome()),
    createAgyParser,
  );
  return {
    read: () => readTranscript(conversationId, resolveHome()),
    readAnswer: (since, answerOptions) =>
      readTurnAnswerWith(
        () => readTranscript(conversationId, resolveHome(answerOptions?.home)),
        since,
        answerOptions,
      ),
    pollTerminalAnswer,
  };
}

// ─── Shared cwd / content helpers for claude and pi ────────────────────────────────────────────

/**
 * Resolves `target` through symlinks even when the trailing folder(s) were deleted (e.g. a deleted
 * worktree under `/tmp/...` still resolves `/tmp` → `/private/tmp` on macOS).
 */
function realpathWithMissingTail(target: string): string {
  const resolved = resolve(target);
  const tail: string[] = [];
  let cur = resolved;
  for (;;) {
    try {
      const real = realpathSync(cur);
      return tail.length > 0 ? join(real, ...tail.reverse()) : real;
    } catch {
      const parent = dirname(cur);
      if (parent === cur) return resolved;
      tail.push(cur.slice(parent === sep ? parent.length : parent.length + 1));
      cur = parent;
    }
  }
}

/** Candidate cwd forms (canonical realpath first, lexical fallback second, deduplicated). */
function candidateCwds(cwd: string): string[] {
  const canonical = realpathWithMissingTail(cwd);
  const lexical = resolve(cwd);
  return canonical === lexical ? [canonical] : [canonical, lexical];
}

function parseEpochMs(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value) && value > 0) return value;
  return parseTimestamp(value);
}

/** Extracts joined text from a string or an array of `{ type: "text", text }` content blocks. */
function extractTextBlocks(content: unknown): string {
  if (typeof content === "string") return content.trim();
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const block of content) {
    if (!block || typeof block !== "object") continue;
    const { type, text } = block as Record<string, unknown>;
    if (type === "text" && typeof text === "string") {
      const trimmed = text.trim();
      if (trimmed) parts.push(trimmed);
    }
  }
  return parts.join("\n\n").trim();
}

// ─── Claude Code transcripts ────────────────────────────────────────────────────────────────────

/**
 * Claude Code's project folder slug: every non-alphanumeric character in `cwd` becomes `"-"`.
 * Verified against a real Claude Code 2.1.341 fixture (`/private/tmp/.../sub.dir_1` →
 * `-private-tmp-...-sub-dir-1`).
 */
export function claudeCwdSlug(cwd: string): string {
  return cwd.replace(/[^a-zA-Z0-9]/g, "-");
}

function claudeProjectsDir(options: TranscriptReaderOptions = {}): string {
  const base =
    options.claudeConfigDir ??
    process.env.CLAUDE_CONFIG_DIR ??
    join(options.home ?? (process.env.HOME || homedir()), ".claude");
  return resolve(base, "projects");
}

/**
 * Exact path to a Claude Code transcript file under `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/`,
 * or undefined when `conversationId` is not a UUID, `cwd` is missing, or the path escapes
 * `projects/`. Never lists `projects/`.
 */
export function claudeTranscriptPath(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): string | undefined {
  if (!isUuid(conversationId) || !cwd) return undefined;
  const projects = claudeProjectsDir(options);
  const slug = claudeCwdSlug(realpathWithMissingTail(cwd));
  const file = resolve(projects, slug, `${conversationId}.jsonl`);
  if (!file.startsWith(`${projects}${sep}`)) return undefined;
  return file;
}

/**
 * Synthetic Claude Code `type: "user"` entries that are not real user prompts: local slash
 * commands, bash escapes, system reminders, task notifications, and hook feedback.
 */
const CLAUDE_SYNTHETIC_USER_PREFIX_RE =
  /^(?:<local-command-|<command-|<bash-|<system-reminder>|<task-notification>|<hook-|[A-Za-z]+ hook feedback:)/i;

type ClaudeParserState = {
  turns: TranscriptTurn[];
  current?: TranscriptTurn;
  usageByMsg: Map<string, { input: number; cacheRead: number; output: number }>;
  toolUseMsgIds: Set<string>;
  lastAnswerMsgId?: string;
  anonymousUsageSeq: number;
};

function applyClaudeRecord(state: ClaudeParserState, record: Record<string, unknown>): void {
  if (
    record.isSidechain === true ||
    record.isMeta === true ||
    record.isCompactSummary === true ||
    record.isVisibleInTranscriptOnly === true
  ) {
    return;
  }

  const type = record.type;
  const message =
    record.message && typeof record.message === "object"
      ? (record.message as Record<string, unknown>)
      : undefined;
  if (!message) return;

  if (type === "user" && message.role === "user") {
    const content = message.content;
    // Tool results in Claude JSONL arrive as `type: "user"` messages with `tool_result` blocks;
    // skip them completely so they never start a turn or leak tool output.
    if (
      Array.isArray(content) &&
      content.some(
        (block) =>
          block &&
          typeof block === "object" &&
          (block as Record<string, unknown>).type === "tool_result",
      )
    ) {
      return;
    }
    const prompt = extractTextBlocks(content);
    if (!prompt || CLAUDE_SYNTHETIC_USER_PREFIX_RE.test(prompt)) return;
    const startedAt = parseTimestamp(record.timestamp);
    state.current = {
      index: state.turns.length,
      prompt,
      ...(startedAt !== undefined ? { startedAt } : {}),
      tools: [],
      inputTokens: 0,
      cacheReadTokens: 0,
      outputTokens: 0,
    };
    state.turns.push(state.current);
    state.usageByMsg = new Map();
    state.toolUseMsgIds = new Set();
    state.lastAnswerMsgId = undefined;
    state.anonymousUsageSeq = 0;
    return;
  }

  if (type !== "assistant" || message.role !== "assistant" || !state.current) return;

  if (typeof message.model === "string" && message.model.trim()) {
    state.current.model = message.model.trim();
  }
  const at = parseTimestamp(record.timestamp);
  if (at !== undefined) state.current.endedAt = at;

  const msgId = typeof message.id === "string" && message.id ? message.id : undefined;
  if (message.usage && typeof message.usage === "object") {
    const usage = message.usage as Record<string, unknown>;
    const key = msgId ?? `anon-${state.anonymousUsageSeq++}`;
    const prev = state.usageByMsg.get(key);
    const next = {
      input: nonNegativeInt(usage.input_tokens) + nonNegativeInt(usage.cache_creation_input_tokens),
      cacheRead: nonNegativeInt(usage.cache_read_input_tokens),
      output: nonNegativeInt(usage.output_tokens),
    };
    state.usageByMsg.set(key, next);
    state.current.inputTokens += next.input - (prev?.input ?? 0);
    state.current.cacheReadTokens += next.cacheRead - (prev?.cacheRead ?? 0);
    state.current.outputTokens += next.output - (prev?.output ?? 0);
  }

  const content = message.content;
  const hasToolUse =
    message.stop_reason === "tool_use" ||
    (Array.isArray(content) &&
      content.some((block) => {
        if (!block || typeof block !== "object") return false;
        const blockType = (block as Record<string, unknown>).type;
        return blockType === "tool_use" || blockType === "server_tool_use";
      }));
  if (hasToolUse) {
    if (msgId) state.toolUseMsgIds.add(msgId);
    delete state.current.answer;
    delete state.current.answerTerminal;
    state.lastAnswerMsgId = undefined;
    return;
  }

  if (msgId && state.toolUseMsgIds.has(msgId)) return;

  const isEndTurn = message.stop_reason === "end_turn";
  const text = extractTextBlocks(content);
  if (text) {
    if (msgId && msgId === state.lastAnswerMsgId && state.current.answer) {
      state.current.answer = `${state.current.answer}\n\n${text}`;
    } else {
      state.current.answer = text;
      state.lastAnswerMsgId = msgId;
    }
    if (isEndTurn) state.current.answerTerminal = true;
    else delete state.current.answerTerminal;
  } else if (isEndTurn && msgId && msgId === state.lastAnswerMsgId && state.current.answer) {
    state.current.answerTerminal = true;
  }
}

function createClaudeParser(): IncrementalParser {
  const state: ClaudeParserState = {
    turns: [],
    usageByMsg: new Map(),
    toolUseMsgIds: new Set(),
    anonymousUsageSeq: 0,
  };
  return {
    push(record) {
      applyClaudeRecord(state, record);
    },
    snapshot(partial, trailing) {
      if (!trailing) return { turns: state.turns, partial };
      const cloned = cloneTurnsWithLast(state.turns);
      const copy: ClaudeParserState = {
        turns: cloned.turns,
        ...(cloned.current ? { current: cloned.current } : {}),
        usageByMsg: new Map(state.usageByMsg),
        toolUseMsgIds: new Set(state.toolUseMsgIds),
        ...(state.lastAnswerMsgId !== undefined ? { lastAnswerMsgId: state.lastAnswerMsgId } : {}),
        anonymousUsageSeq: state.anonymousUsageSeq,
      };
      applyClaudeRecord(copy, trailing);
      return { turns: copy.turns, partial };
    },
  };
}

/**
 * Parses a Claude Code JSONL transcript into turns, extracting only real user prompts and the
 * assistant's final text per turn. Ignores `thinking`, `redacted_thinking`, `tool_use`,
 * `tool_result`, sidechains, `isMeta`, `isCompactSummary`, synthetic command/hook wrappers,
 * attachments, and API request blobs.
 */
export function parseClaudeTranscript(raw: string): ParsedTranscript {
  return parseWith(raw, createClaudeParser);
}

function resolveRealClaudeFile(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): string | undefined {
  if (!isUuid(conversationId) || !cwd) return undefined;
  const projects = claudeProjectsDir(options);
  let realProjects: string;
  try {
    realProjects = realpathSync(projects);
  } catch {
    return undefined;
  }
  for (const candidate of candidateCwds(cwd)) {
    const file = resolve(projects, claudeCwdSlug(candidate), `${conversationId}.jsonl`);
    if (!file.startsWith(`${projects}${sep}`)) continue;
    try {
      const realFile = realpathSync(file);
      if (!realFile.startsWith(`${realProjects}${sep}`)) return undefined;
      return realFile;
    } catch {
      // Try next candidate cwd (e.g. lexical fallback if symlink target wasn't used).
    }
  }
  return undefined;
}

/**
 * Reads and parses a Claude Code transcript for `conversationId` and `cwd`, or undefined if
 * invalid, missing, or escaping `projects/` via a symlink. Never lists `projects/`.
 */
export function readClaudeTranscript(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): ParsedTranscript | undefined {
  const realFile = resolveRealClaudeFile(conversationId, cwd, options);
  if (!realFile) return undefined;
  try {
    return parseClaudeTranscript(readFileSync(realFile, "utf8"));
  } catch {
    return undefined;
  }
}

/** `TurnReader` for Claude Code conversations. */
export function claudeTurnReader(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): TurnReader {
  const merged = (override?: TranscriptReaderOptions): TranscriptReaderOptions => ({
    ...options,
    ...override,
  });
  const pollTerminalAnswer = createTerminalPoller(
    () => resolveRealClaudeFile(conversationId, cwd, options),
    createClaudeParser,
  );
  return {
    read: () => readClaudeTranscript(conversationId, cwd, options),
    readAnswer: (since, answerOptions) =>
      readTurnAnswerWith(
        () => readClaudeTranscript(conversationId, cwd, merged(answerOptions)),
        since,
        answerOptions,
      ),
    pollTerminalAnswer,
  };
}

// ─── Pi transcripts ─────────────────────────────────────────────────────────────────────────────

/**
 * Pi's session folder slug: strips leading `/` or `\`, replaces `/`, `\`, and `:` with `-`, and
 * wraps in `--...--` (preserving `.` and `_`). Verified against a real pi 1.9.0 fixture
 * (`/private/tmp/.../sub.dir_1` → `--private-tmp-...-sub.dir_1--`).
 */
export function piCwdSlug(cwd: string): string {
  return `--${cwd.replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`;
}

function expandTilde(value: string, home: string): string {
  if (value === "~") return home;
  if (value.startsWith("~/")) return join(home, value.slice(2));
  return value;
}

function piSessionsDir(options: TranscriptReaderOptions = {}): string {
  const home = options.home ?? (process.env.HOME || homedir());
  const rawBase = options.piAgentDir ?? process.env.PI_CODING_AGENT_DIR;
  const base = rawBase ? expandTilde(rawBase, home) : join(home, ".pi", "agent");
  return resolve(base, "sessions");
}

/**
 * Exact path to a pi session transcript file (`<conversationId>.jsonl`):
 * - when `piSessionDir` or `PI_CODING_AGENT_SESSION_DIR` is set, `<dir>/<conversationId>.jsonl`;
 * - otherwise `<piAgentDir or PI_CODING_AGENT_DIR or ~/.pi/agent>/sessions/--<cwd slug>--/<conversationId>.jsonl`.
 * Pure path calculation: never lists `sessions/` or any session subfolder.
 */
export function piTranscriptPath(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): string | undefined {
  if (!isUuid(conversationId)) return undefined;
  const home = options.home ?? (process.env.HOME || homedir());
  const customSessionDir = options.piSessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR;
  if (customSessionDir) {
    const expanded = expandTilde(customSessionDir, home);
    const dir = cwd ? resolve(cwd, expanded) : resolve(expanded);
    const file = resolve(dir, `${conversationId}.jsonl`);
    return file.startsWith(`${dir}${sep}`) ? file : undefined;
  }

  if (!cwd) return undefined;
  const sessions = piSessionsDir(options);
  const slug = piCwdSlug(realpathWithMissingTail(cwd));
  const file = resolve(sessions, slug, `${conversationId}.jsonl`);
  return file.startsWith(`${sessions}${sep}`) ? file : undefined;
}

function resolveRealPiFile(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): string | undefined {
  if (!isUuid(conversationId)) return undefined;
  const home = options.home ?? (process.env.HOME || homedir());
  const customSessionDir = options.piSessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR;
  if (customSessionDir) {
    const expanded = expandTilde(customSessionDir, home);
    const dir = cwd ? resolve(cwd, expanded) : resolve(expanded);
    const file = resolve(dir, `${conversationId}.jsonl`);
    if (!file.startsWith(`${dir}${sep}`)) return undefined;
    try {
      const realDir = realpathSync(dir);
      const realFile = realpathSync(file);
      return realFile.startsWith(`${realDir}${sep}`) ? realFile : undefined;
    } catch {
      return undefined;
    }
  }

  if (!cwd) return undefined;
  const sessions = piSessionsDir(options);
  let realSessions: string;
  try {
    realSessions = realpathSync(sessions);
  } catch {
    return undefined;
  }
  for (const candidate of candidateCwds(cwd)) {
    const file = resolve(sessions, piCwdSlug(candidate), `${conversationId}.jsonl`);
    if (!file.startsWith(`${sessions}${sep}`)) continue;
    try {
      const realFile = realpathSync(file);
      if (!realFile.startsWith(`${realSessions}${sep}`)) return undefined;
      return realFile;
    } catch {
      // Try next candidate cwd (e.g. lexical fallback if symlink target wasn't used).
    }
  }
  return undefined;
}

function applyPiRecord(
  turns: TranscriptTurn[],
  current: TranscriptTurn | undefined,
  record: Record<string, unknown>,
): TranscriptTurn | undefined {
  if (record.type !== "message") return current;
  const message =
    record.message && typeof record.message === "object"
      ? (record.message as Record<string, unknown>)
      : undefined;
  if (!message) return current;

  if (message.role === "user") {
    const prompt = extractTextBlocks(message.content);
    if (!prompt) return current;
    const startedAt = parseTimestamp(record.timestamp) ?? parseEpochMs(message.timestamp);
    const next: TranscriptTurn = {
      index: turns.length,
      prompt,
      ...(startedAt !== undefined ? { startedAt } : {}),
      tools: [],
      inputTokens: 0,
      cacheReadTokens: 0,
      outputTokens: 0,
    };
    turns.push(next);
    return next;
  }

  if (message.role !== "assistant" || !current) return current;

  if (typeof message.model === "string" && message.model.trim()) {
    current.model = message.model.trim();
  }
  const at = parseTimestamp(record.timestamp) ?? parseEpochMs(message.timestamp);
  if (at !== undefined) current.endedAt = at;

  if (message.usage && typeof message.usage === "object") {
    const usage = message.usage as Record<string, unknown>;
    current.inputTokens += nonNegativeInt(usage.input) + nonNegativeInt(usage.cacheWrite);
    current.cacheReadTokens += nonNegativeInt(usage.cacheRead);
    current.outputTokens += nonNegativeInt(usage.output);
  }

  const content = message.content;
  const hasToolCall =
    message.stopReason === "toolUse" ||
    (Array.isArray(content) &&
      content.some((block) => {
        if (!block || typeof block !== "object") return false;
        const blockType = (block as Record<string, unknown>).type;
        return blockType === "toolCall" || blockType === "tool_use";
      }));
  if (hasToolCall) {
    delete current.answer;
    delete current.answerTerminal;
    return current;
  }

  const text = extractTextBlocks(content);
  if (text) {
    current.answer = text;
    if (message.stopReason === "stop") current.answerTerminal = true;
    else delete current.answerTerminal;
  }
  return current;
}

/** Walks pi's `parentId` tree from `leaf` back to root and builds the active branch's turns. */
function buildPiBranchTurns(
  byId: ReadonlyMap<string, Record<string, unknown>>,
  leaf: Record<string, unknown>,
): { turns: TranscriptTurn[]; current?: TranscriptTurn } {
  const path: Record<string, unknown>[] = [];
  const visited = new Set<string>();
  let cur: Record<string, unknown> | undefined = leaf;
  while (cur) {
    const id = typeof cur.id === "string" ? cur.id : undefined;
    if (id !== undefined) {
      if (visited.has(id)) break;
      visited.add(id);
    }
    path.push(cur);
    const parentId: string | undefined =
      typeof cur.parentId === "string" && cur.parentId ? cur.parentId : undefined;
    cur = parentId ? byId.get(parentId) : undefined;
  }
  path.reverse();

  const turns: TranscriptTurn[] = [];
  let current: TranscriptTurn | undefined;
  for (const record of path) {
    current = applyPiRecord(turns, current, record);
  }
  return { turns, current };
}

function createPiParser(): IncrementalParser {
  const byId = new Map<string, Record<string, unknown>>();
  let hasTree = false;
  let lastLeafId: string | undefined;
  let turns: TranscriptTurn[] = [];
  let current: TranscriptTurn | undefined;

  return {
    push(record) {
      if (record.type === "session") return;
      if (typeof record.id === "string" && record.id) {
        const firstTree = !hasTree;
        hasTree = true;
        byId.set(record.id, record);
        const parentId =
          typeof record.parentId === "string" && record.parentId ? record.parentId : undefined;
        if (firstTree) {
          turns = [];
          current = undefined;
          if (parentId === undefined) {
            current = applyPiRecord(turns, current, record);
          } else {
            const rebuilt = buildPiBranchTurns(byId, record);
            turns = rebuilt.turns;
            current = rebuilt.current;
          }
          lastLeafId = record.id;
        } else if (parentId === lastLeafId) {
          current = applyPiRecord(turns, current, record);
          lastLeafId = record.id;
        } else {
          const rebuilt = buildPiBranchTurns(byId, record);
          turns = rebuilt.turns;
          current = rebuilt.current;
          lastLeafId = record.id;
        }
        return;
      }
      if (!hasTree) {
        current = applyPiRecord(turns, current, record);
      }
    },
    snapshot(partial, trailing) {
      if (!trailing || trailing.type === "session") return { turns, partial };
      if (typeof trailing.id === "string" && trailing.id) {
        const parentId =
          typeof trailing.parentId === "string" && trailing.parentId
            ? trailing.parentId
            : undefined;
        if ((hasTree && parentId === lastLeafId) || (!hasTree && turns.length === 0 && !parentId)) {
          const cloned = cloneTurnsWithLast(turns);
          applyPiRecord(cloned.turns, cloned.current, trailing);
          return { turns: cloned.turns, partial };
        }
        const tempById = new Map(byId);
        tempById.set(trailing.id, trailing);
        const rebuilt = buildPiBranchTurns(tempById, trailing);
        return { turns: rebuilt.turns, partial };
      }
      if (!hasTree) {
        const cloned = cloneTurnsWithLast(turns);
        applyPiRecord(cloned.turns, cloned.current, trailing);
        return { turns: cloned.turns, partial };
      }
      return { turns, partial };
    },
  };
}

/**
 * Parses a pi JSONL session transcript into turns along the active `parentId` branch, extracting
 * only user prompts and the assistant's final text per turn. Ignores `system` messages,
 * `thinking`, `toolCall`, and `toolResult` entries.
 */
export function parsePiTranscript(raw: string): ParsedTranscript {
  return parseWith(raw, createPiParser);
}

/**
 * Reads and parses a pi session transcript for `conversationId` and `cwd`, or undefined if
 * invalid, missing, or escaping its session directory via a symlink.
 */
export function readPiTranscript(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): ParsedTranscript | undefined {
  const file = resolveRealPiFile(conversationId, cwd, options);
  if (!file) return undefined;
  try {
    return parsePiTranscript(readFileSync(file, "utf8"));
  } catch {
    return undefined;
  }
}

/** `TurnReader` for pi conversations. */
export function piTurnReader(
  conversationId: string,
  cwd: string | undefined,
  options: TranscriptReaderOptions = {},
): TurnReader {
  const merged = (override?: TranscriptReaderOptions): TranscriptReaderOptions => ({
    ...options,
    ...override,
  });
  const pollTerminalAnswer = createTerminalPoller(
    () => resolveRealPiFile(conversationId, cwd, options),
    createPiParser,
  );
  return {
    read: () => readPiTranscript(conversationId, cwd, options),
    readAnswer: (since, answerOptions) =>
      readTurnAnswerWith(
        () => readPiTranscript(conversationId, cwd, merged(answerOptions)),
        since,
        answerOptions,
      ),
    pollTerminalAnswer,
  };
}
