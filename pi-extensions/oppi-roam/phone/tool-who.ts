// Whose session it is, for "Oppi Phone": what a phone answers goes into the chat, so nobody but its person may read there or
// have asked. Roam decides who reaches a session in two ways: by roles, and from session to session, by its agent to agent
// plugin (`rules.ts` there): any session in the same network may write to one whose inbox is open, and read its answers.

import { AllPeople, type Ctx, method, obj, type PersonId, plugin, Server, SessionId, ShareList, ThingsList, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Inbox, InboxState, MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { refused } from "./follow.ts";
import type { Senders } from "./tool-kind.ts";

/** Roam's own object, which it exports to no plugin. Should Roam change it, holding it fails, and no phone is asked. */
export const SessionInbox = plugin("pi.agent-to-agent").remote("inbox", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: { inbox: InboxState },
  methods: { setInbox: method(obj({ inbox: Inbox }), InboxState) },
  ticks: { edit: { gives: ["setInbox"] } },
});
/** How long to wait for it: a Pi that serves it has it at once. */
const INBOX_MS = 5_000;

/** Who has a role in `session`, and from where. */
export const partiesIn = async (session: string, ctx: Ctx) =>
  (await until((await ctx.get(ShareList, { workspace: session as WorkspaceId, thing: "" as never })).list, () => true, ctx)).rows;

/** The only person let in to `session`; undefined when anybody else is, a group or another owner of the Pi too. */
export async function onlyPersonIn(session: string, ctx: Ctx): Promise<{ readonly person: PersonId; readonly name: string } | undefined> {
  const [only, ...others] = (await partiesIn(session, ctx)).filter(({ party }) => party.kind !== "agent");
  return others.length === 0 && only?.party.kind === "person" ? { person: only.party.person, name: only.name } : undefined;
}

/** Whether nobody else uses this Pi, so that every agent works for `as`'s person. Only an owner may know. */
async function isAlone(as: Ctx): Promise<boolean> {
  try {
    return (await until((await as.get(AllPeople, {})).list, () => true, as)).rows.length === 1;
  } catch (error) {
    if (refused(error)) return false;
    throw error;
  }
}

/** Why a phone isn't asked. */
export type WhyNot = "session_shared" | "open_to_agents" | "other_sender";

/** To whom `session` is open besides `person` and its own agents, in a Pi others use too; undefined: to nobody. */
async function openTo(session: string, person: PersonId, as: Ctx): Promise<WhyNot | undefined> {
  try {
    // Another session's agents with a role here answer to whoever writes to them.
    const own = (await partiesIn(session, as)).every(({ party }) => (party.kind === "agent" ? party.session === session : party.kind === "person" && party.person === person));
    if (!own) return "session_shared";
    const { list } = await as.get(ThingsList, { workspace: session as WorkspaceId, kind: MessagesKind.name, from: "" });
    if (!(await until(list, () => true, as)).rows.some(({ hidden }) => !hidden)) return undefined;
    // Only the session's own Private closes its inbox at first: a Private place above it changes nothing for Roam.
    const { inbox } = (await as.get(SessionInbox, { session: session as SessionId }, { readyTimeout: INBOX_MS })).inbox.value;
    return inbox === "replies" ? undefined : "open_to_agents";
  } catch {
    // Gone, not theirs to see, or not known: no.
    as.abortSignal?.throwIfAborted();
    return "session_shared";
  }
}

/**
 * Why the phone of `person`, the only one let in to `session`, isn't asked from there; undefined when it is. `senders`: who
 * wrote what led to the call; without them, only who may read there.
 */
export async function whyNot(session: string, person: PersonId, as: Ctx, senders?: Senders): Promise<WhyNot | undefined> {
  if (await isAlone(as)) return undefined;
  const open = await openTo(session, person, as);
  if (open !== undefined) return open;
  if (senders?.people.some((each) => each !== person)) return "other_sender";
  return (await openToNobodyElse(senders?.sessions ?? [], person, as)) ? undefined : "other_sender";
}

/** Whether nobody but `person` and their agents can have led to what the agents of `sessions` wrote. */
export async function areTheirs(sessions: readonly string[], person: PersonId, as: Ctx): Promise<boolean> {
  return sessions.length === 0 || (await isAlone(as)) || openToNobodyElse(sessions, person, as);
}
async function openToNobodyElse(sessions: readonly string[], person: PersonId, as: Ctx): Promise<boolean> {
  for (const session of sessions) if ((await openTo(session, person, as)) !== undefined) return false;
  return true;
}
