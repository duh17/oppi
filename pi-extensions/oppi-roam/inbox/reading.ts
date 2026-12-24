// Reading a session on the phone reads it in Pi Roam: Roam's own read mark (`ReadAt`), which only its page sets
// otherwise. The app says which chat it has open, not whether it is in front, so an answer that comes meanwhile counts
// as read once the phone has kept the chat open for longer than iOS lets an app in the background do, or once it left
// the chat and still answers elsewhere.

import { type Ctx, type Host, isChordError, MyMarks, type NativeWatchable, type PiRoamPrincipal, type SessionId, withAbortSignal, type Writable } from "@earendil-works/pi-roam/v1";
import { ReadAt, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { isGone, keep, refused } from "../phone/follow.ts";
import type { OpenSocket, PairedPhone } from "../phone/phones.ts";
import { allowed, sessionAt } from "../phone/session.ts";
import { lasting, over } from "./lasting.ts";

type Needs = {
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly phones: NativeWatchable<readonly PairedPhone[] | undefined>;
  readonly lookingMs: number;
  /** Set to look again after a time. */
  readonly clock: Writable<object>;
};

/** Marks read, as each phone's person, what they read in the chats phones have open, until `ctx` ends. */
export async function markReading(needs: Needs, ctx: Ctx): Promise<void> {
  const { host, phones } = needs;
  const chats = new Map<OpenSocket, AbortController>();
  await lasting("reading on the phone", ctx, () =>
    keep([phones], ctx, () => {
      const open = new Set(phones.value?.flatMap((phone) => phone.open));
      for (const chat of chats.keys()) if (!open.has(chat)) chats.delete(chat);
      for (const phone of phones.value ?? [])
        for (const chat of phone.open) {
          if (chat.session === undefined || chat.session.includes(".") || chats.has(chat)) continue;
          const stop = new AbortController();
          chats.set(chat, stop);
          const its = withAbortSignal(stop.signal, ctx) as Ctx;
          const principal = { kind: "person", person: phone.person, name: phone.name, signIn: phone.signIn } as PiRoamPrincipal;
          // It ends by itself when the chat closes.
          void lasting("reading on the phone", its, async () => {
            try {
              await host.root((own) => readChat(needs, phone.device, chat, own as Ctx), its, { principal });
            } catch (error) {
              if (!refused(error) && !isGone(error)) throw error;
            }
            stop.abort();
          });
        }
      return {};
    }, () => {}),
  );
}

async function readChat({ phones, lookingMs, clock }: Needs, device: string, chat: OpenSocket, ctx: Ctx): Promise<void> {
  const session = chat.session as SessionId;
  const [held, marks] = await Promise.all([sessionAt(ctx, session), ctx.get(MyMarks, {})]);
  const activity = allowed(held.activity, "read it");
  const openNow = () => phones.value?.find((phone) => phone.device === device)?.open ?? [];
  let read: number | undefined;
  /** The newest answer not read yet, and since when it is there. */
  let fresh: { readonly answer: number; readonly since: number } | undefined;
  let timer: NodeJS.Timeout | undefined;
  const mark = async (value: number) => {
    try {
      await marks.set({ workspace: session, row: session, mark: ReadAt.name, value }, ctx);
    } catch (error) {
      // Another device read further: the mark only rises.
      const key = isChordError(error, "invalid") ? (error.details as { message?: { key?: string } } | undefined)?.message?.key : undefined;
      if (key !== "markBelow" && !over(ctx)) throw error;
    }
  };
  try {
    await keep([activity, phones, clock], ctx, async () => {
      clearTimeout(timer);
      const answer = (activity.value.summary as SessionSummary | null)?.answeredAt ?? 0;
      const open = openNow().includes(chat);
      // What was there when they opened it is read by opening it.
      let seen = read === undefined;
      if (!seen && answer > (read ?? 0)) {
        if (fresh?.answer !== answer) fresh = { answer, since: performance.now() };
        const left = fresh.since + lookingMs - performance.now();
        if (!open) seen = (await Promise.all(openNow().map((other) => other.answers()))).includes(true);
        else if (left <= 0) seen = await chat.answers();
        else timer = setTimeout(() => wake(clock), left);
      }
      if (seen) {
        if (answer > 0) await mark(answer);
        read = answer;
      }
      return open ? {} : undefined;
    }, () => {});
  } finally {
    clearTimeout(timer);
  }
}

const wake = (clock: Writable<object>) => {
  try {
    clock.set({});
  } catch {
    // This part ended while the timer ran.
  }
};
