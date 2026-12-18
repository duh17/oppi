/**
 * What a prompt stored beside its input: its content's fingerprint and how the queue shows it
 * (`RequestDisplay`), and the queue item of a queued input read from them. The conversation
 * stream's `pi.inbox` view and `get_queue` read it here; `DurableAgentController` writes it.
 * Free of the controller, so the on-device runtime (clients/apple/PiDeviceKit) reads it too; its
 * `node:crypto` is the host's there (build-bundle.ts maps it).
 */
import { createHash } from "node:crypto";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  defineDocFamily,
  type ConversationId,
  type Harness,
  type InboxState,
} from "@earendil-works/pi-durable";
import { canonicalJson } from "./canonical-json.js";
import type { ChatAttachmentRef, MessageQueueItem, PromptContextItem } from "./types.js";

/** SHA-256 of an input's content as key-sorted JSON: an identical replay, images included, matches. */
export function requestContentHash(content: unknown): string {
  return createHash("sha256").update(canonicalJson(content)).digest("hex");
}

// Submission records omit content after queued input withdrawal. Keep a fingerprint of it
// durable, so a later replay cannot silently change that input. The content itself lives in
// the inbox item while queued and the `pi.user` entry once placed; nothing reads a withdrawn
// input's content, so only its hash stays here (`hash` is empty when none was recorded).
export const RequestContent = defineDocFamily<{ hash: string; display?: string }, null>({
  kind: "oppi.request-content",
  version: 2,
  family: true,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ hash: "" }),
  // Version 1 kept the content JSON itself. Reads hash it; members are written once, so one
  // a version 1 wrote keeps its stored bytes.
  migrate: (value) => {
    const { content, display } = value as { content: string; display?: string };
    return {
      hash: content ? requestContentHash(JSON.parse(content)) : "",
      ...(display !== undefined ? { display } : {}),
    };
  },
  // One member per request, written once.
  checkpointWhen: () => false,
});

/** What the queue shows for an input instead of its model content. */
export interface RequestDisplay {
  message: string;
  attachments: ChatAttachmentRef[];
  /** Places from panes the input carries, as sent: the queue shows them as chips, and Stop
   *  stages them again when it brings the input back to the composer. */
  context?: PromptContextItem[];
  createdAt: number;
  kind?: string;
}

/** The display a prompt stored for `requestId`, if it gave one. */
export async function readRequestDisplay(
  harness: Harness,
  conversationId: ConversationId,
  requestId: string,
): Promise<RequestDisplay | undefined> {
  const metadata = await harness.snapshot(
    RequestContent,
    conversationId,
    requestId,
    BACKGROUND_CONTEXT,
  );
  return metadata?.display ? (JSON.parse(metadata.display) as RequestDisplay) : undefined;
}

/** A queued user input: an inbox item other than a write. */
export type QueuedInput = Exclude<InboxState["items"][number], { mode: "write" }>;

/**
 * How the queue shows a queued input: the display its prompt stored (an expanded Skill,
 * attachments), else the text of its content. `get_queue` and the conversation stream's
 * `pi.inbox` view both read it here.
 */
export async function readQueuedInput(
  harness: Harness,
  conversationId: ConversationId,
  item: QueuedInput,
): Promise<MessageQueueItem> {
  const receipt = await harness.submission(item.id, BACKGROUND_CONTEXT);
  const record = await receipt?.status(BACKGROUND_CONTEXT);
  const display = record?.requestId
    ? await readRequestDisplay(harness, conversationId, record.requestId)
    : undefined;
  const text =
    typeof item.content === "string"
      ? item.content
      : item.content.map((block) => (block.type === "text" ? block.text : "")).join("");
  return {
    id: String(item.id),
    message: display?.message ?? text,
    ...(display?.attachments?.length ? { attachments: display.attachments } : {}),
    ...(display?.context?.length ? { context: display.context } : {}),
    createdAt: display?.createdAt ?? 0,
  };
}
