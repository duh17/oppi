import {
  chat,
  defineView,
  oppiHost,
  ViewError,
  type Context,
  type OppiChildSessions,
  type OppiSessionStatus,
  type ScreenStatus,
  type ScreenSummary,
  type ViewConversation,
  type ViewItemRow,
  type ViewPage,
  type ViewRow,
  type ViewSection,
  type ViewTarget,
} from "oppi/v1";
import { SubagentDismissals, SubagentPill } from "./contract.js";
import {
  EARLIER_EXCERPT_MAX,
  applyDismissals,
  cutMarkdown,
  isLive,
  rowDetail,
  rowMetaLine,
  rowNote,
  sessionLink,
  subagentGroups,
  threadLink,
  widgetChrome,
  type Subagent,
} from "./subagents.js";

// The subagents view of a durable chat: a pill by the composer whenever the chat has any child
// (spawned by the `subagent` tool, or launched with this chat as its parent), and a page of the
// children in three sections. Needs You (a question, or a failure with Dismiss, and Clear Failed
// once two fail), Working (what each does now, and how long), and Recent, folded. When nothing is
// live the pill stays quietly as `N done` with no status tint. A row opens the child's Session;
// its detail holds the child's newest answer and its session id and branch, selectable to copy.
//
// It is drawn whenever someone looks from the rows the watcher (`widget.ts`) writes in the
// parent's conversation and from each child's Session, which owns its failure's dismissal (Dismiss
// here, the app's Dismiss, or Stop), so it needs no restore after a restart. The watcher writes a change of a child's state at once, and a change of what a child
// is doing (its tool, its latest line) only while this page is on screen (`watch`): the pill
// counts states, so nothing streams to the phone for a page nobody has open. A Classic chat has
// no chat views; the classic extension (`index.ts`) keeps its widget.

export const VIEW_ID = "subagents";
/** One child's failure, dismissed on its Session. Values: `child`, the child Session id. */
export const DISMISS = "dismiss";
/** Every failure dismissed at once, offered while `CLEAR_FROM` children fail. */
export const CLEAR_FAILED = "clear-failed";
/** One child's Session stopped, as the app's Stop stops it. Values: `child`. */
export const STOP = "stop";
/** How many failures make Clear Failed worth a control: one is dismissed on its own row. */
const CLEAR_FROM = 2;
/** The most children a section lists; the rest are counted in a last row that opens the thread. */
const SECTION_CHILDREN = 12;
/**
 * Under the server's page budget (64 KB): a page whose answers would take more is drawn again with
 * each cut to a glance, then without them. Every child keeps its row.
 */
const PAGE_BYTES = 60_000;

/** What the page is drawn from: the watcher's rows, with the owner's dismissals applied. */
export interface SubagentsState {
  rows: Subagent[];
  /** Where `N more in Thread` opens: the parent's own Session, once the watcher knows it. */
  threadSessionId?: string;
}

/** A chat by its Oppi Session, as every server-wide map of this view is keyed. */
export function sessionChat(sessionId: string): string {
  return `session:${sessionId}`;
}

/**
 * How many pages of this view are on screen, by chat, and the watchers to tell when one opens.
 * Each chat's store numbers its conversations from 1, so only the Session id tells two chats apart.
 */
const onScreen = new Map<string, number>();
const openers = new Map<string, Set<() => void>>();

/** Whether a page of this view is on screen for `chat` now. */
export function pageOnScreen(chat: string): boolean {
  return (onScreen.get(chat) ?? 0) > 0;
}

/** Calls `opened` each time a page opens for `chat` with none open before. Returns its stop. */
export function followPage(chat: string, opened: () => void): () => void {
  const set = openers.get(chat) ?? new Set();
  set.add(opened);
  openers.set(chat, set);
  return () => {
    set.delete(opened);
    if (set.size === 0 && openers.get(chat) === set) openers.delete(chat);
  };
}

function openPage(chat: string): () => void {
  const count = (onScreen.get(chat) ?? 0) + 1;
  onScreen.set(chat, count);
  if (count === 1) for (const opened of openers.get(chat) ?? []) opened();
  let open = true;
  return () => {
    if (!open) return;
    open = false;
    const left = (onScreen.get(chat) ?? 1) - 1;
    if (left > 0) onScreen.set(chat, left);
    else onScreen.delete(chat);
  };
}

/** The children each section lists, and how many no section has room for. */
export interface PageChildren {
  needsYou: Subagent[];
  working: Subagent[];
  /** Every finished child, newest first. */
  recent: Subagent[];
  hidden: number;
}

/** The children the page lists, in each section's order, at most `SECTION_CHILDREN` a section. */
export function pageChildren(rows: Subagent[]): PageChildren {
  const groups = subagentGroups(rows);
  const needsYou = groups["needs-you"].slice(0, SECTION_CHILDREN);
  const working = groups.working.slice(0, SECTION_CHILDREN);
  const recent = [...groups.recent, ...groups.earlier].slice(0, SECTION_CHILDREN);
  return {
    needsYou,
    working,
    recent,
    hidden: rows.length - needsYou.length - working.length - recent.length,
  };
}

function conversationOf(target: ViewTarget): ViewConversation | undefined {
  return target.scope === "session" ? target.conversation : undefined;
}

function shortId(sessionId: string): string {
  return sessionId.replace(/-/g, "").slice(0, 8);
}

/**
 * Sessions launched with this chat as their parent outside the `subagent` tool (`oppi agent launch`,
 * `oppi session create`), drawn from their names and program statuses. Any id already in `known` is
 * skipped so a child spawned by `subagent` never appears twice.
 */
export function launchedSubagents(
  statuses: ReadonlyMap<string, OppiSessionStatus>,
  names: ReadonlyMap<string, string | undefined> = new Map(),
  known: ReadonlySet<string> = new Set(),
): Subagent[] {
  const rows: Subagent[] = [];
  const seen = new Set(known);
  // Newest first for ties: `sessionActivity().children` arrives oldest first.
  const orderedIds = [...[...names.keys()].reverse(), ...statuses.keys()];
  for (const id of orderedIds) {
    if (seen.has(id)) continue;
    const status = statuses.get(id);
    if (!status) continue;
    seen.add(id);
    const fallbackName =
      status.state === "done" ||
      (status.state === "working" && status.message !== "Compacting context")
        ? status.message
        : undefined;
    const title = names.get(id)?.trim() || fallbackName?.trim() || shortId(id);
    const base = {
      id,
      title,
      subtitle: shortId(id),
      link: sessionLink(id),
    };
    switch (status.state) {
      case "working": {
        const activity = status.message && status.message !== title ? status.message : undefined;
        rows.push({
          ...base,
          state: "running",
          since: status.since,
          ...(activity ? { activity } : {}),
        });
        break;
      }
      case "blocked":
        rows.push({
          ...base,
          state: "warning",
          since: status.since,
          ...(status.message ? { activity: status.message } : {}),
        });
        break;
      case "error":
        rows.push({
          ...base,
          state: "error",
          since: status.since,
          finishedAt: status.since,
          ...(status.message ? { activity: status.message } : {}),
        });
        break;
      case "done":
      case "idle":
        rows.push({
          ...base,
          state: "success",
          finishedAt: status.since,
        });
        break;
    }
  }
  return rows;
}

/**
 * A chat's state: the watcher's rows with each child's Session read for its dismissal, plus any
 * Session launched with this chat as its parent outside the `subagent` tool.
 */
export async function loadSubagents(
  conversation: ViewConversation,
  context: Context,
): Promise<SubagentsState | undefined> {
  const id = conversation.conversationId;
  const [pill, legacy, read] = await Promise.all([
    conversation.snapshot(SubagentPill, id, context),
    conversation.snapshot(SubagentDismissals, id, context),
    oppiHost().childSessions(conversation, context),
  ]);
  const watched = pill?.rows ?? [];
  let children = read;
  let saved = legacy?.dismissed ?? {};
  if (children && !legacy?.applied && Object.keys(saved).length > 0) {
    const applied = await applyLegacyDismissals(conversation, watched, saved, children, context);
    saved = applied.kept;
    // Read again: those dismissals changed the children's statuses.
    if (applied.dismissed) children = await oppiHost().childSessions(conversation, context);
  }
  const statuses = children?.statuses ?? new Map<string, OppiSessionStatus>();
  const known = new Set(watched.map((row) => row.id));
  const hasLaunched = [...statuses.keys()].some((childId) => !known.has(childId));
  const activity = hasLaunched
    ? await oppiHost().sessionActivity(conversation, context)
    : undefined;
  const names = new Map(activity?.children.map((child) => [child.id, child.name]) ?? []);
  const rows = [
    ...applyDismissals(watched, statuses, saved),
    ...launchedSubagents(statuses, names, known),
  ];
  if (rows.length === 0) return undefined;
  const threadSessionId = pill?.threadSessionId ?? activity?.sessionId;
  return { rows, ...(threadSessionId ? { threadSessionId } : {}) };
}

/**
 * Dismissals this view saved in its own document before a child's Session owned them, applied
 * once: each one whose failure still shows is dismissed on the child's Session and removed. One
 * whose Session holds no error to dismiss (a failure from before Sessions held such errors) is
 * `kept`, still read as a dismissal but never dismissed again, so it cannot hide a later failure;
 * one that hides no failing row any more never can again, and goes.
 */
async function applyLegacyDismissals(
  conversation: ViewConversation,
  rows: readonly Subagent[],
  saved: Readonly<Record<string, number>>,
  children: OppiChildSessions,
  context: Context,
): Promise<{ kept: Record<string, number>; dismissed: boolean }> {
  const kept: Record<string, number> = {};
  let dismissed = false;
  for (const row of rows) {
    const at = saved[row.id];
    if (at === undefined || row.state !== "error" || (row.finishedAt ?? 0) > at) continue;
    if (await children.dismiss(row.id)) dismissed = true;
    else kept[row.id] = at;
  }
  await conversation.commit(async (tx) => {
    const doc = await tx.doc(SubagentDismissals, conversation.conversationId);
    doc.dismissed = { ...kept };
    doc.applied = true;
  }, context);
  return { kept, dismissed };
}

/**
 * The one thing most urgent, in its tone: `4 failed`, else `1 needs you` (`2 need you`), else
 * `2 working`, else a quiet `7 done` (`secondary`, no status tint) once every child has finished.
 * Short enough that the pill never cuts it.
 */
function urgentStatus(rows: readonly Subagent[]): ScreenStatus | undefined {
  const count = (state: Subagent["state"]): number =>
    rows.filter((row) => row.state === state).length;
  const failed = count("error");
  if (failed > 0) return { text: `${failed} failed`, tone: "danger" };
  const asking = count("warning");
  if (asking > 0)
    return { text: asking === 1 ? "1 needs you" : `${asking} need you`, tone: "warning" };
  const working = count("running");
  if (working > 0) return { text: `${working} working`, tone: "accent" };
  return rows.length > 0 ? { text: `${rows.length} done`, tone: "secondary" } : undefined;
}

/**
 * The pill: the most urgent count as its status (or a quiet `N done` when every child finished),
 * every live child counted, most urgent first, as its subtitle (`1 failed · 1 needs you · 2
 * working`), and the oldest working run's time.
 */
export function subagentsSummary(rows: Subagent[]): ScreenSummary {
  const working = rows.flatMap((row) =>
    row.state === "running" && row.since !== undefined ? [row.since] : [],
  );
  const status = urgentStatus(rows);
  // Every live child is counted: the page lists all of them, so no `+N more`.
  const counts = widgetChrome(rows, rows.length).subtitle;
  return {
    title: "Subagents",
    symbol: "person.2",
    ...(counts ? { subtitle: counts } : {}),
    ...(status ? { status } : {}),
    ...(working.length > 0 ? { since: Math.min(...working) } : {}),
  };
}

/** A row's state as a word, with its tone: the dot and word under the row's title. */
function stateWord(item: Subagent): { text: string; tone: ScreenStatus["tone"] } {
  switch (item.state) {
    case "running":
      return { text: "Working", tone: "accent" };
    case "warning":
      return { text: "Needs you", tone: "warning" };
    case "error":
      return { text: "Failed", tone: "danger" };
    case "success":
      if (item.dismissed) return { text: "Dismissed", tone: "secondary" };
      if (item.stopped) return { text: "Stopped", tone: "secondary" };
      return { text: "Done", tone: "success" };
  }
}

/** How the page shows a child's answer: whole as the watcher kept it, cut to a glance, or not. */
type Answers = "kept" | "glance" | "none";

/**
 * A child's detail: its answer and the line of its full model, spend, worktree and run time, as
 * Markdown; then its session id and branch as selectable lines, to copy.
 */
function detailRows(item: Subagent, answers: Answers): ViewRow[] {
  const answer =
    answers === "none" || !item.answer
      ? undefined
      : answers === "glance"
        ? cutMarkdown(item.answer, EARLIER_EXCERPT_MAX)
        : item.answer;
  const markdown = [answer, rowMetaLine(item)].filter(Boolean).join("\n\n");
  const copyable = (id: string, text: string): ViewRow => ({
    kind: "text",
    id: `${item.id}.${id}`,
    text,
    mono: true,
    selectable: true,
    style: "footnote",
  });
  return [
    ...(markdown ? [{ kind: "markdown" as const, id: `${item.id}.answer`, markdown }] : []),
    copyable("session", item.id),
    ...(item.branch ? [copyable("branch", item.branch)] : []),
  ];
}

/**
 * One child's row: it opens the child's Session, and its swipe offers Stop or Dismiss. A finished
 * child has neither: it has nothing to stop, and only a failure waits to be dismissed.
 */
function childRow(item: Subagent, answers: Answers): ViewItemRow {
  const note = rowNote(item);
  const word = stateWord(item);
  const detail = rowDetail(item);
  const action: ViewItemRow["action"] =
    item.state === "error"
      ? { id: DISMISS, values: { child: item.id } }
      : isLive(item)
        ? { id: STOP, values: { child: item.id } }
        : undefined;
  return {
    kind: "item",
    id: item.id,
    title: item.title,
    // The Agent's own icon where the app draws icons; "person" otherwise, and for a child
    // spawned without a saved Agent.
    symbol: "person",
    ...(item.icon ? { icon: item.icon } : {}),
    ...(note ? { subtitle: note } : {}),
    status: { text: detail ? `${word.text} \u00b7 ${detail}` : word.text, tone: word.tone },
    // Only work that goes on counts up: a working child's run, an open question. A failed run
    // ended: its status says how long it took, as a finished one's does.
    ...((item.state === "running" || item.state === "warning") && item.since !== undefined
      ? { since: item.since }
      : {}),
    link: item.link,
    ...(action ? { actions: [action] } : {}),
    detail: detailRows(item, answers),
  };
}

function drawPage(state: SubagentsState, answers: Answers): ViewPage {
  const { needsYou, working, recent, hidden } = pageChildren(state.rows);
  const rows = (items: Subagent[]): ViewRow[] => items.map((item) => childRow(item, answers));
  const sections: ViewSection[] = [];
  if (needsYou.length > 0) {
    const failed = needsYou.filter((item) => item.state === "error").length;
    sections.push({
      id: "needs-you",
      header: "Needs You",
      rows: [
        ...rows(needsYou),
        // One failure is dismissed on its row; two or more, at once, here.
        ...(failed >= CLEAR_FROM
          ? [{ kind: "button" as const, id: "clear-failed", action: CLEAR_FAILED }]
          : []),
      ],
    });
  }
  if (working.length > 0) sections.push({ id: "working", header: "Working", rows: rows(working) });
  if (recent.length > 0)
    sections.push({ id: "recent", header: "Recent", collapsed: true, rows: rows(recent) });
  if (hidden > 0)
    sections.at(-1)?.rows.push({
      kind: "item",
      id: "more",
      title: state.threadSessionId ? `${hidden} more in Thread` : `${hidden} more`,
      ...(state.threadSessionId ? { link: threadLink(state.threadSessionId) } : {}),
    });
  return { title: "Subagents", summary: subagentsSummary(state.rows), sections };
}

/** The page, its answers whole while they fit the page's budget, else cut, else left out. */
export function subagentsPage(state: SubagentsState): ViewPage {
  for (const answers of ["kept", "glance"] as const) {
    const page = drawPage(state, answers);
    if (Buffer.byteLength(JSON.stringify(page)) <= PAGE_BYTES) return page;
  }
  return drawPage(state, "none");
}

/**
 * Dismiss failures on the children's own Sessions, as the app's Dismiss does: each reads idle,
 * and its row leaves Needs You until a later run of it fails again.
 */
async function dismiss(
  conversation: ViewConversation,
  children: readonly string[],
  context: Context,
): Promise<void> {
  if (children.length === 0) return;
  const sessions = await oppiHost().childSessions(conversation, context);
  if (!sessions) throw new ViewError("This chat has no session to dismiss for.");
  for (const child of children) await sessions.dismiss(child);
}

export const subagentsView = defineView<SubagentsState>({
  id: VIEW_ID,
  title: "Subagents",
  icon: "person.2",
  placement: chat({ size: "regular" }),
  load: ({ target }, _previous, context) => {
    const conversation = conversationOf(target);
    return conversation ? loadSubagents(conversation, context) : undefined;
  },
  page: (state) => subagentsPage(state),
  actions: {
    [STOP]: {
      title: "Stop",
      symbol: "stop",
      role: "destructive",
      pending: "Stopping\u2026",
      confirm: {
        title: "Stop this subagent?",
        message: "Its session stops. Message it to start it again.",
        button: "Stop",
      },
      run: async ({ values }, { at, state }, context) => {
        const conversation = conversationOf(at.target);
        const child = String(values.child ?? "");
        if (!conversation || !state.rows.some((row) => row.id === child && isLive(row)))
          throw new ViewError("That subagent is not running.");
        // The host stops only a child this chat's Session launched.
        if (!(await oppiHost().stopSubagent(conversation, child, context)))
          throw new ViewError("That session is not a subagent of this chat.");
      },
    },
    [DISMISS]: {
      title: "Dismiss",
      symbol: "xmark",
      pending: "Dismissing\u2026",
      run: async ({ values }, { at, state }, context) => {
        const conversation = conversationOf(at.target);
        if (!conversation) return;
        // Only a child that is failing under Needs You now: a tap that outlived its row does
        // nothing, rather than dismissing a failure the page no longer shows.
        const row = state.rows.find((item) => item.id === values.child && item.state === "error");
        if (row) await dismiss(conversation, [row.id], context);
      },
    },
    [CLEAR_FAILED]: {
      title: "Clear Failed",
      pending: "Clearing\u2026",
      run: async (_input, { at, state }, context) => {
        const conversation = conversationOf(at.target);
        if (!conversation) return;
        const failed = state.rows.filter((row) => row.state === "error").map((row) => row.id);
        await dismiss(conversation, failed, context);
      },
    },
  },
  // While the page is on screen, the watcher writes what each child is doing as it changes. Every
  // write draws the page and the pill again (`subagentsView.changed` in `widget.ts`). Both also
  // follow the children's Sessions, so a Dismiss from outside this chat (the session list, the
  // command line) draws them too.
  watch: ({ target, summary }, changed, context) => {
    if (target.scope !== "session") return () => undefined;
    const closePage = summary ? undefined : openPage(sessionChat(target.sessionId));
    let open = true;
    let unfollow: (() => void) | undefined;
    void oppiHost()
      .childSessions(target.conversation, context)
      .then(
        (children) => {
          if (open) unfollow = children?.watch(changed);
        },
        // The watch ended (its context with it) before the read did: nothing left to follow.
        () => undefined,
      );
    return () => {
      open = false;
      unfollow?.();
      closePage?.();
    };
  },
});
