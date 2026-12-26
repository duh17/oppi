// A message with files that comes by single calls, without a chat's socket: the share sheet makes a session, "resumes" it,
// uploads the files and sends the message as a `command`. The message goes the socket's own way (`Chat`), so whatever holds
// for one sent in a chat holds here. When the share fails, the session made for it is archived.

import { BACKGROUND_CONTEXT, type Ctx, type Host, type PiRoamPrincipal, reportError, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";
import { type LocalMachine, phoneKeyOf } from "./browse.ts";
import type { View } from "./chat.ts";
import { madeHere } from "./once.ts";
import { sessionNow } from "./places.ts";
import type { Plugins } from "./plugin-senders.ts";
import { archive, type AsServer, openSession } from "./session.ts";
import { Chat } from "./socket.ts";

/** How long archiving a failed share's session may take. */
const DROP_MS = 10_000;
/** Shares kept that never came to their message, the newest. */
const MOST = 200;

export class Shares {
  readonly #host: () => Pick<Host<PiRoamPrincipal>, "root">;
  /** Those that sent nothing yet, by phone and session; each lets the next try under the same key make a session of its own. */
  readonly #begun = new Map<string, () => void>();
  /** What is under way in a session, so that nothing takes it away while a message goes to it. */
  readonly #lines = new Map<string, Promise<unknown>>();

  constructor(host: () => Pick<Host<PiRoamPrincipal>, "root">) {
    this.#host = host;
  }

  #key(ctx: Ctx, id: string): string {
    return `${phoneKeyOf(ctx)} ${id}`;
  }

  async #inLine<T>(key: string, work: () => Promise<T>): Promise<T> {
    const before = this.#lines.get(key);
    const mine = (async () => {
      await before?.catch(() => {});
      return work();
    })();
    this.#lines.set(key, mine);
    try {
      return await mine;
    } finally {
      if (this.#lines.get(key) === mine) this.#lines.delete(key);
    }
  }

  /** `resume`: Pi Roam starts a session by itself, so this only says that the session is there, and that files come. */
  async begin(ctx: Ctx, id: string): Promise<JsonRecord> {
    await openSession(ctx, id);
    const forget = madeHere(ctx, id);
    if (this.#begun.size >= MOST) this.#begun.delete(this.#begun.keys().next().value!);
    if (forget) this.#begun.set(this.#key(ctx, id), forget);
    return { session: await sessionNow(ctx, id) };
  }

  /** The person has session `id` open: from now on it is a chat like any other. */
  opened(ctx: Ctx, id: string): void {
    this.#begun.delete(this.#key(ctx, id));
  }

  /** Runs `upload` for session `id`. */
  async upload<T>(ctx: Ctx, id: string, upload: () => Promise<T>): Promise<T> {
    try {
      return await upload();
    } catch (error) {
      await this.#failed(ctx, id);
      throw error;
    }
  }

  /** Sends `prompt` to session `id`: the frames that answer it. */
  async send(ctx: Ctx, id: string, prompt: JsonRecord, { asServer, local, plugins }: { asServer: AsServer; local: LocalMachine; plugins: Plugins }): Promise<JsonRecord[]> {
    // The app sends a message whose answer was lost again: only by its turn is it known for the same.
    if (typeof prompt.clientTurnId !== "string" || prompt.clientTurnId === "") throw new Error("A message sent this way needs a turn id.");
    const key = this.#key(ctx, id);
    const frames = await this.#inLine(key, async () => {
      const said: JsonRecord[] = [];
      const chat = await Chat.open(await openSession(ctx, id), (frame) => void said.push(frame as JsonRecord), () => {}, ctx, asServer, local, undefined, undefined, plugins);
      try {
        await chat.command(prompt);
      } finally {
        await chat.close();
      }
      // From "accepted" on Pi Roam may have it, whatever comes then.
      if (said.some(({ type }) => type === "turn_ack")) this.#begun.delete(key);
      return said.filter(({ type }) => type === "command_result" || type === "turn_ack");
    }).catch(async (error: unknown) => {
      await this.#failed(ctx, id);
      throw error;
    });
    if (frames.some(({ success }) => success === false)) await this.#failed(ctx, id);
    return frames;
  }

  /** Archives session `id` when it was made for a share that sent nothing, and nobody else wrote there. Never more: it may hold something else. */
  async #failed(ctx: Ctx, id: string): Promise<void> {
    const key = this.#key(ctx, id);
    if (!this.#begun.has(key)) return;
    // As the person, but not only as long as their phone listens: it may be gone, which is why this failed.
    const as = { principal: ctx.principal as PiRoamPrincipal };
    const work = async (own: Ctx) => {
      const forget = this.#begun.get(key);
      if (forget === undefined || !(await isUnused(own, id))) return;
      await archive(own, id);
      this.#begun.delete(key);
      forget();
    };
    try {
      await this.#inLine(key, () => this.#host().root((own) => work(own as Ctx), withAbortSignal(AbortSignal.timeout(DROP_MS), BACKGROUND_CONTEXT), as));
    } catch (error) {
      reportError("oppi.mobile: archiving the session of a share that failed", error, ctx);
    }
  }
}

/** Whether nothing was ever said in session `id`, and nothing waits there. */
async function isUnused(ctx: Ctx, id: string): Promise<boolean> {
  const read = withTicks((await openSession(ctx, id)).feed, "read");
  if (read === undefined) return false;
  const watch = await read.view.watch(ctx);
  try {
    const view = watch.value as View | null;
    const waiting = view?.docs["pi.inbox"] as { items?: readonly unknown[] } | undefined;
    return view !== null && view.entries.length === 0 && view.docs["pi.live"]?.run === undefined && !waiting?.items?.length;
  } finally {
    await watch.stop();
  }
}
