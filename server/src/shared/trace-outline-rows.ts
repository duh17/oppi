/**
 * Session Outline rows: entries in, rows out. Imports no server machinery, so the Pi Roam plugin bundles it too; what a
 * custom entry is called needs the server's renderers and is passed in.
 */
import { projectAssistantTimelineBlocks } from "./assistant-timeline-blocks.js";
import { asRecord } from "./json-shape.js";
import type { MobileRendererRegistry } from "./mobile-renderer.js";
import { resolveToolArguments } from "./tool-call-arguments.js";
import type { ToolInputPresentation, ToolOutputPresentation, ToolDisplay } from "./types.js";

export type TraceOutlineEntryKind =
  "user" | "assistant" | "thinking" | "tool" | "system" | "compaction" | "custom";

export interface TraceOutlineEntry {
  id: string;
  kind: TraceOutlineEntryKind;
  summary: string;
  timestamp: string;
  isMessage: boolean;
  isTool: boolean;
  passesAllFilter: boolean;
  isForkable?: boolean;
  tool?: string;
  isError?: boolean;
  args?: Record<string, unknown>;
  details?: unknown;
  display?: ToolDisplay;
  inputPresentation?: ToolInputPresentation;
  outputPresentation?: ToolOutputPresentation;
}

/** What a tool result's details say of its row; it survives the content's eviction. */
type ResultHints = {
  outputPresentation?: ToolOutputPresentation;
  server?: string;
  tool?: string;
};

/** A Pi session entry (`SessionEntry` in `trace.ts` fits), as far as a row needs it. */
export interface OutlineSourceEntry {
  type: string;
  id: string;
  parentId?: string | null;
  timestamp?: string;
  message?: {
    role: string;
    content: unknown;
    toolCallId?: string;
    toolName?: string;
    isError?: boolean;
    details?: unknown;
  };
  summary?: string;
  tokensBefore?: number;
  content?: unknown;
  display?: boolean;
  customType?: string;
  data?: unknown;
  /** Set once `message.details` are cut to what a row keeps (`TraceOutlineRows.retained`). */
  resultHints?: ResultHints;
}

/** A custom entry's words, by the server's renderers; undefined hides it. */
export type CustomEntryTitle = (entry: OutlineSourceEntry) => string | undefined;

const MAX_SUMMARY_CHARS = 160;
const MAX_OUTLINE_METADATA_BYTES = 64 * 1024;
const MAX_ROW_METADATA_BYTES = 8 * 1024;
type OutlineMetadataBudget = { remaining: number };

/** Half an emoji, as JSON writes it (a whole one stays a character). Swift refuses the whole answer for one. */
const LONE_SURROGATE = /(?:^|[^\\])(?:\\\\)*\\ud[89a-f][0-9a-f]{2}/;

function takeOutlineMetadata<T extends Record<string, unknown>>(
  value: T | undefined,
  budget: OutlineMetadataBudget,
): T | undefined {
  if (!value) return undefined;
  const json = JSON.stringify(value);
  const bytes = Buffer.byteLength(json, "utf8");
  if (bytes > MAX_ROW_METADATA_BYTES || bytes > budget.remaining) return undefined;
  if (LONE_SURROGATE.test(json)) return undefined;
  budget.remaining -= bytes;
  return value;
}

function outlineArguments(
  tool: string,
  args: Record<string, unknown> | undefined,
  registry: MobileRendererRegistry,
  budget: OutlineMetadataBudget,
): Record<string, unknown> | undefined {
  if (!args) return undefined;
  const fields = registry.inputPresentation(tool)?.fields ?? {};
  // The outline needs paths, commands, ranges and bounded edit pairs, never
  // fileContent/code blobs. Omitted metadata keeps the producer summary.
  const selected = Object.fromEntries(
    Object.entries(fields).flatMap(([key, fact]) =>
      ["filePath", "command", "lineOffset", "lineLimit", "edits"].includes(fact.role) &&
      args[key] !== undefined
        ? [[key, args[key]]]
        : [],
    ),
  );
  return Object.keys(selected).length ? takeOutlineMetadata(selected, budget) : undefined;
}
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

/** Outline rows of a conversation, entry by entry, oldest first: a result finds its call's earlier row. */
export class TraceOutlineRows {
  readonly entries: TraceOutlineEntry[] = [];
  private readonly toolRowsByCallId = new Map<string, TraceOutlineEntry>();
  /**
   * Bounds retained details and optional response args of the whole outline together, not merely each row in a
   * potentially very long session.
   */
  private readonly metadataBudget: OutlineMetadataBudget = {
    remaining: MAX_OUTLINE_METADATA_BYTES,
  };
  private readonly mobileRenderers: MobileRendererRegistry;
  private readonly customTitle: CustomEntryTitle | undefined;

  constructor(options: {
    mobileRenderers: MobileRendererRegistry;
    customTitle?: CustomEntryTitle;
  }) {
    this.mobileRenderers = options.mobileRenderers;
    this.customTitle = options.customTitle;
  }

  /** A tool result without its text, and with only the details its row may keep. */
  retained(entry: OutlineSourceEntry): OutlineSourceEntry {
    const { message } = entry;
    if (!message) return entry;
    const { hints, details } = retainResultDetails(
      asRecord(message.details),
      this.metadataBudget,
      this.mobileRenderers,
    );
    return { ...entry, resultHints: hints, message: { ...message, content: "", details } };
  }

  add(original: OutlineSourceEntry): void {
    const { message, resultHints } = original;
    projectEntry(
      message?.role === "toolResult" && !resultHints ? this.retained(original) : original,
      this.entries,
      this.toolRowsByCallId,
      this.mobileRenderers,
      this.metadataBudget,
      this.customTitle,
    );
  }
}

function retainResultDetails(
  details: Record<string, unknown> | undefined,
  budget: OutlineMetadataBudget,
  registry: MobileRendererRegistry,
): {
  hints: ResultHints;
  details: Record<string, unknown> | undefined;
} {
  // Only the registry interprets content overrides; no declaration means an
  // untrusted result cannot grant setting authority. Projection attaches it.
  const hints = {
    outputPresentation: registry.outputPresentationOverride(details),
    server: boundedDisplayLabel(details?.server),
    tool: boundedDisplayLabel(details?.tool),
  };
  const selected = details && {
    ...(typeof details.patch === "string" ? { patch: details.patch } : {}),
    ...(typeof details.diff === "string" ? { diff: details.diff } : {}),
    ...(details.kind === "audio_presentation" ? { kind: details.kind, audio: details.audio } : {}),
    ...(details.image ? { image: details.image } : {}),
    ...(Array.isArray(details.media) ? { media: details.media } : {}),
  };
  return {
    hints,
    details:
      selected && Object.keys(selected).length ? takeOutlineMetadata(selected, budget) : undefined,
  };
}

function boundedDisplayLabel(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  return boundedText(value);
}

function boundedText(value: string): string {
  const text =
    value.length > MAX_SUMMARY_CHARS ? value.slice(0, MAX_SUMMARY_CHARS - 1) + "…" : value;
  // Copy the small value: a sliced prefix must not pin a huge details string.
  return Buffer.from(text, "utf8").toString("utf8");
}

function projectEntry(
  entry: OutlineSourceEntry,
  entries: TraceOutlineEntry[],
  toolRowsByCallId: Map<string, TraceOutlineEntry>,
  mobileRenderers: MobileRendererRegistry,
  metadataBudget: OutlineMetadataBudget,
  customTitle: CustomEntryTitle | undefined,
): void {
  if (typeof entry.id !== "string" || entry.id.length === 0) return;

  const timestamp = entry.timestamp ?? "";

  switch (entry.type) {
    case "message":
      projectMessageEntry(
        entry,
        entries,
        toolRowsByCallId,
        timestamp,
        mobileRenderers,
        metadataBudget,
      );
      return;

    case "compaction":
      entries.push({
        id: entry.id,
        kind: "compaction",
        summary:
          typeof entry.tokensBefore === "number"
            ? `Context compacted (${entry.tokensBefore.toLocaleString()} tokens)`
            : "Context compacted",
        timestamp,
        isMessage: false,
        isTool: false,
        passesAllFilter: true,
      });
      return;

    case "branch_summary": {
      const summary = previewText(String(entry.summary || ""));
      if (!summary) return;
      entries.push({
        id: entry.id,
        kind: "system",
        summary: `Branch context: ${summary}`,
        timestamp,
        isMessage: false,
        isTool: false,
        passesAllFilter: true,
      });
      return;
    }

    case "custom_message": {
      if (entry.display === false) return;
      const summary = previewText(extractText(entry.content));
      if (!summary) return;
      entries.push({
        id: entry.id,
        kind: "custom",
        summary,
        timestamp,
        isMessage: false,
        isTool: false,
        passesAllFilter: true,
      });
      return;
    }

    case "custom": {
      const summary = previewText(customTitle?.(entry) ?? "");
      if (!summary) return;
      entries.push({
        id: entry.id,
        kind: "custom",
        summary,
        timestamp,
        isMessage: false,
        isTool: false,
        passesAllFilter: true,
      });
      return;
    }

    default:
      return;
  }
}

function projectMessageEntry(
  entry: OutlineSourceEntry,
  entries: TraceOutlineEntry[],
  toolRowsByCallId: Map<string, TraceOutlineEntry>,
  timestamp: string,
  mobileRenderers: MobileRendererRegistry,
  metadataBudget: OutlineMetadataBudget,
): void {
  const message = entry.message;
  if (!message) return;

  switch (message.role) {
    case "user": {
      const summary = previewText(extractText(message.content));
      if (!summary) return;
      entries.push({
        id: entry.id,
        kind: "user",
        summary,
        timestamp,
        isMessage: true,
        isTool: false,
        passesAllFilter: true,
        isForkable: !UUID_RE.test(entry.id),
      });
      return;
    }

    case "assistant":
      projectAssistantEntry(
        entry,
        entries,
        toolRowsByCallId,
        timestamp,
        mobileRenderers,
        metadataBudget,
      );
      return;

    case "toolResult": {
      const toolCallId = message.toolCallId;
      if (!toolCallId) return;
      const row = toolRowsByCallId.get(toolCallId);
      if (row) {
        row.isError = message.isError === true;
        row.outputPresentation = mobileRenderers.outputPresentation(
          row.tool ?? "",
          entry.resultHints,
        );
        row.details = asRecord(message.details);
        row.display = mobileRenderers.toolDisplay(row.tool ?? "", undefined, entry.resultHints);
      }
      return;
    }

    case "bashExecution": {
      const summary = previewText(String((message as Record<string, unknown>).command || ""));
      if (!summary) return;
      entries.push({
        id: entry.id,
        kind: "tool",
        tool: "bash",
        args: outlineArguments(
          "bash",
          { command: String((message as Record<string, unknown>).command || "") },
          mobileRenderers,
          metadataBudget,
        ),
        inputPresentation: mobileRenderers.inputPresentation("bash"),
        outputPresentation: mobileRenderers.outputPresentation("bash"),
        summary: `$ ${summary}`,
        timestamp,
        isMessage: false,
        isTool: true,
        passesAllFilter: true,
      });
      return;
    }

    default:
      return;
  }
}

function projectAssistantEntry(
  entry: OutlineSourceEntry,
  entries: TraceOutlineEntry[],
  toolRowsByCallId: Map<string, TraceOutlineEntry>,
  timestamp: string,
  mobileRenderers: MobileRendererRegistry,
  metadataBudget: OutlineMetadataBudget,
): void {
  if (!entry.message) return;

  // Same rows and IDs as the timeline (`projectAssistantTimelineBlocks`), or
  // an outline tap targets a row the app does not have.
  for (const block of projectAssistantTimelineBlocks(entry.message, entry.id)) {
    if (block.kind === "text" || block.kind === "thinking") {
      const summary = previewText(block.kind === "text" ? block.text : block.thinking);
      if (!summary) continue;
      const isMessage = block.kind === "text";
      entries.push({
        id: block.id,
        kind: isMessage ? "assistant" : "thinking",
        summary,
        timestamp,
        isMessage,
        isTool: false,
        passesAllFilter: true,
      });
      continue;
    }

    if (block.kind === "tool") {
      const { id, block: record } = block;
      const tool = typeof record.name === "string" ? record.name : "unknown";
      const args = resolveToolArguments(record);
      const row: TraceOutlineEntry = {
        id,
        kind: "tool",
        tool,
        summary:
          previewText(
            mobileRenderers
              .renderCall(tool, args ?? {})
              ?.map((segment) => segment.text)
              .join("") ??
              (summarizeArgs(args ?? {}) ? `${tool}: ${summarizeArgs(args ?? {})}` : tool),
          ) ?? "",
        args: outlineArguments(tool, args, mobileRenderers, metadataBudget),
        display: mobileRenderers.toolDisplay(tool),
        inputPresentation: mobileRenderers.inputPresentation(tool),
        outputPresentation: mobileRenderers.outputPresentation(tool),
        timestamp,
        isMessage: false,
        isTool: true,
        passesAllFilter: true,
      };
      entries.push(row);
      toolRowsByCallId.set(id, row);
    }
  }
}

function isTextBlock(record: Record<string, unknown>): record is { type: string; text: string } {
  return (
    (record.type === "text" || record.type === "output_text") &&
    typeof record.text === "string" &&
    record.text.length > 0
  );
}

function extractText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";

  const parts: string[] = [];
  let chars = 0;
  for (const block of content) {
    const record = asRecord(block);
    if (!record || !isTextBlock(record)) continue;
    parts.push(record.text);
    chars += record.text.length;
    if (chars >= MAX_SUMMARY_CHARS * 2) break;
  }
  return parts.join(" ");
}

function previewText(rawText: string): string | undefined {
  const normalized = rawText.replace(/\s+/g, " ").trim();
  if (!normalized) return undefined;
  return boundedText(normalized);
}

function summarizeArgs(args: Record<string, unknown>): string {
  const parts: string[] = [];
  for (const [key, value] of Object.entries(args).slice(0, 4)) {
    parts.push(`${key}: ${previewText(String(value)) ?? ""}`.trim());
  }
  return previewText(parts.join(", ")) ?? "";
}
