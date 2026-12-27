// Saved agents another plugin has (`docs/plugins.md`, "Saved agents"): which of the sessions a phone lists each of them works in,
// and their pictures. A list never waits for it: its rows go out as they are, and those an agent works in are sent once
// more when that plugin has said so. What it says is asked for as the phone's person, and nothing of it is taken on trust.

import { createHash } from "node:crypto";
import { checkValue, type Ctx, type Host, type PiRoamPrincipal, type RegistryTable, type SignInId, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { type HttpResponse, isJsonValue } from "@earendil-works/pi-roam/v1/server";
import type { WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { isOneEmoji, type JsonRecord } from "../core/oppi.js";
import { Icon, PICTURE_MAX, PictureId } from "../icons/contract.ts";
import { oppiMobile } from "../plugin.ts";
import { bytesAnswer } from "./files.ts";
import { cut } from "./text.ts";

export type SavedAgents = {
  /** Of `sessions`, all of one list, those a saved agent works in: its id under `/agents`, and its icon if it has one. */
  readonly sessions: (sessions: readonly string[], ctx: Ctx) => Promise<Readonly<Record<string, { readonly agent: string; readonly icon?: Icon }>>>;
  /** The WebP or PNG named `ia_` and its SHA-256 in base64url, if the person may see an agent that has it. */
  readonly picture: (picture: string, ctx: Ctx) => Promise<Uint8Array | undefined>;
};
export const PhoneAgents = oppiMobile.registry<SavedAgents, readonly SavedAgents[]>("agents", { version: 1 });
export const composeAgents = (table: RegistryTable<SavedAgents>): readonly SavedAgents[] => table.map(({ value }) => value);

/** Who is asked now, and the host to ask them on. */
export type Agents = { readonly host: Pick<Host<PiRoamPrincipal>, "root">; readonly given: () => readonly SavedAgents[] };

const SESSIONS_MS = 3_000;
const PICTURE_MS = 5_000;
/** Rows kept, the newest. */
const MOST = 5_000;
const ID_MAX = 100;
const UNSEEN = /[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}]/gu;

/** What `work` answers as `ctx`'s person; undefined when it fails or takes longer than `ms`. */
async function answerOf<T>({ host }: Agents, ms: number, work: (ctx: Ctx) => Promise<T>, ctx: Ctx): Promise<T | undefined> {
  const limit = AbortSignal.timeout(ms);
  const late = new Promise<undefined>((resolve) => limit.addEventListener("abort", () => resolve(undefined), { once: true }));
  try {
    return await Promise.race([host.root((own) => work(own as Ctx), withAbortSignal(limit, ctx), { principal: ctx.principal as PiRoamPrincipal }), late]);
  } catch {
    return undefined;
  }
}

/** `value` as an icon the app can draw, with nothing else in it. */
function iconOf(value: unknown): Icon | undefined {
  if (checkValue(Icon, value) !== undefined) return undefined;
  const icon = value as Icon;
  if (icon.kind === "emoji") return isOneEmoji(icon.value) ? { kind: icon.kind, value: icon.value } : undefined;
  return icon.kind === "symbol" ? { kind: icon.kind, name: icon.name } : { kind: icon.kind, assetId: icon.assetId };
}
/** The fields of a session's row (`agentId`, `agentIcon`) of what a plugin said of it. */
function fieldsOf(value: unknown): JsonRecord | undefined {
  const { agent, icon } = (value ?? {}) as { readonly agent?: unknown; readonly icon?: unknown };
  const agentId = typeof agent === "string" ? cut(agent.slice(0, 2 * ID_MAX).replace(UNSEEN, "").trim(), ID_MAX) : "";
  if (agentId === "") return undefined;
  const agentIcon = iconOf(icon);
  return { agentId, ...(agentIcon ? { agentIcon } : {}) };
}

/** What is known for each person's rows: another person may see the session and not the agent. */
const told = new Map<string, JsonRecord>();
const toldTo = ({ principal }: Pick<Ctx, "principal">, session: string) => `${(principal as { person?: string } | undefined)?.person} ${session}`;
/** The agent of `session` as far as it is known, for its row. Left out until then: the app keeps what it has. */
export const lastAgent = (ctx: Pick<Ctx, "principal">, session: string): JsonRecord => told.get(toldTo(ctx, session)) ?? {};

/** Asks each plugin once for all of `sessions`; those an agent works in, each with the fields of its row as text. */
async function learn(agents: Agents, sessions: readonly string[], ctx: Ctx): Promise<Map<string, string>> {
  const found = new Map<string, string>();
  const given = agents.given();
  if (given.length === 0 || sessions.length === 0) return found;
  const answers = await Promise.all(
    given.map(async (each) =>
      answerOf(agents, SESSIONS_MS, async (own) => {
        const answer: unknown = await each.sessions([...sessions], own);
        if (typeof answer !== "object" || answer === null || !isJsonValue(answer)) throw new Error("no answer");
        return new Map(sessions.flatMap((session) => {
          const fields = Object.hasOwn(answer, session) ? fieldsOf((answer as unknown as JsonRecord)[session]) : undefined;
          return fields ? [[session, fields] as const] : [];
        }));
      }, ctx),
    ),
  );
  // Switched off or changed meanwhile: whoever is there now is asked by `agentsChanged`.
  if (agents.given() !== given) return found;
  for (const session of sessions) {
    const fields = answers.find((answer) => answer?.has(session))?.get(session);
    const key = toldTo(ctx, session);
    if (fields === undefined) {
      if (answers.every((answer) => answer !== undefined)) told.delete(key);
      continue;
    }
    told.delete(key);
    told.set(key, fields);
    if (told.size > MOST) told.delete(told.keys().next().value!);
    found.set(session, JSON.stringify(fields));
  }
  return found;
}

type Rows = {
  /** The sessions the stream tells of. */
  readonly listed: () => readonly string[];
  /** Sends the rows of `sessions` again. */
  readonly tell: (sessions: readonly string[]) => Promise<void>;
};
type Follower = { readonly again: () => void; readonly older: (sessions: readonly string[]) => void };
/** The event streams open now, by the phone's sign-in. */
const streams = new Map<SignInId | undefined, Set<Follower>>();
const signInOf = (ctx: Pick<Ctx, "principal">) => (ctx.principal as { readonly signIn?: SignInId } | undefined)?.signIn;

/**
 * Until `socket` closes, has the rows it told of corrected once an agent is known for them. It answers how to ask for
 * some that were just sent; those that come while one question is out wait for the next, which is for all of them.
 */
export function followAgents(socket: WebSocketHandle, agents: Agents, { listed, tell }: Rows, ctx: Ctx): (sessions: readonly string[]) => void {
  let waiting = new Set<string>();
  let asking = false;
  /** What this stream itself has sent: another one of the same person may have been told before it. */
  const sent = new Map<string, string>();
  /** Those that went to the phone by themselves, and were not listed since. */
  const asked = new Set<string>();
  const isOpen = () => socket.readyState === socket.OPEN;
  const run = async () => {
    while (waiting.size > 0 && isOpen()) {
      const sessions = [...waiting];
      waiting = new Set();
      const found = await learn(agents, sessions, ctx);
      const now = new Set(listed());
      // One that left the list meanwhile, such as an archived one, is not brought back.
      const news = [...found].filter(([session, fields]) => sent.get(session) !== fields && (now.has(session) || asked.has(session)));
      for (const [session, fields] of news) sent.set(session, fields);
      // It sends rows, and nothing of it leads back here.
      if (news.length > 0 && isOpen()) await tell(news.map(([session]) => session));
    }
  };
  const ask = (sessions: readonly string[]) => {
    for (const session of sessions) waiting.add(session);
    if (asking) return;
    asking = true;
    void run().catch(() => {}).finally(() => (asking = false));
  };
  const follower: Follower = {
    again: () => {
      sent.clear();
      ask([...listed(), ...asked]);
    },
    older: (sessions) => {
      const known = new Set(listed());
      const fresh = sessions.filter((session) => !known.has(session) && !asked.has(session));
      for (const session of fresh) asked.add(session);
      ask(fresh);
    },
  };
  const signIn = signInOf(ctx);
  const open = streams.get(signIn) ?? new Set();
  streams.set(signIn, open.add(follower));
  socket.once("close", () => {
    open.delete(follower);
    if (open.size === 0) streams.delete(signIn);
  });
  return (sessions) => {
    for (const session of sessions) asked.delete(session);
    ask(sessions);
  };
}
/** `sessions` went to the phone by themselves, such as an older one it opens: those its stream doesn't list are asked for once. */
export function sentRows(sessions: readonly string[], ctx: Pick<Ctx, "principal">): void {
  for (const { older } of streams.get(signInOf(ctx)) ?? []) older(sessions);
}
/** A plugin with agents came, went or changed. */
export function agentsChanged(): void {
  told.clear();
  for (const open of streams.values()) for (const { again } of open) again();
}

/** What picture `bytes` are, by themselves. */
const typeOf = (bytes: Buffer) =>
  bytes.toString("latin1", 0, 8) === "\x89PNG\r\n\x1a\n" ? "image/png" : bytes.toString("latin1", 0, 4) === "RIFF" && bytes.toString("latin1", 8, 12) === "WEBP" ? "image/webp" : undefined;

/** `GET /icon-assets/:asset` for one no project has: an agent's. One nobody has, one not theirs and one that is no picture answer alike. */
export async function agentPicture(agents: Agents, picture: string, ctx: Ctx): Promise<HttpResponse | undefined> {
  if (checkValue(PictureId, picture) !== undefined) return undefined;
  for (const each of agents.given()) {
    const given: unknown = await answerOf(agents, PICTURE_MS, (own) => each.picture(picture, own), ctx);
    if (!(given instanceof Uint8Array) || given.byteLength > PICTURE_MAX) continue;
    const bytes = Buffer.from(given);
    const type = typeOf(bytes);
    // The app keeps it under this name for good.
    if (type !== undefined && `ia_${createHash("sha256").update(bytes).digest("base64url")}` === picture) return bytesAnswer(type, bytes);
  }
  return undefined;
}
