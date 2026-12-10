import { obj } from "oppi/v1/schema";
import {
  LiveDoc,
  defineSignal,
  wakingTasks,
  type ConversationId,
  type EntryId,
  type TaskId,
  type Tx,
} from "oppi/v1";

// A child's pending wakers: `subagent` reads them from the host (`pendingWakers`) outside a
// commit, so some may have ended by the time a commit decides on them; the pill reads its
// waking tasks inside its commit and its job list just before (`wakingTasks` takes both). Either
// way a waker counts only while `liveTasks` finds it live in the deciding commit.

/** Whether a task has not ended: neither terminal nor completing. */
export function isLive(task: { state: { status: string } } | undefined): boolean {
  return (
    task !== undefined && task.state.status !== "terminal" && task.state.status !== "completing"
  );
}

/**
 * Conversation `id`'s own waking tasks that have not ended, as a commit reads them: those that
 * wake it (a kind declared with `declareWakingTask`, the subagent reporter among them), not a
 * parent's waking tasks for it (`liveReporters` in `server.ts`).
 */
export async function wakingTaskRecords(
  tx: Tx,
  id: ConversationId,
): Promise<Array<{ id: TaskId; conversationId?: ConversationId; kind: string }>> {
  const found = [];
  for (const status of ["pending", "running", "waiting", "sleeping"] as const) {
    let cursor;
    do {
      const page = await tx.scanTasks({ conversationId: id, status }, 50, cursor);
      found.push(...page.items);
      cursor = page.next;
    } while (cursor);
  }
  const waking = new Set(wakingTasks(id, found, null));
  return found.filter((task) => waking.has(task.id));
}

/** Those of `ids` that are live tasks: the pending wakers that have not ended yet. */
export async function liveTasks(tx: Tx, ids: readonly TaskId[]): Promise<TaskId[]> {
  const live: TaskId[] = [];
  for (const id of ids) if (isLive(await tx.task(id))) live.push(id);
  return live;
}

// A call or reporter that follows a child until it is idle with no pending wakers parks instead
// of watching it: in its deciding commit it registers in the parent's `oppi.subagents`
// (`followers`) with the child's state as it read it (`childState`), and sleeps on its key of
// `ChildChanged`. The parent's pill watcher, which follows every child's runs and wakers anyway,
// reads the state of each followed child in its commits and delivers the signal to each follower
// that saw another state, and drops it from the list. Both read the state in a commit by the same
// rule, so a change made while neither runs (a restart, an invocation that ended) still differs
// from what the follower saw, and a follower that saw the current state is not woken again.

/** Wakes a follower of a child once the pill's watcher reads another state of it. */
export const ChildChanged = defineSignal({
  name: "oppi.child-changed",
  version: 1,
  schema: obj({}),
});

/** What a follower reads of a child outside its commit, for `childState`. */
export type ChildOutside = {
  /** Its `pi.live` exists: its first run started. A commit must not create the document. */
  started: boolean;
  /** Its job list; a commit would create a missing one. */
  jobs: Parameters<typeof wakingTasks>[2];
};

/**
 * Child `id`'s state as a commit reads it: busy, or idle with its newest entry and its live
 * pending wakers by the pill's rule (`wakingTasks`, blocked tasks included). `seen` is what a
 * follower registers and the pill's watcher compares.
 */
export async function childState(
  tx: Tx,
  id: ConversationId,
  outside: ChildOutside,
): Promise<{ busy: boolean; head: EntryId; seen: string }> {
  const busy = outside.started && (await tx.doc(LiveDoc, id)).run !== undefined;
  const head = (await tx.scanEntries({ conversationId: id }, 1)).items[0]?.id ?? (0 as EntryId);
  if (busy) return { busy, head, seen: "busy" };
  const wakers = await liveTasks(
    tx,
    wakingTasks(id, await wakingTaskRecords(tx, id), outside.jobs),
  );
  return { busy, head, seen: `idle:${head}:${wakers.sort((a, b) => a - b).join(",")}` };
}
