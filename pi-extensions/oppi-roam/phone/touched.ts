// The files a chat's own edit and write calls touched: "This session" in the app's Git panel, and the count in its rows.
// Roam keeps no such list. A chat is read once from its start, by the person who has it open, then only what came since;
// kept are the paths and the entries that touched them, never what was written.

import { type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { collectFileMutations, type Entry, extractToolMutations, type JsonRecord, sessionFileDiff, toolCallsOf } from "../core/oppi.js";
import { BrowseFailure, failureResponse, type LocalMachine, phoneKeyOf, readWorkingFile, textsHeld } from "./browse.ts";
import { shown } from "./git.ts";
import { allowed, openSession, type OpenSession } from "./session.ts";

/** Entries in one read: a chat that goes on meanwhile waits some milliseconds at most. */
const READ = 32;
/** Chats kept, those not asked for longest go first; and paths told with a session, as an Oppi server tells them. */
const CHATS_MAX = 500;
const PATHS_TOLD = 100;
/** The largest file whose diff is made here, as on an Oppi server; and its lines, which are what a diff takes time for. */
const FILE_MAX = 10 * 1024 * 1024;
const LINES_MAX = 300_000;

type Touched = {
  through: number;
  calls: number;
  compactions: number;
  /** By path as the agent wrote it: the entries that touched it, 0 for a script's call, whose text isn't kept whole. */
  readonly paths: Map<string, Set<number>>;
};
/** By conversation. Who may see it is not kept: `touchedIn` reads the chat for its person at least once. */
const chats = new Map<string, Touched>();
/** What each person's own chats told: seeing a session's row doesn't mean being let in to its conversation. */
const told = new Map<string, JsonRecord>();

function keep<T>(map: Map<string, T>, key: string, value: T): T {
  map.delete(key);
  map.set(key, value);
  if (map.size > CHATS_MAX) map.delete(map.keys().next().value!);
  return value;
}
const toldTo = ({ principal }: Pick<Ctx, "principal">, id: string) => `${(principal as { person?: string }).person} ${id}`;

function add(touched: Touched, entries: readonly Entry[]): void {
  const note = (entry: number, name: string, args: unknown) => {
    const mutations = extractToolMutations(name, args);
    if (mutations.length > 0) touched.calls += 1;
    for (const { path } of mutations) if (path) touched.paths.set(path, (touched.paths.get(path) ?? new Set()).add(entry));
  };
  for (const entry of entries) {
    // Another request may have read it meanwhile.
    if (entry.id <= touched.through) continue;
    touched.through = entry.id;
    if (entry.kind === "pi.compaction") touched.compactions += 1;
    for (const message of entry.model ?? []) {
      if (message.role === "assistant") for (const { name, args } of toolCallsOf(message)) note(entry.id, name, args);
      // What a script called stands in its result: names, and the file each acted on.
      const { calls } = (message.role === "toolResult" && (message.details as { calls?: unknown })) || {};
      if (Array.isArray(calls))
        for (const { name, subject } of calls as { name?: unknown; subject?: { path?: unknown } }[])
          if (name === "edit" || name === "write") note(0, "write", { path: subject?.path });
    }
  }
}

/** What the chat touched until now. */
export async function touchedIn({ session, conversation, feed }: OpenSession, ctx: Ctx): Promise<Touched> {
  const read = allowed(withTicks(feed, "read"), "read it");
  const key = `${session}.${conversation}`;
  const touched = keep(chats, key, chats.get(key) ?? { through: 0, calls: 0, compactions: 0, paths: new Map() });
  for (let more = true; more; ) {
    const page = await read.entries({ minEntry: (touched.through + 1) as never, order: "ascending", limit: READ }, ctx);
    add(touched, page.items as Entry[]);
    more = page.more;
  }
  return touched;
}

/** Reads what chat `open` touched and keeps it for this person's rows; whether that is news. */
export async function tellTouched(open: OpenSession, ctx: Ctx): Promise<boolean> {
  const { calls, compactions, paths } = await touchedIn(open, ctx);
  const changedFiles = [...paths.keys()].slice(0, PATHS_TOLD);
  const over = paths.size - changedFiles.length;
  const stats = {
    mutatingToolCalls: calls,
    ...(compactions ? { compactionCount: compactions } : {}),
    filesChanged: paths.size,
    changedFiles,
    ...(over ? { changedFilesOverflow: over } : {}),
  };
  const key = toldTo(ctx, open.id);
  const news = calls + compactions > 0 && JSON.stringify(told.get(key)) !== JSON.stringify(stats);
  if (news) keep(told, key, stats);
  return news;
}

/** What this person's chat `id` touched as far as it was told, for its row. Left out until then: the app keeps what it has. */
export function lastTouched(ctx: Pick<Ctx, "principal">, id: string): JsonRecord {
  const changeStats = told.get(toldTo(ctx, id));
  return changeStats ? { changeStats } : {};
}

export const dropTouched = (ctx: Pick<Ctx, "principal">, id: string): boolean => told.delete(toldTo(ctx, id));

/** `GET …/sessions/:session/changes`: every file the chat touched. */
export async function sessionChanges({ params }: HttpRequest, ctx: Ctx): Promise<JsonRecord> {
  const { paths } = await touchedIn(await openSession(ctx, params.session ?? ""), ctx);
  return {
    workspaceId: params.workspace,
    sessionId: params.session,
    files: [...paths.keys()].map((path) => ({ path })),
    changedFileCount: paths.size,
    changedFilesOverflow: 0,
  };
}

/** `GET …/sessions/:session/diff`: what the chat's own calls made of a file. Without an answer the app shows Git's diff. */
export async function sessionDiff({ params, query }: HttpRequest, port: number, ctx: Ctx, local: LocalMachine): Promise<JsonRecord | HttpResponse> {
  let letGo = () => {};
  try {
    const open = await openSession(ctx, params.session ?? "");
    const path = query.get("path") ?? "";
    const ids = (await touchedIn(open, ctx)).paths.get(path);
    if (ids === undefined || ids.has(0)) throw new BrowseFailure(404, "No file mutations found for path");
    const read = allowed(withTicks(open.feed, "read"), "read it");
    const calls: ReturnType<typeof toolCallsOf> = [];
    for (const id of ids) {
      const page = await read.entries({ minEntry: id as never, maxEntry: id as never, limit: 1 }, ctx);
      for (const message of (page.items as Entry[])[0]?.model ?? []) calls.push(...toolCallsOf(message));
    }
    const mutations = collectFileMutations(calls.map(({ id, name, args }) => ({ type: "toolCall", id, tool: name, args })), path);
    letGo = await textsHeld.acquire(phoneKeyOf(ctx), ctx.abortSignal);
    const file = await readWorkingFile({ origin: "session", sessionId: open.id, path }, FILE_MAX, port, ctx, local);
    if (file === null) throw new BrowseFailure(404, "Current file not found");
    if (file.size > FILE_MAX) throw new BrowseFailure(413, "Current file too large (max 10MB)");
    const currentText = file.bytes.toString("utf8");
    if (currentText.split("\n", LINES_MAX + 1).length > LINES_MAX) throw new BrowseFailure(413, "Current file has too many lines");
    const diff = sessionFileDiff({ workspaceId: params.workspace ?? "", sessionId: open.id, path, mutations, currentText, maxText: FILE_MAX });
    if (diff === null) throw new BrowseFailure(413, "Too much changed to rebuild this file's diff");
    return shown(diff);
  } catch (error) {
    return failureResponse(error);
  } finally {
    letGo();
  }
}
