// Alerts for phones that are away: each thing `due.ts` gives goes once to each of the person's phones that registered,
// sealed for that phone by Oppi's own push code (`protocol/push/spec.md`). The relay named in `oppi.mobile.alerts.json`
// passes it on and can't read it.

import { createPrivateKey } from "node:crypto";
import { awaitWithContext, type Ctx, type Host, type NativeWatchable, type PersonId, type PiRoamPrincipal, type SignInId, Locate, NOT_ASKED, until, withAbortSignal, type Writable, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { checkPushRegistration, type IdentityMaterial, type JsonRecord, oneLine, type PushNotification, type PushRegistration, PushSender, type SessionPush } from "../core/oppi.js";
import { keep } from "../phone/follow.ts";
import type { OpenSocket, PairedPhone, Pairings } from "../phone/phones.ts";
import { openSessions } from "../phone/places.ts";
import { about, APART_MS, devicesDue, type Due, dueNow, failuresDue, fitted, isPrivate, manyFailed, type Said, within, wordless, WORDLESS_NOTICE } from "./due.ts";
import { watchFailures } from "./failures.ts";
import { atMost, lasting, over, READ_MS } from "./lasting.ts";
import { openInbox } from "./requests.ts";
import { type AlertStore, raised, type Retired, type Switch } from "./store.ts";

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
  /** How long a phone that heard of `FEW` failures waits for the next, which then come as one; a minute when left out. */
  readonly crowd?: number;
  /** Between two requests of one session, or two failures of it, as on an Oppi server; a minute when left out. */
  readonly apart?: number;
};
export const PACE: Pace = { quiet: 5_000, looking: 40_000, again: 30_000 };
const RARELY_MS = 15 * 60_000;
/** How many alerts are read at once: each may start its session's process. */
const AT_ONCE = 8;
/** Failures told one by one: with more at once, as when a provider is out, one alert says how many. */
const FEW = 3;
const CROWD_MS = 60_000;

type JsonAnswer = Extract<HttpResponse, { kind: "json" }>;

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
  /** How many notices an hour a chat in a project may send, by the project's id, where that is more than everybody's. */
  readonly noticesPerHour?: () => Readonly<Record<string, number>>;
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
  readonly #sending = new Map<string, Promise<unknown>>();
  readonly #reading = atMost(AT_ONCE);
  /** Of their own: many sessions that fail together, as when their machine is away, hold up no question. */
  readonly #readingFailures = atMost(AT_ONCE);
  /** When each phone was told of a failure lately. */
  readonly #failures = new Map<string, readonly number[]>();
  /** When each phone was last told of what comes at most once a minute (`turnOf`). */
  readonly #turns = new Map<string, number>();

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

  wants(person: string, which: Switch | "notices"): boolean {
    if (which === "notices") return this.#needs.store.hearsNotices(person);
    return this.#needs.store.wants(person)[which] !== undefined;
  }

  /** Turns alert `which` of `ctx`'s person on or off. On, it tells what comes from now on. */
  async want(which: Switch | "notices", on: boolean, ctx: Ctx): Promise<void> {
    const { person } = ctx.principal as Extract<PiRoamPrincipal, { kind: "person" }>;
    if (this.wants(person, which) === on) return;
    if (which === "notices") {
      this.#needs.store.hearNotices(person, on);
      return this.#tellChange();
    }
    const working = on && which === "failures" ? await this.#working(ctx) : undefined;
    this.#needs.store.want(person, which, on ? { since: Date.now(), ...(working?.length ? { working } : {}) } : undefined);
    this.#tellChange();
  }

  /** The sessions at work: a failure has no time of its own, only its run's start, so a run under way now may still fail. */
  async #working(ctx: Ctx): Promise<string[]> {
    return (await until(await openSessions(ctx), () => true, ctx)).rows.flatMap(({ row, attention }) => (attention === "working" ? [row as string] : []));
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

  /**
   * `PUT /me/push-registration`, as Oppi's server answers it. The first phone of a person who has chosen nothing turns on
   * what an Oppi server sends then: requests and failures.
   */
  async register(signIn: SignInId | undefined, body: JsonRecord, ctx: Ctx): Promise<JsonAnswer> {
    const answer = (status: number, value: JsonRecord): JsonAnswer => ({ kind: "json", status, value: value as never });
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
    const { store, phones, host, log } = this.#needs;
    const { person } = phone;
    const isNew = () => store.isNew(person, (phones.value ?? []).flatMap((each) => (each.person === person ? [each.device] : [])));
    const working = isNew()
      ? await host.root((own) => this.#working(own as Ctx), withAbortSignal(AbortSignal.timeout(READ_MS), ctx), { principal: ctx.principal as PiRoamPrincipal }).catch((error: unknown) => (log(`sessions at work: ${error instanceof Error ? error.message : String(error)}`), []))
      : [];
    // Asked again: they may have chosen meanwhile.
    this.#release(store.register(registration, origin, isNew() ? { person, working } : undefined));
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
          // Also while no phone of theirs gets any: a failure's time is when it was first seen (`AlertStore.failedAt`), and
          // it stands in the Inbox all the same.
          const reached = phones.value;
          for (const person of people.keys()) if (!reached.some((phone) => phone.person === person)) void stop(person);
          for (const { person, name, signIn } of reached) {
            if (people.has(person)) continue;
            const controller = new AbortController();
            const its = withAbortSignal(controller.signal, ctx) as Ctx;
            const principal = { kind: "person", person, name, signIn } as PiRoamPrincipal;
            // Side by side: none holds another up.
            const alerts = lasting("a person's alerts", its, () => host.root((own) => this.#watch(person, own as Ctx), its, { principal }));
            const failures = lasting("a person's alerts of failures", its, () => host.root((own) => this.#watchFailed(person, own as Ctx), its, { principal }));
            const entries = lasting("a person's failed sessions", its, () => host.root((own) => watchFailures({ ...this.#needs, reading: this.#readingFailures }, person, own as Ctx), its, { principal }));
            const done = Promise.all([alerts, failures, entries]).then(() => {});
            people.set(person, { stop: controller, done });
          }
          return {};
        }, () => {}),
      );
    } finally {
      await Promise.all([devices, ...[...people.keys()].map(stop)]);
    }
  }

  /** Follows what `person` may be told of but for failures, and tells it. */
  async #watch(person: PersonId, ctx: Ctx): Promise<void> {
    const { store, host, phones, changed } = this.#needs;
    const [inbox, sessions] = await Promise.all([openInbox(ctx), openSessions(ctx)]);
    const look = () => dueNow({ person, wants: store.wants(person), inbox, sessions: sessions.value.rows, host }, ctx);
    await this.#follow([inbox.revision, sessions, phones, changed], look, person, ctx);
  }

  /** The same for `person`'s failed sessions. */
  async #watchFailed(person: PersonId, ctx: Ctx): Promise<void> {
    const { store, host, phones, changed } = this.#needs;
    const sessions = await openSessions(ctx);
    const look = async () => failuresDue({ person, wants: store.wants(person), sessions: sessions.value.rows, host, failedAt: (key) => store.failedAt(key) });
    await this.#follow([sessions, phones, changed], look, person, ctx);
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
        const taken = new Set<string>();
        for (const { again, ...each } of await Promise.all(turns)) {
          const turn = turnOf(each.device, each.due);
          // The second of two at once has its turn after the first.
          if (again !== undefined || (turn !== undefined && taken.has(turn))) next = Math.min(next, again ?? now + this.#apart);
          else {
            ready.push(each);
            if (turn !== undefined) taken.add(turn);
          }
        }
        next = Math.min(next, ...(await this.#sendAll(ready, failed, look, ctx)));
        if (next !== Number.POSITIVE_INFINITY && !over(ctx)) timer = setTimeout(() => this.#tellChange(), Math.max(100, next - performance.now()));
        return {};
      }, () => {});
    } finally {
      clearTimeout(timer);
    }
  }

  get #apart(): number {
    return this.#needs.pace.apart ?? APART_MS;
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
    const turn = this.#turns.get(turnOf(device, due) ?? "");
    if (turn !== undefined && now < turn + this.#apart) return turn + this.#apart;
    const crowd = pace.crowd ?? CROWD_MS;
    const lately = due.failure ? (this.#failures.get(device) ?? []).filter((at) => at > now - crowd) : [];
    return lately.length < FEW ? undefined : lately[0]! + crowd;
  }

  /**
   * Sends `ready` in its order, what they say read side by side: sessions that can't be read hold up the others once, not
   * one after another. Answers when to try again those that did not go out.
   */
  async #sendAll(ready: readonly Ready[], failed: Failed, look: () => Promise<Due[]>, ctx: Ctx): Promise<number[]> {
    const { store, pace } = this.#needs;
    const again = (id: string) => {
      const tries = (failed.get(id)?.tries ?? 0) + 1;
      const at = performance.now() + Math.min(RARELY_MS, pace.again * 2 ** (tries - 1));
      failed.set(id, { tries, again: at });
      return at;
    };
    const failures = Map.groupBy(ready.filter(({ due }) => due.failure), ({ device }) => device);
    const isCrowd = ({ device, due }: Ready) => due.failure === true && failures.get(device)!.length > FEW;
    const words = new Map<string, Promise<Words>>();
    for (const { due } of ready) if (!words.has(due.key)) words.set(due.key, this.#read(due, ctx));
    let line: Promise<unknown> = Promise.resolve();
    const crowds = [...failures.values()].filter((each) => isCrowd(each[0]!)).map(async (crowd) => {
      const one = this.#sendCrowd(crowd, words, look, ctx).finally(() => crowd.forEach(({ id }) => this.#sending.delete(id)));
      for (const { id } of crowd) this.#sending.set(id, one);
      const unsent = await one;
      return over(ctx) ? [] : unsent.map(({ id }) => again(id));
    });
    const sent = ready.filter((each) => !isCrowd(each)).map(async ({ id, device, due }) => {
      const before = line;
      const one = (async () => {
        await before;
        const said = (await words.get(due.key)) ?? "unread";
        const done = await this.#send(device, due, said, look, ctx);
        if (done === "told") {
          store.told(device, due.key);
          if (typeof said === "object" && said.as) store.told(device, said.as);
        }
        return done !== "failed";
      })().finally(() => this.#sending.delete(id));
      line = one;
      this.#sending.set(id, one);
      if ((await one) || over(ctx)) return [];
      return [again(id)];
    });
    return (await Promise.all([...sent, ...crowds])).flat();
  }

  /** Tells one phone of many failed sessions at once; answers those to try again. */
  async #sendCrowd(crowd: readonly Ready[], words: ReadonlyMap<string, Promise<Words>>, look: () => Promise<Due[]>, ctx: Ctx): Promise<readonly Ready[]> {
    const { store } = this.#needs;
    const { device } = crowd[0]!;
    const read = await Promise.all(crowd.map(async (each) => ({ ...each, said: (await words.get(each.due.key)) ?? "unread" })));
    const unread = read.filter(({ said }) => said === "unread");
    for (const { due, said } of read) if (said === "nothing") store.told(device, due.key);
    try {
      const due = new Set((await look()).map(({ key }) => key));
      const phone = this.#registered(device);
      const news = read.flatMap((each) => {
        if (typeof each.said !== "object" || !due.has(each.due.key)) return [];
        const { said } = each;
        if (!isOld(said, phone?.told ?? [])) return [{ ...each, said }];
        store.told(device, each.due.key);
        return [];
      });
      if (news.length === 0) return unread;
      const push = news.length === 1 ? news[0]!.said.push : manyFailed(news.at(-1)!.said.push as SessionPush, news.length);
      if (over(ctx) || phone === undefined || !(await this.#push(phone.registration, push, news.map(({ due }) => due)))) return [...unread, ...news];
      for (const { due, said } of news) for (const key of [due.key, ...(said.as ? [said.as] : [])]) store.told(device, key);
      return unread;
    } catch (error) {
      this.#logFailed(error, ctx);
      return crowd;
    }
  }

  /** Whether the relay took `push`, or the app can't show it, which is as good. */
  async #push(registration: PushRegistration, push: PushNotification, dues: readonly Due[]): Promise<boolean> {
    if (dues.some(({ failure }) => failure)) this.#failures.set(registration.deviceId, [...(this.#failures.get(registration.deviceId) ?? []).slice(1 - FEW), performance.now()]);
    const result = await this.#relay?.sender.send(registration, push);
    // Null: an app that can't show it. Gone: the phone registers anew when it next connects, and hears then.
    if (result !== null && result?.status !== "delivered") return false;
    const now = performance.now();
    for (const [turn, at] of this.#turns) if (now >= at + this.#apart) this.#turns.delete(turn);
    for (const due of dues) {
      const turn = turnOf(registration.deviceId, due);
      if (turn !== undefined) this.#turns.set(turn, now);
    }
    return true;
  }

  #read(due: Due, ctx: Ctx): Promise<Words> {
    return (due.failure ? this.#readingFailures : this.#reading)(() => this.#readNow(due, ctx));
  }

  async #readNow(due: Due, ctx: Ctx): Promise<Words> {
    const { host } = this.#needs;
    const reading = withAbortSignal(AbortSignal.timeout(READ_MS), ctx) as Ctx;
    try {
      const said = await host.root((own) => due.words(own as Ctx), reading, { principal: ctx.principal as PiRoamPrincipal });
      if (said === undefined) return "nothing";
      if (due.security) return said;
      const push = said.push as SessionPush;
      return { ...said, push: (await this.#isPrivate(due.from, reading)) ? wordless(push) : { ...push, body: fitted(push, push.body) } };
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
    const phone = this.#registered(device);
    if (over(ctx) || phone === undefined) return "failed";
    return isOld(words, phone.told) || (await this.#push(phone.registration, words.push, [due])) ? "told" : "failed";
  }

  /**
   * Sends the phones of `people` what an agent of `session` tells them, once: a run that waits for the answer can try again,
   * and one that is gone must not have it sent hours later. `on`: whether the session may still send any.
   */
  async notice({ session, people, title, body, on }: { readonly session: string; readonly people: readonly string[]; readonly title: string; readonly body: string; readonly on: () => Promise<boolean> }, ctx: Ctx): Promise<NoticeOutcome> {
    const { store, phones, host, pace } = this.#needs;
    const theirs = () => (phones.value ?? []).filter(({ person }) => people.includes(person));
    const reached = () => theirs().filter(({ person, device }) => store.hearsNotices(person) && this.#registered(device)?.registration.events.includes("notify"));
    const none = (): NoticeOutcome => ({ status: theirs().length === 0 ? "no_phone" : "off" });
    const limits = await this.#limitsOf(session, ctx);
    /** The wait that counts: the chat's own, or the shortest of the people it goes to. */
    const tooMany = (to: readonly { readonly person: string }[]): NoticeOutcome | undefined => {
      const wait = Math.max(store.noticeWait("chat", session, Date.now(), limits), Math.min(...to.map(({ person }) => store.noticeWait("person", person))));
      return wait > 0 ? { status: "too_many", retryAfterSeconds: Math.ceil(wait / 1000) } : undefined;
    };
    if (reached().length === 0) return none();
    const early = tooMany(reached());
    if (early) return early;

    const showing = (phone: PairedPhone) => phone.open.filter((socket) => socket.session === session);
    // An app put away a moment ago still has its sockets (`Pace.looking`): then it goes as soon as they close.
    const shown = () => reached().some((phone) => showing(phone).length > 0);
    // Where the owner allows more notices, they are of something at the door: they ring whatever the phone shows.
    const always = limits !== undefined;
    if (!always && shown()) {
      const looking = withAbortSignal(AbortSignal.timeout(pace.looking), ctx);
      await awaitWithContext(until(phones, () => !shown(), looking), looking).catch(() => {});
    }
    ctx.abortSignal?.throwIfAborted();
    const open = await Promise.all(reached().map(async (phone) => ({ phone, seen: !always && (await anyAnswers(showing(phone))) })));
    const away = open.flatMap(({ phone, seen }) => (seen ? [] : [phone]));
    if (away.length === 0) return open.length > 0 ? { status: "chat_open" } : none();

    const reading = withAbortSignal(AbortSignal.timeout(READ_MS), ctx) as Ctx;
    const isPrivate = await this.#isPrivate(session, reading);
    const ready = (
      await Promise.all(
        away.map(async ({ device, person, name, signIn }) => {
          // As the person: whoever may not open the chat now hears nothing of it.
          const its = await host.root((own) => about(session, own as Ctx), reading, { principal: { kind: "person", person, name, signIn } as PiRoamPrincipal }).catch(() => undefined);
          return its ? [{ device, person, ...noticePush(its, title, body, isPrivate) }] : [];
        }),
      )
    ).flat();
    if (ready.length === 0) return { status: "failed" };
    if (!(await on())) return { status: "off" };
    ctx.abortSignal?.throwIfAborted();
    // From here to the pushes nothing is waited for: two calls at once are counted as two.
    const still = ready.flatMap((each) => (reached().some(({ device, person }) => device === each.device && person === each.person) ? [{ ...each, phone: this.#registered(each.device)! }] : []));
    if (still.length === 0) return none();
    const late = tooMany(still);
    if (late) return late;
    const now = still.filter(({ person }) => store.noticeWait("person", person) === 0);
    store.noticed(session, now.map(({ person }) => person));
    const sent = await Promise.all(now.map(async ({ phone, push }) => this.#relay?.sender.send(phone.registration, push)));
    const devices = sent.filter((result) => result?.status === "delivered").length;
    // Held back by the device's own limit for all alerts, which doesn't say until when.
    if (sent.every((result) => result?.status === "throttled")) return { status: "too_many" };
    if (devices === 0) return { status: "failed" };
    return { status: "sent", devices, wordless: isPrivate, shortened: now.some(({ shortened }) => shortened) };
  }

  /** What a chat's notices are held to when a project it is in has a number of its own, the nearest one's; undefined: as every chat's. */
  async #limitsOf(session: string, ctx: Ctx): Promise<ReturnType<typeof raised> | undefined> {
    const perHour = this.#needs.noticesPerHour?.() ?? {};
    if (Object.keys(perHour).length === 0) return undefined;
    const reading = withAbortSignal(AbortSignal.timeout(READ_MS), ctx) as Ctx;
    const path = await this.#needs.host.root((root) => pathTo(session, root as Ctx), reading).catch(() => []);
    const most = path.map(({ workspace }) => perHour[workspace]).findLast((each) => each !== undefined);
    return most === undefined ? undefined : raised(most);
  }

  /** Whether an alert `from` there may say nothing of its session: in a place Pi Roam has as Private, Global too, or nobody can tell. */
  async #isPrivate(from: string | undefined, ctx: Ctx): Promise<boolean> {
    if (from === undefined) return true;
    try {
      return await this.#needs.host.root((root) => isPrivate(from, root), ctx);
    } catch (error) {
      if (!over(ctx)) this.#needs.log(`whether a session is private: ${error instanceof Error ? error.message : String(error)}`);
      return true;
    }
  }
}

/** What became of an agent's notice. `wordless`: it said only that there is one. */
export type NoticeOutcome =
  | { readonly status: "sent"; readonly devices: number; readonly wordless: boolean; readonly shortened: boolean }
  | { readonly status: "too_many"; readonly retryAfterSeconds?: number }
  | { readonly status: "chat_open" | "no_phone" | "off" | "failed" };

/** Room for the body stays beside the longest title and session name, as on an Oppi server (`session-push-notifier.ts`). */
const TITLE_BYTES = 160;
function noticePush({ subtitle, ...session }: { readonly sessionId: string; readonly subtitle: string; readonly workspaceId?: string }, title: string, body: string, isPrivate: boolean) {
  const [head, words] = isPrivate ? [WORDLESS_NOTICE.title, WORDLESS_NOTICE.body] : [oneLine(title) ?? "Notice", oneLine(body) ?? ""];
  const fields = { event: "notify" as const, ...session, title: within(head, TITLE_BYTES), ...(isPrivate ? {} : { subtitle }) };
  const said = fitted(fields, words);
  return { push: { ...fields, body: said }, shortened: fields.title !== head || said !== words };
}

/** An alert to be sent to a phone now. */
type Ready = { readonly id: string; readonly device: string; readonly due: Due };
/** What an alert says; `nothing` when it is none for this person after all, `unread` when that can't be told now. */
type Words = Said | "nothing" | "unread";
/** Whether a phone was `told` of this already, under another key. */
const isOld = ({ as }: Said, told: readonly string[]) => as !== undefined && told.includes(as);
const idOf = (device: string, { key }: Due) => `${device} ${key}`;
/** What a phone hears of at most once a minute: one session's failures, or its requests. */
const turnOf = (device: string, { session, failure }: Due) => (session === undefined ? undefined : `${device} ${failure ? "failed" : "asks"} ${session}`);
/** The pushes that did not go out, by phone and alert: how often, and when to try again. */
type Failed = Map<string, { readonly tries: number; readonly again: number }>;

/** The places from Global down to `workspace`; none when it isn't there. */
async function pathTo(workspace: string, root: Ctx) {
  const { located } = await root.get(Locate, { ...NOT_ASKED, workspace: workspace as WorkspaceId });
  const at = await until(located, () => true, root);
  return at.kind === "ready" ? at.path : [];
}

const anyAnswers = async (sockets: readonly OpenSocket[]) => (await Promise.all(sockets.map((socket) => socket.answers()))).includes(true);
