// Alerts for phones that are away: each thing `due.ts` gives goes once to each of the person's phones that registered,
// sealed for that phone by Oppi's own push code (`protocol/push/spec.md`). The relay named in `oppi.mobile.alerts.json`
// passes it on and can't read it.

import { createPrivateKey } from "node:crypto";
import { type Ctx, type Host, Locate, type NativeWatchable, NOT_ASKED, type PersonId, type PiRoamPrincipal, type SignInId, until, withAbortSignal, Workspace, type WorkspaceId, type Writable } from "@earendil-works/pi-roam/v1";
import type { HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { checkPushRegistration, type IdentityMaterial, type JsonRecord, type PushNotification, PushSender, type SessionPush } from "../core/oppi.js";
import { keep } from "../phone/follow.ts";
import type { OpenSocket, PairedPhone, Pairings } from "../phone/phones.ts";
import { openSessions } from "../phone/places.ts";
import { devicesDue, type Due, dueNow, wordless } from "./due.ts";
import { lasting, over } from "./lasting.ts";
import { openInbox } from "./requests.ts";
import type { AlertStore, Retired, Switch } from "./store.ts";

/** All in milliseconds. */
export type Pace = {
  /** How long something is due before a phone hears of it: a glance at the desktop, or a quick answer there, comes first. */
  readonly quiet: number;
  /**
   * How long a phone with the chat open must go on answering before it counts as shown there. Longer than iOS lets an app
   * in the background keep its sockets while an agent works (about 30 seconds).
   */
  readonly looking: number;
  /** Between two looks at a phone that shows something else, or two tries of a push; doubled for each more try. */
  readonly again: number;
};
export const PACE: Pace = { quiet: 5_000, looking: 40_000, again: 30_000 };
const RARELY_MS = 15 * 60_000;
/** How many alerts are read at once: each may start its session's process. */
const AT_ONCE = 8;
/** How long one alert may take to read what it says: a session on a machine that is away must not hold up the others. */
const READ_MS = 20_000;

type Needs = {
  readonly store: AlertStore;
  readonly identity: IdentityMaterial;
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly phones: NativeWatchable<readonly PairedPhone[] | undefined>;
  readonly pairings: NativeWatchable<Pairings | undefined>;
  /** Changes with everything here a page shows or a loop reads. */
  readonly changed: Writable<object>;
  /** Whether the phone that signed in so has the Inbox open. */
  readonly inboxOpen: (signIn: SignInId) => boolean;
  readonly log: (words: string) => void;
  readonly pace: Pace;
};

/** Shortens device ids in log context to `dev_` + 6 chars, matching Oppi's server logs. */
const shortIds = (context: Record<string, unknown> | undefined) =>
  Object.fromEntries(
    Object.entries(context ?? {}).map(([key, value]) => [
      key,
      typeof value === "string" && (key === "device" || key === "deviceId" || key === "approvedBy" || value.startsWith("dev_"))
        ? value.slice(0, 10)
        : value,
    ]),
  );

export class Alerts {
  readonly #needs: Needs;
  #relay: { readonly origin: string; readonly sender: PushSender } | undefined;
  /** The pushes on their way, by phone and alert, each until it is noted what became of it. */
  readonly #sending = new Map<string, Promise<boolean>>();

  constructor(needs: Needs) {
    this.#needs = needs;
  }

  /** What a page about alerts changes with. */
  get sources(): readonly NativeWatchable<unknown>[] {
    return [this.#needs.changed];
  }

  #tellChange(): void {
    try {
      this.#needs.changed.set({});
    } catch {
      // A timer or an answer that came after this part ended.
    }
  }

  /** Sends through `origin` from now on; undefined sends nothing. */
  setRelay(origin: string | undefined): void {
    if (origin === this.#relay?.origin) return;
    this.#relay = origin ? { origin, sender: this.#senderTo(origin) } : undefined;
    this.#tellChange();
  }

  #senderTo(origin: string): PushSender {
    const { store, identity, log } = this.#needs;
    return new PushSender(
      {
        getConfig: () => ({ push: { mode: "relay", relays: [origin] } }),
        getPushRegistrations: () =>
          store.devices.flatMap((device) => {
            const phone = store.phone(device);
            return phone?.registration && phone.relay === origin ? [phone.registration] : [];
          }),
        removePushRegistration: (device, sendToken) => store.retire(device, sendToken) ?? null,
      },
      { signingKey: createPrivateKey(identity.privateKeyPem), log: { info: () => {}, warn: (event, context) => log(`${event} ${JSON.stringify(shortIds(context))}`) } },
    );
  }

  /** Tells the relay `retired`'s send token is for, and no other, that it is no longer used; none while alerts have no relay. */
  #release(retired: Retired | undefined): void {
    if (retired === undefined || this.#relay === undefined) return;
    const { origin, sender } = this.#relay;
    (retired.relay === origin ? sender : this.#senderTo(retired.relay)).releasePermission(retired.registration);
  }

  wants(person: string, which: Switch): boolean {
    return this.#needs.store.wants(person)[which] !== undefined;
  }

  /** Turns alert `which` of `ctx`'s person on or off. On, it tells what comes from now on. */
  async want(which: Switch, on: boolean, ctx: Ctx): Promise<void> {
    const { person } = ctx.principal as Extract<PiRoamPrincipal, { kind: "person" }>;
    if (this.wants(person, which) === on) return;
    // A failure has no time of its own, only its run's start: a run under way now may still fail.
    const working =
      on && which === "sessions" ? (await until(await openSessions(ctx), () => true, ctx)).rows.flatMap(({ row, attention }) => (attention === "working" ? [row as string] : [])) : undefined;
    this.#needs.store.want(person, which, on ? { since: Date.now(), ...(working?.length ? { working } : {}) } : undefined);
    this.#tellChange();
  }

  /** Whether alerts reach the phone that signed in so. */
  reach(signIn: SignInId | undefined): "on" | "phoneOff" | "noRelay" {
    if (this.#relay === undefined) return "noRelay";
    const phone = this.#needs.phones.value?.find((each) => each.signIn === signIn);
    return phone && this.#registered(phone.device) ? "on" : "phoneOff";
  }

  #registered(device: string) {
    const phone = this.#needs.store.phone(device);
    return phone?.registration && phone.relay === this.#relay?.origin ? { ...phone, registration: phone.registration } : undefined;
  }

  /** `PUT /me/push-registration`, as Oppi's server answers it. */
  register(signIn: SignInId | undefined, body: JsonRecord): HttpResponse {
    const answer = (status: number, value: JsonRecord): HttpResponse => ({ kind: "json", status, value: value as never });
    const phone = this.#needs.phones.value?.find((each) => each.signIn === signIn);
    if (phone === undefined) return answer(403, { error: "Push registration requires a paired device credential" });
    if (this.#relay === undefined) return answer(409, { error: "push_disabled" });
    const { origin, sender } = this.#relay;
    const { fingerprint, publicKeyRaw } = this.#needs.identity;
    const now = Date.now();
    const checked = checkPushRegistration({ body, deviceId: phone.device, devicePublicKey: phone.key, serverFingerprint: fingerprint, primaryRelay: origin, now });
    if (!checked.ok) return answer(checked.status, { error: checked.error });
    if (sender.isSendTokenGone(checked.sendToken)) return answer(410, { error: "send_token_gone" });
    const { keyId, publicKey, sendToken, events, suites, pq } = checked;
    const registration = { deviceId: phone.device, keyId, publicKey, sendToken, registeredAt: now, events, suites, ...(pq ? { pqKeyId: pq.keyId, pqPublicKey: pq.publicKey } : {}) };
    this.#release(this.#needs.store.register(registration, origin));
    this.#tellChange();
    return answer(200, { serverPublicKey: publicKeyRaw, keyId });
  }

  /** `DELETE /me/push-registration`. */
  unregister(signIn: SignInId | undefined): HttpResponse {
    const phone = this.#needs.phones.value?.find((each) => each.signIn === signIn);
    if (phone) this.#forget(phone.device);
    return { kind: "json", status: 200, value: { ok: true } };
  }

  #forget(device: string): void {
    if (this.#needs.store.phone(device) === undefined) return;
    this.#release(this.#needs.store.forget(device));
    this.#tellChange();
  }

  /** Once `run` has ended: what was on its way is sent and noted. Unnoted, the next run would send it again. */
  async settled(): Promise<void> {
    await Promise.allSettled(this.#sending.values());
    this.#needs.store.stop();
  }

  /** Tells phones what is due until `ctx` ends. */
  async run(ctx: Ctx): Promise<void> {
    const { store, phones, pairings, changed, host } = this.#needs;
    // Apart from what people want to hear, and from Roam's Inbox and sessions: trouble with those must not hold this up.
    const devices = lasting("news of devices", ctx, () => this.#follow([pairings, phones, changed], async () => (pairings.value ? devicesDue(pairings.value) : []), undefined, ctx));
    const people = new Map<PersonId, { readonly stop: AbortController; readonly done: Promise<void> }>();
    const stop = (person: PersonId) => {
      const running = people.get(person);
      people.delete(person);
      running?.stop.abort();
      return running?.done;
    };
    try {
      await lasting("alerts", ctx, () =>
        keep([phones, changed], ctx, () => {
          // Unknown is not unpaired: the phone part may just be starting.
          if (phones.value === undefined) return {};
          const paired = new Set(phones.value.map(({ device }) => device));
          for (const device of store.devices) if (!paired.has(device)) this.#forget(device);
          // Also while no phone of theirs gets any: a failure's time is when it was first seen (`AlertStore.failedAt`).
          const reached = phones.value.filter(({ person }) => Object.keys(store.wants(person)).length > 0);
          for (const person of people.keys()) if (!reached.some((phone) => phone.person === person)) void stop(person);
          for (const { person, name, signIn } of reached) {
            if (people.has(person)) continue;
            const controller = new AbortController();
            const its = withAbortSignal(controller.signal, ctx) as Ctx;
            const principal = { kind: "person", person, name, signIn } as PiRoamPrincipal;
            const done = lasting("a person's alerts", its, () => host.root((own) => this.#watch(person, own as Ctx), its, { principal }));
            people.set(person, { stop: controller, done });
          }
          return {};
        }, () => {}),
      );
    } finally {
      await Promise.all([devices, ...[...people.keys()].map(stop)]);
    }
  }

  /** Follows what `person` may be told of, and tells it. */
  async #watch(person: PersonId, ctx: Ctx): Promise<void> {
    const { store, phones, changed } = this.#needs;
    const [inbox, sessions] = await Promise.all([openInbox(ctx), openSessions(ctx)]);
    const look = () =>
      dueNow({ person, wants: store.wants(person), inbox, sessions: sessions.value.rows, failedAt: (key) => store.failedAt(key) }, ctx);
    await this.#follow([inbox.revision, sessions, phones, changed], look, person, ctx);
  }

  /** Tells the phones of `person`, or every one, what `look` finds due, now and after each change of `sources`. */
  async #follow(sources: readonly NativeWatchable<unknown>[], look: () => Promise<Due[]>, person: PersonId | undefined, ctx: Ctx): Promise<void> {
    const { phones } = this.#needs;
    // Times here are the process's own: the computer's clock may be set meanwhile.
    const heard = new Map<string, number>();
    const failed: Failed = new Map();
    let timer: NodeJS.Timeout | undefined;
    try {
      await keep(sources, ctx, async () => {
        clearTimeout(timer);
        const due = await look();
        const now = performance.now();
        const keys = new Set(due.map(({ key }) => key));
        for (const key of heard.keys()) if (!keys.has(key)) heard.delete(key);
        for (const { key } of due) if (!heard.has(key)) heard.set(key, now);
        const activePhones = (phones.value ?? []).filter((phone) => person === undefined || phone.person === person);
        const liveIds = new Set(activePhones.flatMap((phone) => due.map((each) => idOf(phone.device, each))));
        for (const id of failed.keys()) if (!liveIds.has(id)) failed.delete(id);
        let next = Number.POSITIVE_INFINITY;
        const turns = activePhones
          .flatMap((phone) => due.map(async (each) => ({ id: idOf(phone.device, each), device: phone.device, due: each, again: await this.#turn(phone, each, heard.get(each.key) ?? now, failed, ctx) })));
        const ready: Ready[] = [];
        for (const { again, ...each } of await Promise.all(turns))
          if (again === undefined) ready.push(each);
          else next = Math.min(next, again);
        next = Math.min(next, ...(await this.#sendAll(ready.slice(0, AT_ONCE), failed, look, ctx)));
        if (ready.length > AT_ONCE) next = 0;
        if (next !== Number.POSITIVE_INFINITY && !over(ctx)) timer = setTimeout(() => this.#tellChange(), Math.max(100, next - performance.now()));
        return {};
      }, () => {});
    } finally {
      clearTimeout(timer);
    }
  }

  /** When to look again at `due` for `phone`, first heard of at `heard`; undefined when it is to be told now. */
  async #turn(phone: PairedPhone, due: Due, heard: number, failed: Failed, ctx: Ctx): Promise<number | undefined> {
    const { store, inboxOpen, pace } = this.#needs;
    const { device } = phone;
    const id = idOf(device, due);
    const never = Number.POSITIVE_INFINITY;
    // On its way since before this loop began again.
    await this.#sending.get(id);
    const registered = this.#registered(device);
    if (over(ctx) || registered === undefined || due.at <= registered.from || due.security?.about === device || registered.told.includes(due.key)) return never;
    const now = performance.now();
    const again = failed.get(id)?.again ?? 0;
    if (now < again) return again;
    if (due.security) return undefined;
    if (now < heard + pace.quiet) return heard + pace.quiet;
    const showing = due.request && inboxOpen(phone.signIn) ? phone.open : phone.open.filter(({ session }) => session !== undefined && session === due.chat);
    if (showing.length > 0) {
      if (now < heard + pace.looking) return heard + pace.looking;
      if (await anyAnswers(showing)) {
        store.told(device, due.key);
        return never;
      }
    } else if (due.request && (await anyAnswers(phone.open))) {
      // The app is in front, where it shows no alert for a request: it goes once the app is put away.
      return now + pace.again;
    }
    return undefined;
  }

  /**
   * Sends `ready` in its order, what they say read side by side: sessions that can't be read hold up the others once, not
   * one after another. Answers when to try again those that did not go out.
   */
  async #sendAll(ready: readonly Ready[], failed: Failed, look: () => Promise<Due[]>, ctx: Ctx): Promise<number[]> {
    const { store, pace } = this.#needs;
    const words = new Map<string, Promise<Words>>();
    for (const { due } of ready) if (!words.has(due.key)) words.set(due.key, this.#read(due, ctx));
    let line: Promise<unknown> = Promise.resolve();
    const sent = ready.map(async ({ id, device, due }) => {
      const before = line;
      const one = (async () => {
        await before;
        const done = await this.#send(device, due, (await words.get(due.key)) ?? "unread", look, ctx);
        if (done === "told") store.told(device, due.key);
        return done !== "failed";
      })().finally(() => this.#sending.delete(id));
      line = one;
      this.#sending.set(id, one);
      if ((await one) || over(ctx)) return [];
      const tries = (failed.get(id)?.tries ?? 0) + 1;
      const again = performance.now() + Math.min(RARELY_MS, pace.again * 2 ** (tries - 1));
      failed.set(id, { tries, again });
      return [again];
    });
    return (await Promise.all(sent)).flat();
  }

  async #read(due: Due, ctx: Ctx): Promise<Words> {
    const { host } = this.#needs;
    const reading = withAbortSignal(AbortSignal.timeout(READ_MS), ctx) as Ctx;
    try {
      const words = await host.root((own) => due.words(own as Ctx), reading, { principal: ctx.principal as PiRoamPrincipal });
      if (words === undefined) return "nothing";
      if (due.security) return words;
      return (await this.#isPrivate(due, reading)) ? wordless(words as SessionPush, due) : words;
    } catch (error) {
      this.#logFailed(error, ctx);
      return "unread";
    }
  }

  /** One alert that failed holds up no other. */
  #logFailed(error: unknown, ctx: Ctx): void {
    if (!over(ctx)) this.#needs.log(`an alert: ${error instanceof Error ? error.message : String(error)}`);
  }

  /**
   * `told`: taken by the relay, or nothing for this person or app, for good. `over`: dealt with since it was due. Else it
   * is to be tried again.
   */
  async #send(device: string, due: Due, words: Words, look: () => Promise<Due[]>, ctx: Ctx): Promise<"told" | "over" | "failed"> {
    if (words === "nothing") return "told";
    if (words === "unread" || over(ctx)) return "failed";
    try {
      // The last thing before it goes: reading and the alerts before this one took time.
      if (!(await look()).some(({ key }) => key === due.key)) return "over";
    } catch (error) {
      this.#logFailed(error, ctx);
      return "failed";
    }
    const registration = this.#registered(device)?.registration;
    if (over(ctx) || registration === undefined) return "failed";
    const result = await this.#relay?.sender.send(registration, words);
    // Null: an app that can't show it. Gone: the phone registers anew when it next connects, and hears then.
    return result === null || result?.status === "delivered" ? "told" : "failed";
  }

  /** Whether `due` may say nothing of its session: in a place Pi Roam has as Private, Global too, or nobody can tell. */
  async #isPrivate({ from }: Due, ctx: Ctx): Promise<boolean> {
    if (from === undefined) return true;
    try {
      return await this.#needs.host.root(async (root) => {
        const { located } = await root.get(Locate, { ...NOT_ASKED, workspace: from as WorkspaceId });
        const at = await until(located, () => true, root);
        if (at.kind !== "ready") return true;
        for (const { workspace, kind } of at.path) {
          const { info } = await root.get(Workspace, { workspace });
          const now = await until(info, () => true, root);
          // Only private projects/containers are redacted here; normal unshared sessions (`shared: false`) are not.
          if (!now.present || (kind !== SessionWorkspace.name && now.private)) return true;
        }
        return false;
      }, ctx);
    } catch (error) {
      if (!over(ctx)) this.#needs.log(`whether a session is private: ${error instanceof Error ? error.message : String(error)}`);
      return true;
    }
  }
}

/** An alert to be sent to a phone now. */
type Ready = { readonly id: string; readonly device: string; readonly due: Due };
/** What an alert says; `nothing` when it is none for this person after all, `unread` when that can't be told now. */
type Words = PushNotification | "nothing" | "unread";
const idOf = (device: string, { key }: Due) => `${device} ${key}`;
/** The pushes that did not go out, by phone and alert: how often, and when to try again. */
type Failed = Map<string, { readonly tries: number; readonly again: number }>;

const anyAnswers = async (sockets: readonly OpenSocket[]) => (await Promise.all(sockets.map((socket) => socket.answers()))).includes(true);
