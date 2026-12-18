/**
 * Rules over a durable conversation's entries that the conversation stream, the classic events, and
 * trace history share: which aborted attempts a retry hides, where a retry's evidence is, and the
 * cache-miss replay seed. Free of the trace and search readers in `durable-history.ts`, so the
 * on-device runtime (clients/apple/PiDeviceKit) runs them too.
 */
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  CompactionEntry,
  ResetEntry,
  type Conversation,
  type EntryId,
  type EntryRecord,
  type Harness,
} from "@earendil-works/pi-durable";
import {
  asCacheMissAssistantMessage,
  durableCacheMissHistory,
  replayCacheMissHistory,
  type CacheMissModelPriceSource,
  type CacheMissNotice,
  type CacheMissTrackerState,
} from "./cache-miss.js";

/** Hide only interrupted attempts whose SAME generation retries, never a user Stop.
 * A later assistant entry attributed to the same generation proves a retry even
 * if the user subsequently Stops it: hide earlier stubs, keep the latest Stop.
 * Otherwise a live non-abort-marked generation or completed/model-failed receipt
 * proves continuation; aborted/faulted/orphaned/unknown tasks stay visible.
 * Task attribution, not adjacency/text matching, also handles repeated crashes.
 * Shared by live projection, the conversation stream, and the durable history reader;
 * storage stays untouched. Callers pass `entries` holding the attempt's retry
 * when it lies past their window: see `readRetryEvidence`.
 */
export async function isRecoveredPartial(
  entry: EntryRecord,
  harness: Harness,
  entries: readonly EntryRecord[],
): Promise<boolean> {
  if (!isAbortedAttempt(entry)) return false;
  if (hasRetryEntry(entry, entries)) return true;
  const task = await harness.getTask(entry.byTaskId, context);
  if (!task || task.kind !== "pi.generation" || task.abortRequested) return false;
  return task.state.status !== "terminal" && task.state.status !== "completing"
    ? true
    : task.state.outcome.status === "completed" || task.state.outcome.status === "failed";
}

/** `entries` hold a later assistant entry of the attempt's own task: the part of the rule that needs no task record. */
export function hasRetryEntry(
  attempt: EntryRecord & { byTaskId: NonNullable<EntryRecord["byTaskId"]> },
  entries: readonly EntryRecord[],
): boolean {
  return entries.some(
    (later) =>
      later.id > attempt.id &&
      later.byTaskId === attempt.byTaskId &&
      later.model?.[0]?.role === "assistant",
  );
}

/**
 * Entries after `afterId`, oldest first, through the first assistant entry (or `maxEntryId`):
 * where the retry of an attempt that ended at or before `afterId` must be, since a
 * conversation runs one generation at a time. That entry is the bound: a reader never goes
 * past it, one 32-row page at a time, so a stopped attempt that never retried costs at most
 * the gap to the next answer.
 */
export async function readRetryEvidence(
  conversation: Conversation,
  afterId: number,
  maxEntryId?: number,
): Promise<EntryRecord[]> {
  const entries: EntryRecord[] = [];
  let cursor;
  do {
    const page = await conversation.entries(
      {
        minEntryId: (afterId + 1) as EntryId,
        ...(maxEntryId === undefined ? {} : { maxEntryId: maxEntryId as EntryId }),
        order: "ascending",
      },
      32,
      cursor,
      context,
    );
    for (const entry of page.items) {
      entries.push(entry);
      if (entry.model?.[0]?.role === "assistant") return entries;
    }
    cursor = page.next;
  } while (cursor !== undefined);
  return entries;
}

/**
 * Feed `entries` (oldest first, contiguous with what `tracker` saw) through `tracker`; the
 * notices of their answers by entry id.
 */
export function trackDurableCacheMisses(
  tracker: CacheMissTrackerState,
  entries: readonly EntryRecord[],
  models?: CacheMissModelPriceSource,
): Map<number, CacheMissNotice> {
  const { history, owners } = durableCacheMissHistory(entries);
  const notices = new Map<number, CacheMissNotice>();
  for (const { index, notice } of replayCacheMissHistory(tracker, history, models)) {
    const owner = owners[index];
    if (owner !== undefined) notices.set(owner, notice);
  }
  return notices;
}

/** Most entries `readCacheMissSeed` reads back. */
const CACHE_MISS_SEED_LIMIT = 200;

/**
 * The saved entries before `entryId` (oldest first) that leave a fresh tracker as a replay of
 * the whole history would: back to the newest answer that reported cache activity, or to the
 * newest compaction or reset. Usually one or two entries, so a page or a room starting at
 * `entryId` compares its first answer without reading the whole history. A provider that never
 * reports caching shows no notices, and its walk stops after `CACHE_MISS_SEED_LIMIT` entries.
 */
export async function readCacheMissSeed(
  conversation: Conversation,
  entryId: number,
): Promise<EntryRecord[]> {
  const seed: EntryRecord[] = [];
  let cursor;
  if (entryId > 1)
    do {
      const page = await conversation.entries(
        { maxEntryId: (entryId - 1) as EntryId },
        16,
        cursor,
        context,
      );
      for (const entry of page.items) {
        if (CompactionEntry.is(entry) || ResetEntry.is(entry)) return seed.reverse();
        seed.push(entry);
        const reportsCache = (entry.model ?? []).some((message) => {
          const usage = asCacheMissAssistantMessage(message)?.usage;
          return usage !== undefined && usage.cacheRead + usage.cacheWrite > 0;
        });
        if (reportsCache || seed.length >= CACHE_MISS_SEED_LIMIT) return seed.reverse();
      }
      cursor = page.next;
    } while (cursor !== undefined);
  return seed.reverse();
}

/** An aborted assistant entry a task committed: the only entries `isRecoveredPartial` may hide. */
export function isAbortedAttempt(
  entry: EntryRecord,
): entry is EntryRecord & { byTaskId: NonNullable<EntryRecord["byTaskId"]> } {
  const message = entry.model?.[0];
  return message?.role === "assistant" && message.stopReason === "aborted" && !!entry.byTaskId;
}

export function compactionSummary(entry: EntryRecord): string {
  const message = entry.model?.[0];
  if (message?.role !== "user") return "";
  const text =
    typeof message.content === "string"
      ? message.content
      : message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("");
  const wrapped = text.match(/<summary>\n?([\s\S]*?)\n?<\/summary>/);
  return (wrapped?.[1] ?? text).trim();
}
