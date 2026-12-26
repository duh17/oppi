// "Write for the phone" on Pi Roam's server: the switch, off at first, and which chats have the guide (`writing-guide.ts`).
// A chat gets it with the first message its person sends from a phone while the switch is on, and keeps it: a prompt that
// changed from message to message would lose the provider's cache each time. Turned off, it is gone from every chat's next
// request. Which chats had it is kept: they have it back with the switch.

import { allow, awaitWithContext, bool, constant, contribute, type Ctx, deny, eq, type FacetHost, method, obj, type PiRoamPrincipal, queries, query, reportError, SessionId, str, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import { Views } from "../contract.ts";
import { oppiMobile } from "../plugin.ts";
import { keep } from "./follow.ts";
import type { AsServer, OpenSession } from "./session.ts";
import { ChatWriting, WritingHeard } from "./writing-contract.ts";
import { ours, paged } from "./views.ts";
import { WRITING_GUIDE } from "./writing-guide.ts";

/** Written whole each time: it is one field. */
const Switch = oppiMobile.document("phone-writing", { version: 1, persist: true, schema: obj({ on: bool() }), initial: () => ({ on: false }), checkpointWhen: () => true });
/**
 * `conversation`: the session's main one. A row goes with its session (`icons/server.ts`, `workspaceGone`); that of one removed
 * while this plugin was off stays, two ids nobody asks for again.
 */
const Chats = oppiMobile.table("phone-writing-chats", { version: 1, columns: { session: SessionId, conversation: str<ConversationKey>() }, key: ["session"] });

/** Checks no caller. */
export const Writing = oppiMobile.local("phone-writing-store", {
  version: 1,
  params: {},
  members: {
    on: bool(),
    chats: queries(obj({ conversation: str<ConversationKey>() }), { of: obj({ session: SessionId }) }),
    choose: method(obj({ on: bool() })),
    /** This chat has the guide from now on, if the switch is on. Answers whether it is. */
    guide: method(obj({ session: SessionId, conversation: str<ConversationKey>() }), bool()),
    drop: method(obj({ session: SessionId })),
  },
});

export function writing(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Writing, (_params, self) => {
    const now = self.document(Switch);
    const chats = self.table(Chats);
    return {
      on: self.derive([now], ([{ on }]) => on),
      chats: self.queries(chats, { map: ({ conversation }) => ({ conversation }), reads: ["conversation"] }, { of: ({ session }: { session: SessionId }) => query(Chats).where((row) => eq(row.session, session)) }),
      choose: ({ on }, ctx) =>
        self.tx(async (tx) => {
          (await tx.draft(now)).on = on;
          return null;
        }, ctx),
      guide: ({ session, conversation }, ctx) =>
        self.tx(async (tx) => {
          const { on } = await tx.draft(now);
          if (on) tx.put(chats, { session, conversation });
          return on;
        }, ctx),
      drop: ({ session }, ctx) =>
        self.tx(async (tx) => {
          tx.deleteWhere(chats, (row) => eq(row.session, session));
          return null;
        }, ctx),
    };
  });

  host.serve(
    ChatWriting,
    ({ session }, _principal, _admitted, self) => {
      const store = self.get(Writing, {});
      const chat = self.liveQuery(store.chats.of, { session }, { first: 1 });
      return { guided: self.derive([store.on, chat], ([on, { rows }]) => (on ? (rows[0]?.conversation ?? null) : null)) };
    },
    { admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("oppi.mobile: a session's own agents only")) },
  );

  contribute(host, oppiMobile.id("phone-writing-row"), (own) => own.contribute(Views, VIEW));
}

/** How long a message waits for all of it at most. A worker that sleeps starts for it, as for the message. */
const HEARD_MS = 5_000;
/** The chats kept as having the guide: nothing is looked up for their later messages, nor waited for, whatever their worker does. */
const heard = new Set<string>();

/**
 * Right before a message from a phone goes to chat `open`: its first one brings the guide, and the worker knows so before
 * the message is there. A subagent's chat gets none. The message goes in any case, and the guide then with a later request.
 */
export async function writtenOnPhone(asServer: AsServer, { session, conversation, subagentName }: OpenSession): Promise<void> {
  if (subagentName !== undefined || heard.has(session)) return;
  try {
    await asServer(async (root) => {
      const ctx = withAbortSignal(AbortSignal.timeout(HEARD_MS), root) as Ctx;
      const store = await awaitWithContext(root.get(Writing, {}), ctx);
      if (!store.on.value || !(await awaitWithContext(store.guide({ session, conversation }, ctx), ctx))) return;
      heard.add(session);
      await awaitWithContext(root.get(WritingHeard, { session }, { readyTimeout: HEARD_MS }).then((worker) => worker.heard({ conversation }, ctx)), ctx);
    });
  } catch (error) {
    reportError("oppi.mobile: the guide for a chat from the phone", error);
  }
}

/** The switch in the app, where it shows this server's settings, with the text below it. */
const VIEW = ours({
  id: "oppi.writing",
  title: "Write for the Phone",
  icon: "doc.text",
  places: ["settings"],
  order: 50,
  page: paged((name) =>
    name === "list"
      ? async (ctx, tell) => {
          const { on } = await ctx.get(Writing, {});
          await keep([on], ctx, () => ({
            title: "Write for the Phone",
            sections: [
              {
                id: "switch",
                footer: "Agents are told what the app can draw, such as pictures, charts and tables, in each chat you write to from the phone, from your first message there on. For the whole Pi. Off, it is gone from a chat's next answer.",
                rows: [{ kind: "toggle", id: "on", label: "Write for the Phone", value: on.value, action: "switch" }],
              },
              { id: "text", header: "What agents are told", rows: [{ kind: "text", id: "text", text: WRITING_GUIDE, style: "footnote", selectable: true }] },
            ],
          }), tell);
        }
      : undefined,
  ),
}, {
  act: async ({ action, values }, ctx) => {
    if (action !== "switch" || typeof values.on !== "boolean") throw new Error("There is no such button.");
    await (await ctx.get(Writing, {})).choose({ on: values.on }, ctx);
    return undefined;
  },
});
