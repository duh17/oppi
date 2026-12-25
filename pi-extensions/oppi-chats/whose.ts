// Whose turn it is. What an agent reads goes into its own chat, so nobody but one person may read there, and that person must
// have asked. Roam decides who reaches a session in two ways: by roles, and from session to session, by its agent to agent
// plugin: any session in the same network may write to one whose inbox is open, and read its answers.

import { AllPeople, type Ctx, isChordError, method, obj, type PersonId, plugin, Server, SessionId, ShareList, ThingsList, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Inbox, InboxState, MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import type { Senders } from "./kind.ts";

/** Roam's own object, which it exports to no plugin. Should Roam change it, holding it fails, and nothing is read where others use the Pi. */
const SessionInbox = plugin("pi.agent-to-agent").remote("inbox", {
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

const partiesIn = async (session: SessionId, ctx: Ctx) => (await until((await ctx.get(ShareList, { workspace: session as WorkspaceId, thing: "" as never })).list, () => true, ctx)).rows;

export type Reader = { readonly person: PersonId; readonly name: string };
/** The only person let in to `session`; undefined when anybody else is, a group or another owner of the Pi too. */
export async function onlyPersonIn(session: SessionId, root: Ctx): Promise<Reader | undefined> {
  const [only, ...others] = (await partiesIn(session, root)).filter(({ party }) => party.kind !== "agent");
  return others.length === 0 && only?.party.kind === "person" ? { person: only.party.person, name: only.name } : undefined;
}

/** Whether nobody else uses this Pi, so that every agent works for `as`'s person. Only an owner may know. */
async function isAlone(as: Ctx): Promise<boolean> {
  try {
    return (await until((await as.get(AllPeople, {})).list, () => true, as)).rows.length === 1;
  } catch (error) {
    if (isChordError(error, "forbidden")) return false;
    throw error;
  }
}

/** Whether nobody else's agent reaches `session`, where others use the Pi too. */
async function isClosed(session: SessionId, person: PersonId, as: Ctx): Promise<boolean> {
  try {
    const own = (await partiesIn(session, as)).every(({ party }) => (party.kind === "agent" ? party.session === session : party.kind === "person" && party.person === person));
    if (!own) return false;
    const { list } = await as.get(ThingsList, { workspace: session as WorkspaceId, kind: MessagesKind.name, from: "" });
    if (!(await until(list, () => true, as)).rows.some(({ hidden }) => !hidden)) return true;
    return (await as.get(SessionInbox, { session }, { readyTimeout: INBOX_MS })).inbox.value.inbox === "replies";
  } catch {
    // Gone, or not known: no.
    as.abortSignal?.throwIfAborted();
    return false;
  }
}

/**
 * Whether a call from `session` is `person`'s alone, the only one let in there. While nobody else uses this Pi, it is. Else
 * no other agent may reach the session, and only the person may have written what led to it: who wrote to another session
 * that wrote here, or what a plugin passed on, isn't known.
 */
export async function isTheirs(session: SessionId, person: PersonId, { people, sessions, plugins }: Senders, as: Ctx): Promise<boolean> {
  if (await isAlone(as)) return true;
  return !plugins && sessions.length === 0 && people.length > 0 && people.every((each) => each === person) && (await isClosed(session, person, as));
}
