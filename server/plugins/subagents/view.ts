import {
  chat,
  defineView,
  oppiHost,
  ViewError,
  type Context,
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
  subagentGroups,
  threadLink,
  widgetChrome,
  type Subagent,
} from "./subagents.js";

// The subagents view of a durable chat: a pill by the composer while a child needs you or works,
// and a page of the children in three sections. Needs You (a question, or a failure with Dismiss,
// and Clear Failed once two fail), Working (what each does now, how long, and Stop), and Recent,
// folded. A row opens the child's Session; its detail holds the child's newest answer and its
// session id and branch, selectable to copy.
//
// It is drawn from two documents of the parent's conversation whenever someone looks: the rows
// the watcher (`widget.ts`) writes, and the failures dismissed here, so it needs no restore after
// a restart. The watcher writes a change of a child's state at once, and a change of what a child
// is doing (its tool, its latest line) only while this page is on screen (`watch`): the pill
// counts states, so nothing streams to the phone for a page nobody has open. A Classic chat has
// no chat views; the classic extension (`index.ts`) keeps its widget.

export const VIEW_ID = "subagents";
/** One child's failure, dismissed. Values: `child`, the child Session id, and `ended`. */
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

/** A chat's state, read from its documents. Nothing live: no view, so no pill. */
export async function loadSubagents(
  conversation: ViewConversation,
  context: Context,
): Promise<SubagentsState | undefined> {
  const id = conversation.conversationId;
  const [pill, dismissals] = await Promise.all([
    conversation.snapshot(SubagentPill, id, context),
    conversation.snapshot(SubagentDismissals, id, context),
  ]);
  const rows = applyDismissals(pill?.rows ?? [], dismissals?.dismissed ?? {});
  if (!rows.some(isLive)) return undefined;
  return { rows, ...(pill?.threadSessionId ? { threadSessionId: pill.threadSessionId } : {}) };
}

/**
 * The one thing most urgent, in its tone: `4 failed`, else `1 needs you` (`2 need you`), else
 * `2 working`. Short enough that the pill never cuts it.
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
  return working > 0 ? { text: `${working} working`, tone: "accent" } : undefined;
}

/**
 * The pill: the most urgent count as its status, every live child counted, most urgent first, as
 * its subtitle (`1 failed · 1 needs you · 2 working`), and the oldest working run's time.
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
 * One child's row: it opens the child's Session, and its button is Stop or Dismiss, which its
 * swipe offers too. A finished child has neither: it has nothing to stop, and only a failure
 * waits to be dismissed.
 */
function childRow(item: Subagent, answers: Answers): ViewItemRow {
  const note = rowNote(item);
  const word = stateWord(item);
  const detail = rowDetail(item);
  const action: ViewItemRow["action"] =
    item.state === "error"
      ? { id: DISMISS, values: { child: item.id, ended: String(item.finishedAt ?? 0) } }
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
    ...(action ? { action, actions: [action] } : {}),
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
 * Save failures as dismissed, in one commit: the child's own Session is untouched. `ended` is when
 * that failure's run ended, so a run that ends later still needs you; there is no wall clock here,
 * which a tap could not tell from a later failure.
 */
async function dismiss(
  conversation: ViewConversation,
  ended: ReadonlyMap<string, number>,
  context: Context,
): Promise<void> {
  if (ended.size === 0) return;
  await conversation.commit(async (tx) => {
    const state = await tx.doc(SubagentDismissals, conversation.conversationId);
    for (const [child, at] of ended) state.dismissed[child] = at;
  }, context);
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
        // nothing, rather than hiding a failure the page no longer shows.
        const row = state.rows.find((item) => item.id === values.child && item.state === "error");
        const ended = Number(values.ended);
        if (row)
          await dismiss(
            conversation,
            new Map([[row.id, row.finishedAt ?? (Number.isFinite(ended) ? ended : 0)]]),
            context,
          );
      },
    },
    [CLEAR_FAILED]: {
      title: "Clear Failed",
      pending: "Clearing\u2026",
      run: async (_input, { at, state }, context) => {
        const conversation = conversationOf(at.target);
        if (!conversation) return;
        const failed = state.rows.filter((row) => row.state === "error");
        await dismiss(
          conversation,
          new Map(failed.map((row) => [row.id, row.finishedAt ?? 0])),
          context,
        );
      },
    },
  },
  // While the page is on screen, the watcher writes what each child is doing as it changes; the
  // pill's watch (`summary`) asks for nothing. Every write draws the page and the pill again
  // (`subagentsView.changed` in `widget.ts`).
  watch: ({ target, summary }) =>
    summary || target.scope !== "session"
      ? () => undefined
      : openPage(sessionChat(target.sessionId)),
});
