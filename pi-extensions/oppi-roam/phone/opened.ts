// Rows of subagents in the app's lists. The app has one for each subagent whose chat it opened, and shows it as this
// plugin last told it: so its event stream goes on telling of these, as an Oppi server's does of every child session.

import { type Ctx, reportError, type SignInId } from "@earendil-works/pi-roam/v1";
import type { WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { openInbox, waitingNow } from "../inbox/requests.ts";
import { isGone, keep, type Pace, refused } from "./follow.ts";
import { subagentState } from "./places.ts";
import { agentOf, parseChatId } from "./session.ts";

type Opened = (record: JsonRecord) => void;
/** The event streams open now, by the phone's sign-in: another phone has no such row. */
const streams = new Map<SignInId, Set<Opened>>();
const signInOf = (ctx: Ctx) => (ctx.principal as { readonly signIn?: SignInId } | undefined)?.signIn;

const PACE: Pace = { quiet: 100, most: 1000 };

/** The phone behind `ctx` opened the chat of `record`. */
export function opened(record: JsonRecord, ctx: Ctx): void {
  const signIn = signInOf(ctx);
  if (signIn === undefined || parseChatId(String(record.id)).kind !== "subagent") return;
  for (const tell of streams.get(signIn) ?? []) tell(record);
}

/** Tells the app's event stream of each subagent opened on its phone from now on, until the stream closes. */
export function tellOpened(socket: WebSocketHandle, send: (event: JsonRecord) => void, ctx: Ctx): void {
  const signIn = signInOf(ctx);
  if (signIn === undefined || socket.readyState !== socket.OPEN) return;
  const followed = new Set<string>();
  const tell: Opened = (record) => {
    const id = String(record.id);
    if (followed.has(id)) return;
    followed.add(id);
    follow(record, send, ctx)
      .catch((error: unknown) => {
        if (!refused(error) && !isGone(error) && !ctx.abortSignal?.aborted) reportError("oppi.mobile: following a subagent", error, ctx);
      })
      .finally(() => followed.delete(id));
  };
  const open = streams.get(signIn) ?? new Set();
  streams.set(signIn, open.add(tell));
  socket.once("close", () => {
    open.delete(tell);
    if (open.size === 0) streams.delete(signIn);
  });
}

/** Sends subagent `record`'s row as it is now and at each change. It reads the server's own list and wakes no session. */
async function follow({ reason: _was, ...record }: JsonRecord, send: (event: JsonRecord) => void, ctx: Ctx): Promise<void> {
  const target = parseChatId(String(record.id));
  if (target.kind !== "subagent") return;
  const [{ agent }, inbox] = await Promise.all([agentOf(ctx, target.session), openInbox(ctx)]);
  let last = "";
  await keep(
    [agent.subagents, agent.archivedSubagents, inbox.revision],
    ctx,
    async () => {
      const waiting = await waitingNow(inbox, ctx);
      const row = [agent.subagents, agent.archivedSubagents].flatMap((list) => list.value.rows).find(({ conversation }) => conversation === target.conversation);
      const asking = waiting.some(({ conversation }) => conversation?.session === target.session && conversation.key === target.conversation);
      return row && { ...record, ...(row.lastActivityAt > 0 ? { lastActivity: row.lastActivityAt } : {}), ...subagentState(row, asking) };
    },
    (summary) => {
      const words = JSON.stringify(summary);
      if (words === last) return;
      last = words;
      send({ type: "session_summary", sessionId: target.id, workspaceId: record.workspaceId, emittedAt: Date.now(), summary });
    },
    PACE,
  );
}
