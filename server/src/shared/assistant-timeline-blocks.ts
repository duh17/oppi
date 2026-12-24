/** Which rows an assistant message becomes and what each is called. Imports no server machinery: the Pi Roam plugin bundles it. */
import { asRecord } from "./json-shape.js";

/** The part of a Pi message this reads. */
type MessageContent = { content?: unknown };

export interface CanonicalBlockIdInput {
  entryId: string;
  kind: "text" | "thinking" | "tool" | "boundary";
  contentIndex: number;
  toolCallId?: string;
  /** True when the persisted assistant content is a bare string, not an array. */
  stringContent?: boolean;
}

/**
 * Server-owned rendered-block IDs. Trace and final live projection must call
 * this helper so Apple can upsert by exact identity.
 */
export function canonicalAssistantBlockId(input: CanonicalBlockIdInput): string | undefined {
  switch (input.kind) {
    case "text":
      return input.stringContent === true
        ? input.entryId
        : `${input.entryId}-text-${input.contentIndex}`;
    case "thinking":
      return `${input.entryId}-think-${input.contentIndex}`;
    case "tool":
      return input.toolCallId && input.toolCallId.length > 0
        ? input.toolCallId
        : `${input.entryId}-tool-${input.contentIndex}`;
    case "boundary":
      return undefined;
  }
}

export function joinAssistantTextBlocks(parts: readonly string[]): string {
  let joined = "";
  // Read instead of `joined`, whose every read copies the text joined so far.
  let last = "";
  for (const part of parts) {
    if (part.length === 0) {
      continue;
    }
    if (last.length > 0 && !/\s/u.test(last.at(-1) ?? "") && !/^\s/u.test(part)) {
      // Pi may emit one assistant message as adjacent text content blocks.
      // Preserve authored whitespace, but insert a conservative block boundary
      // when omission would concatenate Markdown tokens such as a following heading.
      joined += "\n\n";
    }
    joined += part;
    last = part;
  }
  return joined;
}

export type AssistantContentProjection =
  | { kind: "text"; text: string; contentIndex: number }
  | { kind: "boundary"; block: Record<string, unknown>; contentIndex: number };

/**
 * Project one assistant message into ordered adjacent text runs and structural
 * boundaries. Thinking, tools, media, malformed records, and future block types
 * all end the current run; only adjacent text/output_text blocks may join.
 */
export function projectAssistantContentRuns(message: MessageContent): AssistantContentProjection[] {
  const content = message.content;
  if (typeof content === "string") {
    return content.length > 0 ? [{ kind: "text", text: content, contentIndex: 0 }] : [];
  }
  if (!Array.isArray(content)) {
    return [];
  }

  const projected: AssistantContentProjection[] = [];
  let pendingTextParts: string[] = [];
  let pendingTextContentIndex = 0;

  const flushText = (): void => {
    const text = joinAssistantTextBlocks(pendingTextParts);
    if (text.length > 0) {
      projected.push({ kind: "text", text, contentIndex: pendingTextContentIndex });
    }
    pendingTextParts = [];
  };

  for (const [contentIndex, part] of (content as unknown[]).entries()) {
    const block = asRecord(part);
    const isText =
      block !== undefined &&
      (block.type === "text" || block.type === "output_text") &&
      typeof block.text === "string";
    if (isText) {
      if (pendingTextParts.length === 0) {
        pendingTextContentIndex = contentIndex;
      }
      pendingTextParts.push(block.text as string);
      continue;
    }

    flushText();
    projected.push({
      kind: "boundary",
      block: block ?? { type: "invalid" },
      contentIndex,
    });
  }
  flushText();
  return projected;
}

export type AssistantTimelineBlock =
  | { kind: "text"; id: string; contentIndex: number; text: string }
  | { kind: "thinking"; id: string; contentIndex: number; thinking: string }
  | {
      kind: "tool";
      id: string;
      contentIndex: number;
      toolCallId?: string;
      block: Record<string, unknown>;
    }
  | { kind: "boundary"; contentIndex: number; block: Record<string, unknown> };

/**
 * The one rule for which rows an assistant message becomes and what each row
 * is called. The live stream (`message_end`), history pages (`trace.ts`), and
 * Session Outline all use it, for SDK and durable sessions alike, so an ID one
 * of them hands the app names a row the others show; an outline tap on an ID
 * the timeline never emitted jumps nowhere. Empty (encrypted) thinking, media,
 * and unknown blocks are boundaries: no row, but they split text runs and
 * keep their content index.
 */
export function projectAssistantTimelineBlocks(
  message: MessageContent,
  entryId: string,
): AssistantTimelineBlock[] {
  const stringContent = typeof message.content === "string";
  return projectAssistantContentRuns(message).map((part): AssistantTimelineBlock => {
    const { contentIndex } = part;
    if (part.kind === "text") {
      const id =
        canonicalAssistantBlockId({ entryId, kind: "text", contentIndex, stringContent }) ??
        entryId;
      return { kind: "text", id, contentIndex, text: part.text };
    }

    const block = part.block;
    if (
      block.type === "thinking" &&
      typeof block.thinking === "string" &&
      block.thinking.length > 0
    ) {
      const id =
        canonicalAssistantBlockId({ entryId, kind: "thinking", contentIndex }) ??
        `${entryId}-think-${contentIndex}`;
      return { kind: "thinking", id, contentIndex, thinking: block.thinking };
    }

    if (block.type === "toolCall") {
      const toolCallId = typeof block.id === "string" && block.id.length > 0 ? block.id : undefined;
      const id =
        canonicalAssistantBlockId({ entryId, kind: "tool", contentIndex, toolCallId }) ??
        `${entryId}-tool-${contentIndex}`;
      return { kind: "tool", id, contentIndex, ...(toolCallId ? { toolCallId } : {}), block };
    }

    return { kind: "boundary", contentIndex, block };
  });
}
