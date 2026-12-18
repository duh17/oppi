import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  type ConversationId,
  type EntryId,
  type Harness,
  InboxDoc,
  type InboxState,
  type SubmissionId,
  type Tx,
} from "@earendil-works/pi-durable";
import { DurableInputCards, sanitizeTranscriptCard, type TranscriptCard } from "./durable-ui.js";

/** A card as `sanitizeTranscriptCard` returns it. */
type InputCard = TranscriptCard & { kind: "custom" };

type InputCards = {
  entries: Map<EntryId, InputCard>;
  submissions: Set<SubmissionId>;
};

/** Resolve metadata and receipts on the same mutation line. Also used by queue
 * edits: generated inputs are not user-editable messages and retain their IDs.
 */
export async function resolveDurableInputCards(tx: Tx, id: ConversationId): Promise<InputCards> {
  const entries = new Map<EntryId, InputCard>();
  const submissions = new Set<SubmissionId>();
  const metadata = await tx.doc(DurableInputCards, id);
  for (const [requestId, value] of Object.entries(metadata.requests)) {
    const card = sanitizeTranscriptCard(value);
    if (!card) continue;
    const receipt = await tx.submissionByRequest(id, requestId);
    if (receipt?.type !== "input") continue;
    submissions.add(receipt.id);
    if (receipt.entry !== undefined) entries.set(receipt.entry, card);
  }
  return { entries, submissions };
}

/** The inbox's items (a copy) and the generated inputs among them. Cards and inbox membership share one
 * mutation line: a generated report admitted after the card read must not flash as user input.
 */
export async function resolveQueuedInputs(
  tx: Tx,
  id: ConversationId,
): Promise<{ items: InboxState["items"]; generated: Set<SubmissionId> }> {
  const { submissions: generated } = await resolveDurableInputCards(tx, id);
  const inbox = await tx.doc(InboxDoc, id);
  return { items: JSON.parse(JSON.stringify(inbox.items)) as InboxState["items"], generated };
}

/** Resolve presentation by receipt identity, never input text or extension name.
 * History reads neither create documents nor resume the scheduler. Inherited
 * entries use their original conversation's metadata.
 */
export async function readDurableInputCards(
  harness: Harness,
  ids: Iterable<ConversationId>,
): Promise<InputCards> {
  const entries = new Map<EntryId, InputCard>();
  const submissions = new Set<SubmissionId>();
  for (const id of new Set(ids)) {
    // Existence only: do not capture metadata outside the receipt transaction.
    if (!(await harness.snapshot(DurableInputCards, id, context))) continue;
    const resolved = await harness.commit((tx) => resolveDurableInputCards(tx, id), context);
    for (const [entry, card] of resolved.entries) entries.set(entry, card);
    for (const submission of resolved.submissions) submissions.add(submission);
  }
  return { entries, submissions };
}

/**
 * The output of the card submitted under `requestId` in conversation `id`, once its input became
 * an entry, and whether its producer dropped earlier output; null before that, or when the card
 * has no output.
 */
export async function readDurableInputCardOutputByRequest(
  harness: Harness,
  id: ConversationId,
  requestId: string,
): Promise<{ output: string; truncated: boolean } | null> {
  const receipt = await harness.commit((tx) => tx.submissionByRequest(id, requestId), context);
  if (receipt?.type !== "input" || receipt.entry === undefined) return null;
  return cardOutput(harness, id, String(receipt.entry));
}

/** Read the explicitly advertised slice, scoped to the session's visible ancestry.
 * No background-job naming/text heuristics; no raw model prompt returned.
 */
export async function readDurableInputCardOutput(
  harness: Harness,
  id: ConversationId,
  entryId: string,
): Promise<{ output: string } | null> {
  const card = await cardOutput(harness, id, entryId);
  return card && { output: card.output };
}

async function cardOutput(
  harness: Harness,
  id: ConversationId,
  entryId: string,
): Promise<{ output: string; truncated: boolean } | null> {
  if (!/^[1-9]\d*$/.test(entryId) || !Number.isSafeInteger(Number(entryId))) return null;
  const conversation = await harness.conversation(id, context);
  if (!conversation) return null;
  const numericId = Number(entryId) as EntryId;
  const page = await conversation.entries(
    { minEntryId: numericId, maxEntryId: numericId },
    1,
    undefined,
    context,
  );
  const entry = page.items.find((item) => item.id === numericId);
  if (!entry) return null;
  const cards = await readDurableInputCards(harness, [entry.conversationId]);
  const output = cards.entries.get(entry.id)?.output;
  if (!output) return null;
  const message = entry.model?.[0];
  if (message?.role !== "user") return null;
  const text =
    typeof message.content === "string"
      ? message.content
      : message.content
          .filter((part) => part.type === "text")
          .map((part) => part.text)
          .join("\n");
  if (output.offset + output.length > text.length) return null;
  return {
    output: text.slice(output.offset, output.offset + output.length),
    truncated: output.truncated === true,
  };
}
