// Pages of a chat's history: `older` before an entry, `newer` after one. The entry may lie anywhere in the chat, so an
// app that jumps far back can read around the place and on from there, both ways, instead of all that lies between.

import { type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { type Entry, type EntryView, type JsonRecord, parseConversationStreamOlder } from "../core/oppi.js";
import { allowed, type OpenSession } from "./session.ts";

/** Entries Roam gives in one read, and a page has unless the app asks for more. */
export const READ = 100;
/** Entries in one page at most, as Oppi's server; with whole tool outputs no more than `READ`. */
export const PAGE_MAX = 500;
/** A page's weight, but for a single entry that weighs more: the app closes a chat for good at a frame over 16 MiB. */
export const PAGE_BYTES = 4 * 1024 * 1024;

type Asked = {
  /** How many entries the page may have. */
  readonly longest: number;
  /** Entries as the app gets them. */
  show(entries: readonly Entry[]): Promise<readonly EntryView[]>;
};

/**
 * The page `frame` asks for, newest last, and whether there is more that way. `newer` with `afterEntryId` is `older`'s
 * other way, which Oppi's own server doesn't have. A page too heavy has fewer entries, those nearest the one asked from.
 */
export async function historyPage(feed: OpenSession["feed"], frame: JsonRecord, { longest, show }: Asked, ctx: Ctx): Promise<{ entries: EntryView[]; more: boolean }> {
  const read = allowed(withTicks(feed, "read"), "read it");
  const newer = frame.type === "newer";
  const parsed = parseConversationStreamOlder(newer ? { ...frame, beforeEntryId: frame.afterEntryId } : frame);
  if (!parsed.ok) throw new Error(parsed.error);
  const { beforeEntryId: at, limit = READ } = parsed.message;
  const wanted = Math.min(limit, longest);
  let from = newer ? at + 1 : at - 1;
  /** The nearest first. */
  const entries: EntryView[] = [];
  let bytes = 0;
  let more = from >= 1;
  reading: while (more && entries.length < wanted) {
    const bounds = newer ? { minEntry: from as never, order: "ascending" as const } : { maxEntry: from as never, order: "descending" as const };
    const page = await read.entries({ ...bounds, limit: Math.min(READ, wanted - entries.length) }, ctx);
    const shown = await show(page.items as Entry[]);
    for (const entry of newer ? shown : shown.toReversed()) {
      bytes += Buffer.byteLength(JSON.stringify(entry));
      if (bytes > PAGE_BYTES && entries.length > 0) break reading;
      entries.push(entry);
      from = newer ? entry.id + 1 : entry.id - 1;
    }
    more = page.more && shown.length > 0;
  }
  return { entries: newer ? entries : entries.reverse(), more };
}
