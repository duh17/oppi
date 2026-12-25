// Which chats a person may read, asked of Pi Roam at the moment: an open one by their role, an archived one by
// `archived/rights.ts`.

import { callerKeyOf, type Ctx, invalid, isChordError, type PersonId, type SessionId, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { SessionAccess } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { Own } from "../archived/files.ts";
import { askLate, CantRead, ReadFailed } from "../archived/reader.ts";
import { archivedAt } from "../archived/rights.ts";
import { isGone, refused } from "../phone/follow.ts";

/** What holds things as Pi Roam's server, and as the person. */
export type Roots = { readonly root: Ctx; readonly as: Ctx; readonly person: PersonId };
/** A refusal in words for whoever asked. */
export const refusal = (words: string) => invalid("args", words);

const gone = (error: unknown) => isGone(error) || refused(error) || isChordError(error, "gone") || isChordError(error, "invalid");

/** What is set on chats `sessions` themselves; `unknown` where that can't be read. */
export async function ownOf(sessions: readonly string[], ctx: Ctx): Promise<(session: string) => Own["private"]> {
  const own = sessions.length === 0 ? [] : await askLate("own", { sessions, network: MessagesKind.name }, ctx).catch((error: unknown) => {
    if (error instanceof CantRead || error instanceof ReadFailed) return [];
    throw error;
  });
  const known = new Map(own.map((each) => [each.session, each.private]));
  return (session) => known.get(session) ?? "unknown";
}

export type Chat = { readonly name: string; readonly place: string; readonly archived: boolean; readonly private: Own["private"] };

/** Whether the person may read open chat `session`: a role at it isn't all, for its agent can have a "None" for them. */
export async function mayRead(session: string, { root, person }: Roots): Promise<boolean> {
  const { answer } = await root.get(SessionAccess, { session: session as SessionId, callerKey: callerKeyOf({ kind: "person", person }) });
  return answer.value?.ticks.includes("read") ?? false;
}

/** Chat `session` when the person may read it now; undefined else, whatever the reason. */
async function standing(session: string, roots: Roots): Promise<Omit<Chat, "private"> & { readonly closed: boolean } | undefined> {
  const { root, as } = roots;
  try {
    const { info } = await root.get(Workspace, { workspace: session as WorkspaceId });
    if (info.value.present && info.value.kind === SessionWorkspace.name && info.value.parent) {
      const { name, parent, private: closed } = info.value;
      return (await mayRead(session, roots)) ? { name, place: parent, archived: false, closed } : undefined;
    }
  } catch (error) {
    if (!gone(error)) throw error;
  }
  try {
    const { name, parent } = await archivedAt(as, session);
    return { name, place: parent, archived: true, closed: false };
  } catch (error) {
    if (gone(error)) return undefined;
    throw error;
  }
}

/** Those of `sessions` that the person may read now, each as it stands. */
export async function chatsAt(sessions: readonly string[], roots: Roots): Promise<ReadonlyMap<string, Chat>> {
  const all = [...new Set(sessions)];
  const found = await Promise.all(all.map((session) => standing(session, roots)));
  const own = await ownOf(all.filter((_, at) => found[at] !== undefined), roots.as);
  return new Map(all.flatMap((session, at) => {
    const chat = found[at];
    if (chat === undefined) return [];
    const { closed, ...where } = chat;
    return [[session, { ...where, private: closed ? "yes" : own(session) }]];
  }));
}
