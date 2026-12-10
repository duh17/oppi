import {
  defineDoc,
  type AnyTask,
  type ConversationId,
  type EntryId,
  type Task,
  type TaskId,
  type Tx,
} from "@earendil-works/pi-durable";
import type { AgentIcon, Subagent } from "./subagents.js";

// What the Oppi server needs of `oppi.sessions`: the children list, to restart the subagent
// pill's watcher when a conversation with children attaches. Shared by the server and the
// plugin, so it imports nothing from `oppi/v1`, which only the plugin host resolves.

export type Child = {
  conversationId: ConversationId;
  sessionId?: string;
  /** The saved Agent it was spawned as. */
  agent?: string;
  /**
   * The saved Agent's icon, which leads the child's row. A string is an emoji, as spawns saved it
   * before they kept the whole icon.
   */
  icon?: AgentIcon | string;
  /** Owned by an anchor: its answer comes back as a follow-up. Else owned by the spawning call. */
  background: boolean;
  /** Hands a background child its task and reports the answer: the task of its first input. */
  reporter?: TaskId;
  /**
   * The newest answer reported to the parent, or returned by `wait` or `spawn`: each take takes
   * every answer after the one before it, so every answer up to this one is taken. The commit that
   * decides a report records it. Servers before kept every answer they took here: the newest
   * counts. A spawn starts it empty; a record without it comes from a server before, whose
   * `spawn` with `wait: true` recorded nothing.
   */
  reported?: EntryId[];
  /** The reporter that reports this child's later answers, which no parent message caused. */
  follower?: TaskId;
  /**
   * The worktree this child runs in, when its spawn asked for one. Nothing removes it while the
   * child works: landing takes it, or Oppi's daily cleanup once it is clean, landed, and unused.
   */
  worktree?: SubagentWorktree;
  /**
   * The workspace this child runs in, when its spawn named another than its parent's (`list`
   * names it). Absent: its parent's.
   */
  workspace?: { id: string; name: string };
  /**
   * Where `worktree` stood at the child's newest report: commits ahead of its base, dirty, and
   * the commit it had checked out. A resume that must recreate the branch starts it at `head`
   * when that commit landed.
   */
  progress?: { ahead: number; dirty: boolean; head?: string };
};

/**
 * Where a child's worktree stands: gone, or its commits ahead of its base, whether it is dirty,
 * and the commit it has checked out.
 */
export type SubagentWorktreeState =
  { gone: true } | { gone: false; ahead: number; dirty: boolean; head?: string };

/** A child's worktree, as its spawn bound it and as `list` and its answers report it. */
export type SubagentWorktree = {
  id: string;
  path: string;
  branch: string | null;
  /** The commit it branched from; commits ahead are counted from it. */
  base: string;
};

/** The children of a conversation by name, and which spawn call made which, so a rerun finds it. */
export const Subagents = defineDoc<{
  children: Record<string, Child>;
  calls: Record<string, string>;
  /** The reporter each `send` call created, by the call's task id, so a rerun creates no second. */
  reporters?: Record<string, TaskId>;
  /** The pill's watcher (`SUBAGENT_WIDGET_TASK`), once a child exists. */
  widget?: TaskId;
  /**
   * Calls and reporters parked until a child changes, by the child's conversation id: the task,
   * the key it sleeps on, and the child's state it saw. The watcher wakes and drops each one.
   */
  followers?: Record<string, Array<{ task: TaskId; key: string; seen: string }>>;
}>({
  kind: "oppi.subagents",
  version: 1,
  scope: "conversation",
  history: "latest",
  // A fork of the parent starts without its children.
  fork: "initial",
  initial: () => ({ children: {}, calls: {} }),
  // Written by every spawn, send, and report for the conversation's lifetime, and `reporters`
  // only grows; a base bounds its replay.
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});

/**
 * The pill's rows as the watcher last derived them, and where its overflow opens: what the chat
 * view's `load` (`view.ts`) reads whenever someone looks, after a server restart too.
 */
export const SubagentPill = defineDoc<{ rows: Subagent[]; threadSessionId?: string }>({
  kind: "oppi.subagents.pill",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ rows: [] }),
  // Rewritten whenever a child's row changes, for the conversation's lifetime: a base bounds its
  // replay.
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});

/**
 * The failures the owner dismissed from the pill before a child's Session owned its dismissal, by
 * the child's Session id and when (epoch ms). The view dismisses each on its child's Session and
 * removes it, once (`applyLegacyDismissals` in `view.ts`), then marks the document `applied`; one
 * whose Session held no error stays and is read as before. Nothing else writes it any more.
 */
export const SubagentDismissals = defineDoc<{
  dismissed: Record<string, number>;
  applied?: true;
}>({
  kind: "oppi.subagents.dismissals",
  version: 1,
  scope: "conversation",
  history: "latest",
  // A fork of the parent starts with nothing dismissed.
  fork: "initial",
  initial: () => ({ dismissed: {} }),
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});

/** Name of the pill watcher task the plugin registers. */
export const SUBAGENT_WIDGET_TASK = "oppi.subagent-widget";

/**
 * Start the pill's watcher unless a live one exists. Called by `spawn` and, for a conversation
 * that already has children, at attachment: the idle store retires it as a ticker, and a Stop
 * fence aborts it. `widget` is the installed `SUBAGENT_WIDGET_TASK` definition.
 */
export async function ensureSubagentWidget(
  tx: Tx,
  id: ConversationId,
  widget: AnyTask,
): Promise<void> {
  const state = await tx.doc(Subagents, id);
  const task = state.widget === undefined ? undefined : await tx.task(state.widget);
  // A watcher marked for abort (the idle store retiring it) is about to end; replace it too.
  if (!task || task.state.status === "terminal" || task.abortRequested)
    state.widget = await tx.createTask(
      widget as unknown as Task<null, { phase: "watch" }, null, object>,
      null,
      {
        conversationId: id,
        ownership: { kind: "conversation" },
        background: true,
      },
    );
}
