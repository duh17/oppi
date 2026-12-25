// The chats of a person for other plugins (`../contract.ts`), on Roam's server.

import { allow, awaitWithContext, constant, type Context, type Ctx, deny, type FacetHost, type Host as RoamHost, type PersonId, type PiRoamPrincipal, withAbortSignal, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { askLate, CantRead, ReadFailed } from "../archived/reader.ts";
import { Chats, type List, type Part, type Read, type Result, type Search } from "../contract.ts";
import { isGone } from "../phone/follow.ts";
import { type ChatTarget, parseChatId } from "../phone/session.ts";
import { list, listedNow, search } from "./look.ts";
import { partOf } from "./messages.ts";
import { type Chat, chatsAt, refusal, type Roots } from "./rights.ts";

/** The same words for a chat that isn't there and one that may not be read. */
const NOT_THERE = "There is no such chat to read.";
const UNREAD = "Pi Roam's files can't be read right now. Try again later.";
/** How long one call may take. */
const LONGEST_MS = 30_000;
/** How long what was said is searched: past it the process is killed, and names alone are found. */
const SAID_MS = 5_000;

type Host = Pick<RoamHost<PiRoamPrincipal>, "root">;

/** What `Chats` answers `person`, each call in Pi Roam `host`. `saidMs`: how long what was said is searched. */
export function chatsOf(person: PersonId, host: () => Host, saidMs = SAID_MS) {
  /** What `look` finds, and what of it `still` holds when it is there: the person's rights may have changed since. */
  const asked = <T>(look: (roots: Roots) => Promise<T>, still: (found: T, roots: Roots) => Promise<T>, ctx: Context): Promise<T> => {
    const limited = withAbortSignal(AbortSignal.timeout(LONGEST_MS), ctx);
    const theirs = <R>(work: (roots: Roots) => Promise<R>): Promise<R> =>
      host().root((root) => host().root((as) => work({ root: root as Ctx, as: as as Ctx, person }), limited, { principal: { kind: "person", person, name: "" } }), limited);
    return inTurn(person, async () => {
      try {
        const found = await theirs(look);
        return await theirs((roots) => still(found, roots));
      } catch (error) {
        throw error instanceof CantRead || error instanceof ReadFailed ? refusal(UNREAD) : error;
      }
    }, limited);
  };
  /** Each as it is now, without those that are the person's no more. */
  const now = async ({ found, said }: Result, roots: Roots): Promise<Result> => {
    const chats = await chatsAt(found.map(({ id }) => parseChatId(id).session), roots);
    return {
      said,
      found: found.flatMap((each) => {
        const chat = chats.get(parseChatId(each.id).session);
        return chat === undefined ? [] : [{ ...each, place: chat.place, archived: chat.archived, private: chat.private }];
      }),
    };
  };
  return {
    search: (request: Search, ctx: Context) => asked((roots) => search(request, roots, saidMs), now, ctx),
    list: (request: List, ctx: Context) => asked((roots) => list(request, roots), listedNow, ctx),
    read: (request: Read, ctx: Context) =>
      asked(
        (roots) => read(request, roots),
        async ({ chat, ...part }, roots) => ({ ...part, chat: { ...chat, ...(await placed(await readableAt(request.chat, roots), roots.root)) } }),
        ctx,
      ),
  };
}

export function chats(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(
    Chats,
    (_params, _principal, { person }, self) => {
      const runtime = self.registry(ServerRuntime);
      return chatsOf(person, () => runtime.value.host);
    },
    { admit: (_params, principal) => constant(principal.kind === "person" ? allow({ person: principal.person }) : deny("Chats are read as a person.")) },
  );
}

/** The last call of each person's that is under way or waits: the next one waits for it. */
const last = new Map<PersonId, Promise<unknown>>();
function inTurn<T>(person: PersonId, work: () => Promise<T>, context: Context): Promise<T> {
  const mine = (last.get(person) ?? Promise.resolve()).then(() => {
    context.abortSignal?.throwIfAborted();
    return work();
  });
  const over = mine.catch(() => {}).then(() => {
    if (last.get(person) === over) last.delete(person);
  });
  last.set(person, over);
  return awaitWithContext(mine, context);
}

function targetOf(chat: string): ChatTarget {
  try {
    return parseChatId(chat);
  } catch (error) {
    throw isGone(error) ? refusal(NOT_THERE) : error;
  }
}
async function readableAt(chat: string, roots: Roots): Promise<Chat> {
  const { session } = targetOf(chat);
  const found = (await chatsAt([session], roots)).get(session);
  if (found === undefined) throw refusal(NOT_THERE);
  return found;
}

/** Where a chat is now, and how open. */
async function placed({ place, archived, private: closed }: Chat, root: Ctx) {
  const { info } = await root.get(Workspace, { workspace: place as WorkspaceId });
  return { place, placeName: info.value.present && info.value.parent ? info.value.name : "Global", archived, private: closed };
}

async function read(request: Read, roots: Roots): Promise<Part> {
  const found = await readableAt(request.chat, roots);
  const target = targetOf(request.chat);
  const crew = await askLate("crew", { session: target.session }, roots.as);
  const mate = target.kind === "subagent" ? crew?.mates.find(({ conversation }) => conversation === target.conversation) : undefined;
  if (crew === undefined || (target.kind === "subagent" && mate === undefined)) throw refusal(NOT_THERE);
  const title = found.name.trim() || "New session";
  return {
    chat: { id: request.chat, name: mate ? `${mate.name} (subagent in ${title})` : title, ...(await placed(found, roots.root)) },
    ...(await partOf({ session: target.session, conversation: mate?.conversation ?? crew.main }, request, roots.as)),
  };
}
