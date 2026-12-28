// What alerts must not forget: each phone's push registration, what it was told, and which alerts each person wants.
// Private to the owner, like the phones' own file beside it.

import { randomBytes } from "node:crypto";
import { closeSync, fsyncSync, openSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import type { PushRegistration } from "../core/oppi.js";

export type Switch = "requests" | "failures" | "answers";
/** An alert someone wants: of what comes after `since`. `working`: the sessions with a run under way then. */
export type Wanted = { readonly since: number; readonly working?: readonly string[] };
/**
 * What a person wants as it is stored. `sessions` was one switch for failures and answers, and stays on while either is, so
 * that a version from before still finds it. It alone, as from there, means failures.
 */
type StoredWants = {
  readonly requests?: Wanted;
  readonly sessions?: Wanted & { readonly answers?: Wanted; readonly noFailures?: true };
};
type PhoneAlerts = {
  /** None since the relay retired its send token: the app registers anew when it next connects, and hears then. */
  readonly registration?: PushRegistration;
  /** The relay its send token is for: it goes to no other. */
  readonly relay: string;
  /** When it first registered: it gets nothing older. */
  readonly from: number;
  /** The newest things it was told of, or was seen to show. */
  readonly told: readonly string[];
};
/** A registration no longer used, and the relay its send token is for. */
export type Retired = { readonly registration: PushRegistration; readonly relay: string };
type Stored = {
  readonly phones: Readonly<Record<string, PhoneAlerts>>;
  readonly wants: Readonly<Record<string, StoredWants>>;
  /** When each failed run was first seen, by its alert's key, the newest last. */
  readonly failures: Readonly<Record<string, number>>;
  /** What was done about each failed session, by `failures.ts`'s key, the newest last; and since when each person's are watched. */
  readonly attended?: Readonly<Record<string, Attended>>;
  readonly watched?: Readonly<Record<string, number>>;
  /** When notices went out in the last day, by the chat they came from and by the person they went to; and who wants none. */
  readonly notices?: Readonly<Record<string, readonly number[]>>;
  readonly noNotices?: readonly string[];
};
/** One failure of `session`, first seen `at`, of the run its message at `touchedAt` began. */
export type Attended = {
  readonly person: string;
  readonly session: string;
  readonly touchedAt: number;
  readonly at: number;
  /** Its entry in the Inbox. */
  readonly request?: string;
  /** Nothing is left to do: it works again, was seen, or is none of the person's. */
  readonly over?: true;
};

/** Far more than can still come up again: a session has one newest answer, and old requests are answered or expired. */
const TOLD_MAX = 1000;
const MINUTE_MS = 60_000;
const DAY_MS = 24 * 60 * MINUTE_MS;
type Limits = readonly { readonly most: number; readonly ms: number }[];
/**
 * How many notices a chat may send and a person get, each in so many milliseconds. A person's leave most of what a device
 * may get of all alerts (`PUSH_DEVICE_BUDGET`) to answers, failures and questions, however many chats send some.
 */
export const NOTICES: Record<"chat" | "person", Limits> = {
  chat: [{ most: 1, ms: MINUTE_MS }, { most: 5, ms: 60 * MINUTE_MS }],
  person: [{ most: 4, ms: MINUTE_MS }, { most: 30, ms: DAY_MS }],
};
/** Those of a chat in a project whose owner allows `perHour`: only its person's hold it back within a minute. */
export const raised = (perHour: number): Limits => [{ most: perHour, ms: 60 * MINUTE_MS }];
const FAILURES_MAX = 200;
const ATTENDED_MAX = 500;
const RETRY_MS = 500;
const RETRY_MAX_MS = 30_000;

function readStored(file: string): Stored {
  try {
    return JSON.parse(readFileSync(file, "utf8")) as Stored;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return { phones: {}, wants: {}, failures: {} };
    throw error;
  }
}

export class AlertStore {
  readonly #file: string;
  readonly #log: (words: string) => void;
  #stored: Stored;
  #dirty = false;
  #retry: NodeJS.Timeout | undefined;
  #waitMs = RETRY_MS;
  #stopped = false;

  constructor(file: string, log: (words: string) => void = () => {}) {
    this.#file = file;
    this.#log = log;
    this.#stored = readStored(file);
  }

  /** Stops any pending write retry after this store's owner closes, making one last attempt if dirty. */
  stop(): void {
    this.#stopped = true;
    clearTimeout(this.#retry);
    this.#retry = undefined;
    if (!this.#dirty) return;
    try {
      this.#write(this.#stored);
    } catch (error) {
      this.#log(`saving alerts: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  #write(stored: Stored): void {
    const temporary = `${this.#file}.${randomBytes(6).toString("hex")}.tmp`;
    const fd = openSync(temporary, "wx", 0o600);
    try {
      writeFileSync(fd, JSON.stringify(stored), "utf8");
      fsyncSync(fd);
    } catch (error) {
      closeSync(fd);
      try { unlinkSync(temporary); } catch {}
      throw error;
    }
    closeSync(fd);
    try {
      renameSync(temporary, this.#file);
    } catch (error) {
      try { unlinkSync(temporary); } catch {}
      throw error;
    }
    this.#dirty = false;
    this.#waitMs = RETRY_MS;
    clearTimeout(this.#retry);
    this.#retry = undefined;
  }

  #scheduleRetry(): void {
    if (this.#stopped || this.#retry !== undefined) return;
    const delay = this.#waitMs;
    this.#waitMs = Math.min(RETRY_MAX_MS, this.#waitMs * 2);
    this.#retry = setTimeout(() => {
      this.#retry = undefined;
      if (this.#stopped || !this.#dirty) return;
      try {
        this.#write(this.#stored);
      } catch (error) {
        this.#log(`saving alerts: ${error instanceof Error ? error.message : String(error)}`);
        this.#scheduleRetry();
      }
    }, delay);
    this.#retry.unref?.();
  }

  #save(change: Partial<Stored>, soft = false): void {
    const stored = { ...this.#stored, ...change };
    if (!soft) {
      this.#write(stored);
      this.#stored = stored;
      return;
    }
    this.#stored = stored;
    this.#dirty = true;
    try {
      this.#write(stored);
    } catch (error) {
      this.#log(`saving alerts: ${error instanceof Error ? error.message : String(error)}`);
      this.#scheduleRetry();
    }
  }

  get devices(): readonly string[] {
    return Object.keys(this.#stored.phones);
  }

  phone(device: string): PhoneAlerts | undefined {
    return Object.hasOwn(this.#stored.phones, device) ? this.#stored.phones[device] : undefined;
  }

  /** Whether `person`, whose phones are `devices`, has chosen no alert yet, off neither, and no phone of theirs had push on. */
  isNew(person: string, devices: readonly string[]): boolean {
    return !Object.hasOwn(this.#stored.wants, person) && this.hearsNotices(person) && devices.every((device) => this.phone(device) === undefined);
  }

  /**
   * Keeps `registration` for `relay` in place of the phone's earlier one, which it returns when its send token is another.
   * `begins`: a new person (`isNew`), who hears of requests and failures from now on, with the sessions at work.
   */
  register(registration: PushRegistration, relay: string, begins?: { readonly person: string; readonly working: readonly string[] }): Retired | undefined {
    const before = this.phone(registration.deviceId);
    const now = Date.now();
    const kept = { registration, relay, from: before?.from ?? now, told: before?.told ?? [] };
    const wants = begins && { ...this.#stored.wants, [begins.person]: { requests: { since: now }, sessions: { since: now, ...(begins.working.length ? { working: begins.working } : {}) } } };
    this.#save({ phones: { ...this.#stored.phones, [registration.deviceId]: kept }, ...(wants ? { wants } : {}) });
    return before?.registration && before.registration.sendToken !== registration.sendToken ? { registration: before.registration, relay: before.relay } : undefined;
  }

  /** Drops phone `device`'s registration while `sendToken` is still its own, and keeps what it was told. */
  retire(device: string, sendToken: string | undefined): PushRegistration | undefined {
    const phone = this.phone(device);
    if (phone?.registration === undefined || phone.registration.sendToken !== sendToken) return undefined;
    const { registration, ...kept } = phone;
    this.#save({ phones: { ...this.#stored.phones, [device]: kept } }, true);
    return registration;
  }

  /** Forgets phone `device` with all it was told: unpaired, or its alerts turned off. */
  forget(device: string): Retired | undefined {
    const phone = this.phone(device);
    if (phone === undefined) return undefined;
    const { [device]: _gone, ...phones } = this.#stored.phones;
    this.#save({ phones }, true);
    return phone.registration && { registration: phone.registration, relay: phone.relay };
  }

  told(device: string, key: string): void {
    const phone = this.phone(device);
    if (phone === undefined || phone.told.includes(key)) return;
    this.#save({ phones: { ...this.#stored.phones, [device]: { ...phone, told: [...phone.told, key].slice(-TOLD_MAX) } } }, true);
  }

  /** Whether `person` gets notices, as everybody does who hasn't turned them off. */
  hearsNotices(person: string): boolean {
    return !this.#stored.noNotices?.includes(person);
  }

  hearNotices(person: string, on: boolean): void {
    const others = (this.#stored.noNotices ?? []).filter((each) => each !== person);
    this.#save({ noNotices: on ? others : [...others, person] });
  }

  /** The notices of the last day; one from the future, by a clock set back since, counts no more. */
  #noticesNow(now: number): Record<string, readonly number[]> {
    return Object.fromEntries(
      Object.entries(this.#stored.notices ?? {}).flatMap(([key, all]) => {
        const lately = all.filter((at) => at <= now && at > now - DAY_MS);
        return lately.length ? [[key, lately]] : [];
      }),
    );
  }

  /** Milliseconds until chat or person `id` may have another notice; 0 when now. `limits`: others than everybody's. */
  noticeWait(of: keyof typeof NOTICES, id: string, now = Date.now(), limits: Limits = NOTICES[of]): number {
    const lately = this.#noticesNow(now)[`${of}:${id}`] ?? [];
    return Math.max(0, ...limits.map(({ most, ms }) => (lately.at(-most) ?? 0) + ms - now));
  }

  /** Counts a notice of `chat` to `people`, sent or not: a try costs the phone's share of pushes too. */
  noticed(chat: string, people: readonly string[], now = Date.now()): void {
    const all = this.#noticesNow(now);
    for (const key of [`chat:${chat}`, ...new Set(people.map((person) => `person:${person}`))]) all[key] = [...(all[key] ?? []), now];
    this.#save({ notices: all }, true);
  }

  /** When the failed run of alert `key` was first seen: now, unless it was before. */
  failedAt(key: string): number {
    const known = this.#stored.failures[key];
    if (known !== undefined) return known;
    const now = Date.now();
    this.#save({ failures: Object.fromEntries([...Object.entries(this.#stored.failures), [key, now] as const].slice(-FAILURES_MAX)) }, true);
    return now;
  }

  /** Since when `person`'s sessions are watched for failures: from the first time this is asked. */
  watchedSince(person: string): number {
    const { watched = {} } = this.#stored;
    const known = Object.hasOwn(watched, person) ? watched[person] : undefined;
    if (known !== undefined) return known;
    const now = Date.now();
    this.#save({ watched: { ...watched, [person]: now } }, true);
    return now;
  }

  get attended(): Readonly<Record<string, Attended>> {
    return this.#stored.attended ?? {};
  }

  attend(key: string, now: Attended): void {
    const { [key]: _before, ...others } = this.attended;
    this.#save({ attended: Object.fromEntries([...Object.entries(others), [key, now] as const].slice(-ATTENDED_MAX)) }, true);
  }

  wants(person: string): Partial<Record<Switch, Wanted>> {
    const { requests, sessions } = this.#storedWants(person);
    const { answers, noFailures, ...failures } = sessions ?? {};
    return { ...(requests ? { requests } : {}), ...(sessions && !noFailures ? { failures: failures as Wanted } : {}), ...(answers ? { answers } : {}) };
  }

  #storedWants(person: string): StoredWants {
    return Object.hasOwn(this.#stored.wants, person) ? (this.#stored.wants[person] ?? {}) : {};
  }

  /** Turns alert `which` of `person` on, or off without `wanted`. */
  want(person: string, which: Switch, wanted: Wanted | undefined): void {
    const { requests: _requests, sessions: _sessions, ...others } = this.#storedWants(person);
    const now: Partial<Record<Switch, Wanted | undefined>> = { ...this.wants(person), [which]: wanted };
    const { requests, failures, answers } = now;
    const either = failures ?? answers;
    const sessions = either && { ...either, ...(answers ? { answers } : {}), ...(failures ? {} : { noFailures: true as const }) };
    this.#save({ wants: { ...this.#stored.wants, [person]: { ...others, ...(requests ? { requests } : {}), ...(sessions ? { sessions } : {}) } } });
  }
}
