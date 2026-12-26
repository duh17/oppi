// The review comments of a chat, for the app's own diff: those of Pi Roam's Changes pane, read and changed through its
// `Vcs` as the phone's person, whose rights are what `Vcs` says. Nothing of them is kept here. `Vcs` comes with a plugin
// that can be off: the app hears of comments only while it is there (`capabilities.reviewComments`).

import { createHash } from "node:crypto";
import { type Ctx, type Host, isChordError, type PiRoamPrincipal, type SessionId, type Static, withTicks } from "@earendil-works/pi-roam/v1";
import { type HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { VcsBackends } from "@earendil-works/pi-roam/v1/server/vcs";
import { COMMENT_MAX, type Comment, type CommentId, QUOTE_LINES_MAX, type RevisionId, type Side, Vcs, type VcsRange } from "@earendil-works/pi-roam/v1/vcs";
import type { JsonRecord } from "../core/oppi.js";
import { type LocalMachine, openRoot, resolveSessionRoot } from "./browse.ts";
import { allowed, type AsServer, openSession, parseChatId } from "./session.ts";
import { sharingOf } from "./sharing.ts";
import { Chat } from "./socket.ts";
import { writtenOnPhone } from "./writing.ts";

type Revision = Static<typeof RevisionId>;
/** Whether Pi Roam's version control runs. Asked first: Pi Roam would wait for one that isn't there. */
export const reviewsHere = (host: Pick<Host<PiRoamPrincipal>, "usableRegistry">): boolean => host.usableRegistry(VcsBackends) !== undefined;

const reviewOf = (chat: string, ctx: Ctx) => ctx.get(Vcs, { session: parseChatId(chat).session as SessionId });

/** `comments` as the app reads them. `elsewhere`: on another repository than the one chat `chat` works in. */
async function shown(chat: string, comments: readonly Comment[], ctx: Ctx, local: LocalMachine): Promise<JsonRecord[]> {
  const { person } = ctx.principal as { person?: string };
  const here = comments.length === 0 ? undefined : await resolveSessionRoot(ctx, chat).then((at) => openRoot(ctx, at, local)).catch(() => undefined);
  here?.release();
  return comments.map(({ comment, parent, anchor, body, author, authorName, at, state }) => ({
    id: comment,
    ...(parent ? { thread: parent } : {}),
    path: anchor.path,
    side: anchor.side,
    line: anchor.line,
    endLine: anchor.endLine,
    quote: anchor.quote,
    body,
    author: author.kind,
    name: authorName || "Agent",
    mine: author.kind === "person" && author.person === person,
    at,
    state,
    ...(here && anchor.root === here.placedRoot && anchor.machine === here.root.machine ? {} : { elsewhere: true }),
  }));
}

/** Tells `tell` the comments of chat `chat` now and at each change, until the function it answers is called. */
export async function followReview(chat: string, tell: (comments: JsonRecord[]) => void, ctx: Ctx, local: LocalMachine): Promise<() => void> {
  const { comments } = await reviewOf(chat, ctx);
  const watch = await comments.watch(ctx);
  let last: Promise<void> = Promise.resolve();
  // One after another: the newest is told last.
  const say = () => (last = last.then(async () => tell(await shown(chat, watch.value.rows, ctx, local))));
  watch.start(async (call) => void (call.kind === "value" && (await say())));
  await say();
  return () => void watch.stop();
}

/** The longest line `Vcs` quotes (`Anchor`), which it doesn't export. */
const LINE_MAX = 4000;

const text = (value: unknown): string => (typeof value === "string" ? value : "");

/** `POST /sessions/:session/review`: one change (`action`), and the comments after it. */
export async function changeReview(request: Pick<HttpRequest, "params" | "json">, ctx: Ctx, asServer: AsServer, local: LocalMachine): Promise<JsonRecord> {
  const chat = request.params.session ?? "";
  const asked = ((await request.json()) ?? {}) as JsonRecord;
  const review = await reviewOf(chat, ctx);
  const comment = text(asked.comment) as CommentId;
  const body = text(asked.body);
  if (body.length > COMMENT_MAX) throw new Error(`This comment is too long. It can have ${COMMENT_MAX.toLocaleString("en-US")} characters at most.`);
  const change = async (): Promise<unknown> => {
    switch (asked.action) {
      case "comment": {
        const { machine, folder } = await resolveSessionRoot(ctx, chat);
        const at = { machine, folder } as Parameters<typeof review.stack>[0]["at"];
        // Vcs finds a comment again by its last line's text: one longer than it quotes ends where the quote does.
        const quote = (Array.isArray(asked.quote) ? asked.quote : []).slice(0, QUOTE_LINES_MAX).map(String);
        if (quote.some((each) => each.length > LINE_MAX)) throw new Error(`A line of more than ${LINE_MAX.toLocaleString("en-US")} characters can't have a comment.`);
        const line = Number(asked.line);
        const anchor = { path: text(asked.path), side: asked.side as Side, line, endLine: line + quote.length - 1, quote };
        return review.comment({ at, anchor: { ...anchor, range: await rangeOf(text(asked.commit), () => review.stack({ at }, ctx)) }, body }, ctx);
      }
      case "reply":
        return review.reply({ comment, body }, ctx);
      case "edit":
        return review.edit({ comment, body }, ctx);
      case "remove":
        return review.remove({ comment }, ctx);
      case "resolve":
        return review.resolve({ comment, resolved: asked.resolved !== false }, ctx);
      case "send": {
        const sharing = sharingOf(asked.sharing);
        // They go to the session's main agent, whichever of its chats is open.
        const open = await openSession(ctx, parseChatId(chat).session);
        allowed(withTicks(open.feed, "send"), "send to it");
        const main = await Chat.open(open, () => {}, () => {}, ctx, asServer, local);
        await main.allow(sharing).finally(() => main.close());
        await writtenOnPhone(asServer, open);
        // Of what is a draft now: one the app hasn't heard of yet would else be marked as sent under the id of a send without it.
        const { person } = ctx.principal as { person?: string };
        const drafts = (await review.list({}, ctx)).filter(({ state, author }) => state === "draft" && author.kind === "person" && author.person === person);
        const what = createHash("sha256").update(JSON.stringify(drafts.map((each) => [each.comment, each.body]))).digest("hex").slice(0, 32);
        return review.send({ requestId: `${text(asked.requestId).slice(0, 60)}:${what}` }, ctx);
      }
      default:
        throw new Error("There is no such change of a comment.");
    }
  };
  try {
    await change();
  } catch (error) {
    // Its words begin with the plugin's name, which says nothing to a person.
    if (isChordError(error) && error.message.startsWith("vcs: ")) throw new Error(sentence(error.message.slice(5)));
    throw error;
  }
  return { comments: await shown(chat, await review.list({}, ctx), ctx, local) };
}

const sentence = (words: string) => `${words.charAt(0).toUpperCase()}${words.slice(1)}.`;

/** What a comment is on: commit `commit`, else the uncommitted changes. */
async function rangeOf(commit: string, stack: () => ReturnType<Awaited<ReturnType<typeof reviewOf>>["stack"]>): Promise<VcsRange> {
  const read = await stack();
  const revisions = read.kind === "repository" ? read.stack.revisions : [];
  const found = revisions.find(({ kind, revision }) => (commit ? kind === "commit" && revision.startsWith(commit) : kind === "working"))?.revision;
  const revision = found ?? (commit as Revision);
  if (!revision) throw new Error("There are no uncommitted changes any more.");
  return { from: revision, to: revision };
}
