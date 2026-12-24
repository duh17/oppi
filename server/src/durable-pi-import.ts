/**
 * Durable import of a Pi session file: the current branch of a Pi session JSONL becomes finished
 * entries of a durable conversation, so the session shows the same history and its next message
 * continues it. Nothing runs: no model call, no tool, and the file is only read.
 *
 * Pi's own readers decide what each entry is to the model (`migrateSessionEntries`,
 * `sessionEntryToContextMessages`, `convertToLlm`); this module places the result as the entries
 * pi-durable writes for a turn:
 *
 * | Pi entry | Durable entry |
 * | --- | --- |
 * | `message` user, assistant, toolResult | `pi.user`, `pi.assistant`, `pi.tool-result`, message as recorded (provider, model, usage, details) |
 * | `message` bashExecution, custom; `custom_message`; `branch_summary` | `oppi.context-note`: the user-role text Pi sends the model, shown as classic shows the entry (`noteData`) |
 * | `compaction` | `pi.compaction` with Pi's summary text, its context starting at the first kept entry |
 * | `context_edit` | `oppi.context-edit`: the same omit or replace of an imported entry's model messages |
 * | `message` system, a compaction's system checkpoint | dropped: the durable session renders its own prompt and tools |
 * | `model_change`, `thinking_level_change` | dropped: answers keep their model; the branch's last model is `model` |
 * | `custom`, `label`, `session_info`, `usage` | dropped: Pi extension state, bookmarks, the name (read separately), billing |
 *
 * Entries off the current branch are not imported: Pi resumes the branch its last entry is on.
 * As Pi reads a file, a line that is not a JSON entry (a write cut short) is skipped.
 */
import type { Message } from "@earendil-works/pi-ai";
import {
  convertToLlm,
  migrateSessionEntries,
  sessionEntryToContextMessages,
  type FileEntry,
  type SessionEntry,
} from "@earendil-works/pi-coding-agent";
import {
  AssistantEntry,
  CompactionEntry,
  ToolResultEntry,
  UserEntry,
  type ContextEdit,
  type ConversationId,
  type EntryDraft,
  type EntryId,
  type Tx,
} from "@earendil-works/pi-durable";

import { DURABLE_PI_IMPORT_REQUEST_ID_PREFIX } from "./durable-request-ids.js";
import { CONTEXT_NOTE_ENTRY_KIND, type TranscriptCard } from "./shared/transcript-card.js";
import { HttpStatusError } from "./shared/http-status-error.js";
import {
  buildEntryPath,
  projectVisibleCustomMessage,
  type SessionEntry as TraceSessionEntry,
} from "./trace.js";

/** A Pi context edit, carried over: it changes what the model sees of an earlier entry, and shows nothing. */
export const CONTEXT_EDIT_ENTRY_KIND = "oppi.context-edit";

/** The largest Pi session file a durable import reads: the whole branch is held and committed at once. */
export const MAX_PI_IMPORT_FILE_BYTES = 64 * 1024 * 1024;

type AgentMessage = ReturnType<typeof sessionEntryToContextMessages>[number];

/** One durable entry to append. A number names an earlier step of the same history. */
export interface PiHistoryStep {
  kind: string;
  model?: Message[];
  /**
   * A tool result's diagnostics, a compaction's trigger, or how a context note shows
   * (`entryDisplay`): hidden, or as a card.
   */
  data?:
    | { diagnostics: [] }
    | { reason: "threshold" }
    | { display: false }
    | { card: Omit<TranscriptCard, "output"> };
  /** A compaction's first kept step, or "self" when it keeps none. */
  head?: number | "self";
  /** A context edit: the step whose messages the model sees replaced, or omitted without `messages`. */
  edit?: { step: number; messages?: Message[] };
}

export interface PiSessionHistory {
  /** The id in the file's header: one import per Pi session. */
  sessionId: string;
  steps: PiHistoryStep[];
  /** The current branch's last model (`provider/model`), as Pi's `buildSessionContext` restores it. */
  model?: string;
}

/** The file is not a Pi session this import can read; the message says where. */
export class PiSessionFileError extends Error {}

const ROLE_KINDS: Record<string, string> = {
  user: UserEntry.kind,
  assistant: AssistantEntry.kind,
  toolResult: ToolResultEntry.kind,
};

/**
 * The durable entries of a Pi session JSONL's current branch, oldest first. Skips a line that is
 * not a JSON entry, as Pi does; refuses a file without a session header and a message a provider
 * could not read.
 */
export function readPiSessionHistory(content: string): PiSessionHistory {
  const entries: FileEntry[] = [];
  const lineOf = new Map<FileEntry, number>();
  for (const [index, line] of content.split("\n").entries()) {
    if (!line.trim()) continue;
    let entry: unknown;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    if (!isRecord(entry) || typeof entry.type !== "string") continue;
    entries.push(entry as unknown as FileEntry);
    lineOf.set(entry as unknown as FileEntry, index + 1);
  }
  const header = entries[0];
  if (header?.type !== "session" || typeof header.id !== "string" || header.id === "")
    throw new PiSessionFileError("the first line is not a Pi session header");
  // Older versions upgrade in memory, as Pi does on open; the file is never written.
  migrateSessionEntries(entries);
  const path = buildEntryPath(entries.slice(1) as SessionEntry[]);

  const steps: PiHistoryStep[] = [];
  /** Pi entry id → its step and the messages Pi projects from it, for later edits. */
  const imported = new Map<string, { step: number; messages: AgentMessage[] }>();
  /** Steps before each path position, so a compaction finds the first step it keeps. */
  const stepsBefore: number[] = [];
  /** Pi's `getSessionContextSettings`: the last model change or answer on the branch names it. */
  let model: { provider: unknown; modelId: unknown } | undefined;
  for (const [position, entry] of path.entries()) {
    stepsBefore.push(steps.length);
    const message: unknown = entry.type === "message" ? entry.message : undefined;
    if (entry.type === "model_change") model = { provider: entry.provider, modelId: entry.modelId };
    else if (isRecord(message) && message.role === "assistant")
      model = { provider: message.provider, modelId: message.model };
    const line = lineOf.get(entry) ?? 0;
    const timestamp = Date.parse(entry.timestamp) || 0;
    if (entry.type === "context_edit") {
      const target = imported.get(entry.targetId);
      if (!target) continue;
      const replacement = entry.replacement;
      steps.push({
        kind: CONTEXT_EDIT_ENTRY_KIND,
        edit: {
          step: target.step,
          ...(replacement === null
            ? {}
            : {
                messages: llmMessages(
                  target.messages.map((message) => withContent(message, replacement.content)),
                  timestamp,
                  line,
                ),
              }),
        },
      });
      continue;
    }
    if (
      entry.type === "message" &&
      (!isRecord(entry.message) || typeof entry.message.role !== "string")
    )
      throw new PiSessionFileError(`line ${line}: a message entry without a message`);
    const projected = sessionEntryToContextMessages(entry).filter(
      (message) => message.role !== "system",
    );
    const messages = llmMessages(projected, timestamp, line);
    if (!messages.length) continue;
    if (entry.type === "compaction") {
      const kept = path.findIndex((candidate) => candidate.id === entry.firstKeptEntryId);
      const first = kept >= 0 && kept < position ? stepsBefore[kept] : steps.length;
      steps.push({
        kind: CompactionEntry.kind,
        model: messages,
        // Pi does not record what started a compaction.
        data: { reason: "threshold" },
        head: first < steps.length ? first : "self",
      });
      continue;
    }
    const kind =
      entry.type === "message"
        ? (ROLE_KINDS[entry.message.role] ?? CONTEXT_NOTE_ENTRY_KIND)
        : CONTEXT_NOTE_ENTRY_KIND;
    imported.set(entry.id, { step: steps.length, messages: projected });
    steps.push({
      kind,
      model: messages,
      ...(kind === ToolResultEntry.kind ? { data: { diagnostics: [] } } : {}),
      ...(kind === CONTEXT_NOTE_ENTRY_KIND
        ? { data: noteData(entry, path[position - 1], timestamp) }
        : {}),
    });
  }
  return {
    sessionId: header.id,
    steps,
    ...(typeof model?.provider === "string" &&
    model.provider &&
    typeof model.modelId === "string" &&
    model.modelId
      ? { model: `${model.provider}/${model.modelId}` }
      : {}),
  };
}

/**
 * How a context note shows, as the classic trace shows the entry it came from
 * (`buildSessionContext` in `trace.ts`): a visible custom message as its card, a branch summary
 * as "Branch context", and the rest not at all: a custom message Pi hides (`display: false`) or
 * that repeats its extension's own entry, a `!` command's output, a custom-role message.
 */
function noteData(
  entry: SessionEntry,
  parent: SessionEntry | undefined,
  at: number,
): NonNullable<PiHistoryStep["data"]> {
  if (entry.type === "branch_summary" && entry.summary)
    return { card: { title: "Branch context", body: entry.summary, at } };
  const shown =
    entry.type === "custom_message"
      ? projectVisibleCustomMessage(
          entry as unknown as TraceSessionEntry,
          parent as unknown as TraceSessionEntry | undefined,
        )
      : null;
  if (!shown) return { display: false };
  const { kind: _kind, output: _output, ...card } = shown.presentation;
  return { card: { ...card, at } };
}

/**
 * Append `history` to the empty conversation `conversationId` in one commit. A history already
 * imported there writes nothing again; a conversation that has other entries is refused, since the
 * history would land after them.
 */
export async function appendPiSessionHistory(
  tx: Tx,
  conversationId: ConversationId,
  history: PiSessionHistory,
): Promise<void> {
  if (!history.steps.length) return;
  const requestId = `${DURABLE_PI_IMPORT_REQUEST_ID_PREFIX}${history.sessionId}`;
  if (await tx.submissionByRequest(conversationId, requestId)) return;
  if ((await tx.latestEntryId(conversationId)) !== undefined)
    throw new HttpStatusError(
      409,
      "The session already has messages; its Pi history was not imported",
    );
  const ids: EntryId[] = [];
  for (const step of history.steps) {
    const draft: EntryDraft = {
      kind: step.kind,
      ...(step.model ? { model: step.model } : {}),
      ...(step.data ? { data: step.data } : {}),
      ...(step.head === undefined ? {} : { head: step.head === "self" ? "self" : ids[step.head] }),
      ...(step.edit ? { edits: [contextEdit(ids[step.edit.step], step.edit.messages)] } : {}),
    };
    ids.push((await tx.appendEntry(conversationId, draft)).id);
  }
  await tx.createSubmission({
    conversationId,
    requestId,
    type: "write",
    status: "done",
    entry: ids[ids.length - 1],
  });
}

function contextEdit(target: EntryId, messages: Message[] | undefined): ContextEdit {
  return messages ? { target, action: "replace", messages } : { target, action: "omit" };
}

/** Pi's `projectContextEntry`: a replacement changes content only, as one text block for answers and results. */
function withContent(message: AgentMessage, content: unknown): AgentMessage {
  if (
    message.role !== "user" &&
    message.role !== "assistant" &&
    message.role !== "toolResult" &&
    message.role !== "custom"
  )
    return message;
  const blocks =
    (message.role === "assistant" || message.role === "toolResult") && typeof content === "string"
      ? [{ type: "text", text: content }]
      : content;
  return { ...message, content: blocks } as AgentMessage;
}

/**
 * What Pi sends the model for `messages`, each checked, with a timestamp, and with an answer's or
 * result's plain-string content as the one text block providers read.
 */
function llmMessages(messages: AgentMessage[], timestamp: number, line: number): Message[] {
  return convertToLlm(messages).map((original) => {
    let message = original;
    if (
      (message.role === "assistant" || message.role === "toolResult") &&
      typeof (message.content as unknown) === "string"
    )
      message = {
        ...message,
        content: [{ type: "text", text: message.content as unknown as string }],
      } as Message;
    checkMessage(message, line);
    return Number.isFinite(message.timestamp) ? message : { ...message, timestamp };
  });
}

function checkMessage(message: Message, line: number): void {
  const blocks = (content: unknown): boolean =>
    Array.isArray(content) &&
    content.every((block) => isRecord(block) && typeof block.type === "string");
  const refuse = (what: string): never => {
    throw new PiSessionFileError(`line ${line}: ${what}`);
  };
  switch (message.role) {
    case "user":
      if (typeof message.content !== "string" && !blocks(message.content))
        refuse("a user message without text or content blocks");
      return;
    case "assistant":
      if (!blocks(message.content)) refuse("an assistant message without content blocks");
      for (const block of message.content)
        if (
          block.type === "toolCall" &&
          (typeof block.id !== "string" ||
            typeof block.name !== "string" ||
            !isRecord(block.arguments))
        )
          refuse("a tool call without an id, name, or arguments");
      return;
    case "toolResult":
      if (typeof message.toolCallId !== "string" || !blocks(message.content))
        refuse("a tool result without a call id or content blocks");
      return;
    default:
      refuse(`a ${message.role} message`);
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
