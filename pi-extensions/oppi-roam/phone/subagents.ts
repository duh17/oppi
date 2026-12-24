// A session's subagents as a chat view (`oppi.subagents`), in Oppi's page vocabulary (`counts` row and per-state pages).
// Reads run as the signed-in person through Roam's API (never waking the session's worker), so who may open the session
// sees them; the app itself hides the details of a chat locked on the device.

import {
  type Ctx,
  idOf,
  isChordError,
  type NativeWatchable,
  NO_TIME,
  type RequestView,
  type SessionId,
  sessionOf,
  ThingsList,
  until,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import type { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import { AgentKind, type RunState, type SubagentRow } from "@earendil-works/pi-roam/v1/sessions";
import { archivedCrew } from "../archived/chat.ts";
import type { JsonRecord } from "../core/oppi.js";
import { openInbox, questionOf, waitingNow } from "../inbox/requests.ts";
import { Gone, isGone, keep, type Pace, type Page, refused } from "./follow.ts";
import type { Act, Acted, PhoneEntry } from "./part-pages.ts";
import { failureWords } from "./places.ts";
import { allowed, openSession, sessionAt } from "./session.ts";

export const SUBAGENTS = "oppi.subagents";

/** At most one page frame per second per watch while subagents churn; the last state always arrives. */
export const SUBAGENT_PACE: Pace = { quiet: 100, most: 1000 };

/** Rows shown in place under an open count before **Show all**. */
const INLINE_MAX = 8;
/** Rows per pushed page before **Load more**, staying well inside Oppi's 200-row / 64 KB budget. */
const PAGE_SIZE = 50;

export type SubagentState = "needs" | "working" | "failed" | "done";

type BucketMeta = {
  readonly id: SubagentState;
  readonly title: string;
  readonly tone: "warning" | "accent" | "danger" | "secondary";
};

const BUCKETS: readonly BucketMeta[] = [
  { id: "needs", title: "Needs you", tone: "warning" },
  { id: "working", title: "Working", tone: "accent" },
  { id: "failed", title: "Failed", tone: "danger" },
  { id: "done", title: "Done", tone: "secondary" },
];

/** What a busy subagent is doing right now, in plain words. */
export function stepWords(run: RunState): string {
  if (run.kind !== "busy" || run.work === undefined) return "Working";
  const { step } = run.work;
  switch (step.kind) {
    case "thinking":
      return "Thinking";
    case "compacting":
      return "Compacting";
    case "tools":
      return step.names.length > 0 ? `Running ${step.names.join(", ")}` : "Working";
    default:
      return "Working";
  }
}

/** Why a failed subagent stopped, whole (Roam's detail if given, else plain words for its reason code). */
export function failedWords(run: Extract<RunState, { readonly kind: "failed" }>): string {
  const detail = run.detail?.trim();
  if (detail) return detail;
  return failureWords(run.reason) ?? run.reason;
}

/** Classifies a single subagent into exactly one state; Needs you takes precedence over everything else. */
export function stateOf(row: SubagentRow, asking: ReadonlyMap<string, RequestView>): SubagentState {
  if (asking.has(row.conversation)) return "needs";
  if (row.run.kind === "busy") return "working";
  if (row.run.kind === "idle" && row.lastActivityAt === NO_TIME) return "working";
  if (row.run.kind === "failed") return "failed";
  return "done";
}

/** Groups active subagents into mutually exclusive buckets in display order. */
export function groupSubagents(
  rows: readonly SubagentRow[],
  asking: ReadonlyMap<string, RequestView>,
): Readonly<Record<SubagentState, readonly SubagentRow[]>> {
  const groups: Record<SubagentState, SubagentRow[]> = { needs: [], working: [], failed: [], done: [] };
  for (const row of rows) groups[stateOf(row, asking)].push(row);
  groups.needs.sort((a, b) => (asking.get(b.conversation)?.raisedAt ?? 0) - (asking.get(a.conversation)?.raisedAt ?? 0));
  groups.working.sort((a, b) => b.lastActivityAt - a.lastActivityAt);
  groups.failed.sort((a, b) => b.lastActivityAt - a.lastActivityAt);
  groups.done.sort((a, b) => b.lastActivityAt - a.lastActivityAt);
  return groups;
}

const rowId = (conversation: string) => `sub:${conversation}`;

const archiveAction = (conversation: string) => ({
  id: "archive",
  title: "Archive",
  symbol: "archivebox",
  fullSwipe: false,
  values: { conversation },
});

const restoreAction = (conversation: string) => ({
  id: "restore",
  title: "Restore",
  symbol: "arrow.clockwise",
  fullSwipe: false,
  values: { conversation },
});

const chatLink = (sessionId: string, conversation: string) => `oppi://session/${encodeURIComponent(`${sessionId}.${conversation}`)}`;

type RowOptions = {
  readonly sessionId: string;
  readonly canArchive: boolean;
  readonly asking: ReadonlyMap<string, RequestView>;
};

/** Draws one active subagent row for its state. */
function activeRow(row: SubagentRow, state: SubagentState, { sessionId, canArchive, asking }: RowOptions): JsonRecord {
  const link = chatLink(sessionId, row.conversation);
  const actions = canArchive ? { actions: [archiveAction(row.conversation)] } : {};
  if (state === "needs") {
    const view = asking.get(row.conversation);
    const question = view ? (questionOf(view)?.question ?? view.description) : undefined;
    return {
      kind: "item",
      id: rowId(row.conversation),
      title: row.name,
      ...(question ? { subtitle: question } : {}),
      link,
      ...actions,
    };
  }
  if (state === "working") {
    const startedAt = row.run.kind === "busy" && row.run.work && row.run.work.startedAt > 0 ? row.run.work.startedAt : undefined;
    return {
      kind: "item",
      id: rowId(row.conversation),
      title: row.name,
      subtitle: stepWords(row.run),
      ...(startedAt !== undefined ? { since: startedAt } : {}),
      link,
      ...actions,
    };
  }
  if (state === "failed" && row.run.kind === "failed") {
    return {
      kind: "item",
      id: rowId(row.conversation),
      title: row.name,
      subtitle: failedWords(row.run),
      link,
      ...actions,
    };
  }
  return {
    kind: "item",
    id: rowId(row.conversation),
    title: row.name,
    ...(row.run.kind === "stopped" ? { status: { text: "Stopped", tone: "secondary" } } : {}),
    ...(row.lastActivityAt > 0 ? { at: row.lastActivityAt } : {}),
    link,
    ...actions,
  };
}

function archivedRow(
  row: SubagentRow,
  { sessionId, canArchive }: { readonly sessionId: string; readonly canArchive: boolean },
): JsonRecord {
  const actions = canArchive ? { actions: [restoreAction(row.conversation)] } : {};
  return {
    kind: "item",
    id: rowId(row.conversation),
    title: row.name,
    link: chatLink(sessionId, row.conversation),
    ...(row.lastActivityAt > 0 ? { at: row.lastActivityAt } : {}),
    ...actions,
  };
}

const archivedSection = (count: number): JsonRecord => ({
  id: "archived",
  rows: [{ kind: "item", id: "archived", title: "Archived", subtitle: String(count), symbol: "archivebox", push: "archived" }],
});

/** Builds the main `list` page of `oppi.subagents`. Pure over the read lists. */
export function buildListPage(input: {
  readonly sessionId: string;
  readonly active: readonly SubagentRow[];
  readonly archivedCount: number;
  readonly asking: ReadonlyMap<string, RequestView>;
  readonly canArchive: boolean;
}): JsonRecord {
  const { sessionId, active, archivedCount, asking, canArchive } = input;
  if (active.length === 0) {
    return {
      title: "Subagents",
      // Without it the chat shows no way to them: a crew ends with all its subagents archived.
      ...(archivedCount > 0 ? { summary: { title: "Subagents", symbol: "person.2", subtitle: `${archivedCount} archived` } } : {}),
      sections: archivedCount > 0 ? [archivedSection(archivedCount)] : [],
    };
  }

  const groups = groupSubagents(active, asking);
  const onlyDone =
    groups.needs.length === 0 &&
    groups.working.length === 0 &&
    groups.failed.length === 0 &&
    groups.done.length > 0;

  if (onlyDone) {
    const count = groups.done.length;
    return {
      title: "Subagents",
      summary: {
        title: "Subagents",
        symbol: "person.2",
        subtitle: `${count} done`,
        tallies: [{ title: "Done", value: count, tone: "secondary" }],
      },
      sections: [
        {
          id: "subagents",
          rows: [
            {
              kind: "item",
              id: "done",
              title: count === 1 ? "1 subagent done" : `${count} subagents done`,
              symbol: "person.2",
              push: "done",
            },
          ],
        },
        ...(archivedCount > 0 ? [archivedSection(archivedCount)] : []),
      ],
    };
  }

  const options: RowOptions = { sessionId, canArchive, asking };
  const counts: JsonRecord[] = [];
  const tallies: JsonRecord[] = [];
  const closed: string[] = [];

  for (const { id, title, tone } of BUCKETS) {
    const bucket = groups[id];
    if (bucket.length === 0) continue;
    tallies.push({ title, value: bucket.length, tone });
    if (id === "done") {
      counts.push({ id, title, value: bucket.length, tone, push: "done" });
      continue;
    }
    const inline = bucket.slice(0, INLINE_MAX).map((row) => activeRow(row, id, options));
    if (id === "needs") closed.push(...inline.map((row) => String(row.id)));
    if (id === "working" && inline[0]) closed.push(String(inline[0].id));
    counts.push({
      id,
      title,
      value: bucket.length,
      tone,
      rows: inline,
      ...(bucket.length > INLINE_MAX ? { push: id } : {}),
    });
  }

  const fallback = tallies.map(({ title, value }) => `${value} ${String(title).toLowerCase()}`).join(", ");

  return {
    title: "Subagents",
    summary: {
      title: "Subagents",
      symbol: "person.2",
      tallies,
    },
    sections: [
      {
        id: "subagents",
        rows: [
          {
            kind: "counts",
            id: "states",
            ...(closed.length ? { closed } : {}),
            counts,
            fallback,
          },
        ],
      },
      ...(archivedCount > 0 ? [archivedSection(archivedCount)] : []),
    ],
  };
}

/** Builds a pushed page for one state (`needs`, `working`, `failed`, `done`) or `archived`, paginated from `from`. */
export function buildStatePage(input: {
  readonly sessionId: string;
  readonly state: SubagentState | "archived";
  readonly from: number;
  readonly rows: readonly SubagentRow[];
  readonly asking: ReadonlyMap<string, RequestView>;
  readonly canArchive: boolean;
}): JsonRecord {
  const { sessionId, state, from, rows, asking, canArchive } = input;
  const title = state === "archived" ? "Archived" : (BUCKETS.find(({ id }) => id === state)?.title ?? "Subagents");
  const list = state === "archived" ? rows : groupSubagents(rows, asking)[state];
  if (list.length === 0 && from === 0) {
    return {
      title,
      state: {
        kind: "empty",
        title: state === "archived" ? "No archived subagents" : `No ${title.toLowerCase()} subagents`,
        message: state === "archived" ? "Archived subagents show up here." : "Nothing is in this state right now.",
      },
      sections: [],
    };
  }
  const end = from + PAGE_SIZE;
  const slice = list
    .slice(from, end)
    .map((row) =>
      state === "archived"
        ? archivedRow(row, { sessionId, canArchive })
        : activeRow(row, state, { sessionId, canArchive, asking }),
    );
  const next = list.length > end ? `${state}/${end}` : undefined;
  return {
    title,
    sections: [
      {
        id: state,
        rows: slice,
        ...(next ? { more: { title: "Load more", page: next } } : {}),
      },
    ],
  };
}

/** Opens the session's server-side agent thing as the signed-in person; throws `Gone` when unknown, unreadable, or a subagent chat. */
async function openAgent(ctx: Ctx, sessionId: string) {
  if (sessionId.includes(".")) throw new Gone("Subagents have no subagents.");
  try {
    await sessionAt(ctx, sessionId);
    const session: SessionId = sessionOf(sessionId as WorkspaceId);
    const things = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
    const [row] = (await until(things.list, (list) => list.rows.length > 0, ctx)).rows;
    const thing = row && idOf(AgentKind, row);
    if (!thing) throw new Gone("This session has no agent.");
    return await ctx.get(AgentKind.contract, { workspace: session, thing });
  } catch (error) {
    if (isGone(error) || refused(error) || isChordError(error, "invalid") || isChordError(error, "gone")) throw new Gone();
    throw error;
  }
}

/** Open Inbox requests for `sessionId`, keyed by conversation key (newest first). */
async function askingIn(sessionId: string, inbox: Awaited<ReturnType<typeof openInbox>>, ctx: Ctx): Promise<Map<string, RequestView>> {
  const byConversation = new Map<string, RequestView>();
  for (const view of await waitingNow(inbox, ctx)) {
    if (view.conversation?.session !== sessionId) continue;
    if (!byConversation.has(view.conversation.key)) byConversation.set(view.conversation.key, view);
  }
  return byConversation;
}

const STATES: ReadonlySet<string> = new Set(["needs", "working", "failed", "done", "archived"]);

function parseSubPage(name: string): { readonly state: SubagentState | "archived"; readonly from: number } | undefined {
  const parts = name.split("/");
  if (parts.length > 2) return undefined;
  const [state = "", rawFrom] = parts;
  if (!STATES.has(state)) return undefined;
  if (rawFrom === undefined) return { state: state as SubagentState | "archived", from: 0 };
  if (!/^\d+$/.test(rawFrom)) return undefined;
  return { state: state as SubagentState | "archived", from: Number(rawFrom) };
}

/** Page `draw` of an archived session's subagents, which don't change; it ends when the session is archived no more. */
async function archivedPage(ctx: Ctx, sessionId: string, tell: (value: JsonRecord) => void, draw: (rows: readonly SubagentRow[]) => JsonRecord): Promise<void> {
  if (sessionId.includes(".")) throw new Gone("Subagents have no subagents.");
  const { mates, follow } = await archivedCrew(ctx, sessionId);
  tell(draw(mates.map(({ conversation, name, at }) => ({ conversation: conversation as ConversationKey, name, model: null, location: null, run: { kind: "idle" }, lastActivityAt: (at || 1) as never, forked: false }))));
  let stop = () => {};
  try {
    await new Promise<void>((resolve, reject) => {
      ctx.abortSignal?.addEventListener("abort", () => reject(ctx.abortSignal?.reason), { once: true });
      follow(resolve).then((stopped) => (stop = stopped), reject);
    });
  } finally {
    stop();
  }
}
/** Session `sessionId`'s agent, undefined for one that is gone or archived. */
const liveAgent = (ctx: Ctx, sessionId: string) =>
  openAgent(ctx, sessionId).catch((error: unknown) => {
    if (isGone(error)) return undefined;
    throw error;
  });

function listPage(sessionId: string, pace: Pace): Page {
  return async (ctx, tell) => {
    const agent = await liveAgent(ctx, sessionId);
    if (agent === undefined) return archivedPage(ctx, sessionId, tell, (active) => buildListPage({ sessionId, active, archivedCount: 0, asking: new Map(), canArchive: false }));
    const inbox = await openInbox(ctx);
    const canArchive = withTicks(agent, "archive") !== undefined;
    try {
      await keep(
        [agent.subagents, agent.archivedSubagents, inbox.revision],
        ctx,
        async () => {
          return buildListPage({
            sessionId,
            active: agent.subagents.value.rows,
            archivedCount: agent.archivedSubagents.value.rows.length,
            asking: await askingIn(sessionId, inbox, ctx),
            canArchive,
          });
        },
        tell,
        pace,
      );
    } catch (error) {
      if (refused(error)) throw new Gone();
      throw error;
    }
  };
}

function statePage(sessionId: string, state: SubagentState | "archived", from: number, pace: Pace): Page {
  return async (ctx, tell) => {
    const agent = await liveAgent(ctx, sessionId);
    if (agent === undefined) return archivedPage(ctx, sessionId, tell, (rows) => buildStatePage({ sessionId, state, from, rows: state === "archived" ? [] : rows, asking: new Map(), canArchive: false }));
    const inbox = state === "archived" ? undefined : await openInbox(ctx);
    const canArchive = withTicks(agent, "archive") !== undefined;
    const sources: NativeWatchable<unknown>[] = [
      state === "archived" ? agent.archivedSubagents : agent.subagents,
      ...(inbox ? [inbox.revision] : []),
    ];
    try {
      await keep(
        sources,
        ctx,
        async () => {
          return buildStatePage({
            sessionId,
            state,
            from,
            rows: state === "archived" ? agent.archivedSubagents.value.rows : agent.subagents.value.rows,
            asking: inbox ? await askingIn(sessionId, inbox, ctx) : new Map(),
            canArchive,
          });
        },
        tell,
        pace,
      );
    } catch (error) {
      if (refused(error)) throw new Gone();
      throw error;
    }
  };
}

export function subagentsEntry(): PhoneEntry {
  return {
    id: SUBAGENTS,
    title: "Subagents",
    icon: "person.2",
    order: 0,
    at: "chat",
    opens: "drawer",
    size: "regular",
    inLists: true,
    page: (name, session) => {
      if (!session) return undefined;
      if (name === "list") return listPage(session, SUBAGENT_PACE);
      const parsed = parseSubPage(name);
      if (parsed === undefined) return undefined;
      return statePage(session, parsed.state, parsed.from, SUBAGENT_PACE);
    },
    act: async ({ action, session, row, values }: Act, ctx): Promise<Acted | undefined> => {
      if (!session) throw new Error("No session.");
      if (action !== "archive" && action !== "restore") throw new Error("There is no such action.");
      const conversation = typeof values.conversation === "string" && row ? values.conversation : "";
      if (!conversation) throw new Error("That subagent is not on this page.");
      // Opened by its own id, which refuses the main conversation and another session's.
      const { agent } = await openSession(ctx, `${session}.${conversation}`);
      const archived = action === "archive";
      await allowed(withTicks(agent, "archive"), archived ? "archive it" : "restore it").archiveAgent(
        { conversation: conversation as ConversationKey, archived },
        ctx,
      );
      return undefined;
    },
  };
}
