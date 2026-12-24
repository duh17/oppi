import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import type {
  LiveActivityCardPush,
  PushNotification,
  PushSender,
} from "./shared/push/push-sender.js";
import type { LiveActivityStateStore, PersistedCard } from "./live-activity-state-store.js";
import type { PushRegistration, Session } from "./types.js";

const log = createLogger({ base: { component: "live_activity" } });

/** The relay's bound on each count; more shows as this. */
export const LIVE_ACTIVITY_MAX_COUNT = 99;
/**
 * A working thread shows on the card once it has worked this long, so a run under a minute
 * never shows (no flicker). A thread that waits on the person shows at once.
 */
export const LIVE_ACTIVITY_SHOW_AFTER_MS = 60_000;
/**
 * A thread on the card that stops counts as finished only after it has stayed stopped this
 * long; until then the card still shows it running. Most threads stop and go again within a
 * few minutes (a reply, a wake, the next step), and each stop and restart would be two pushes.
 */
export const LIVE_ACTIVITY_FINISH_GRACE_MS = 2 * 60_000;
/** After the last thread on the card finishes, it says "All done" this long, then ends. */
export const LIVE_ACTIVITY_LINGER_MS = 10 * 60_000;
/** A burst of status changes is one push: the card settles this long after the last change, */
export const LIVE_ACTIVITY_SETTLE_MS = 5_000;
/** and no later than this after the first. */
export const LIVE_ACTIVITY_SETTLE_MAX_MS = 10_000;
/** Pushes to one device at least this far apart: the relay takes 3 a minute. */
export const LIVE_ACTIVITY_MIN_GAP_MS = 20_000;
/**
 * A routine update (what runs or finished, nothing about what waits on the person) waits this
 * long after the device's last push, and goes with whatever changed meanwhile. Priority 5
 * pushes reach the phone when iOS chooses anyway, and this keeps a busy day of runs starting
 * and finishing inside the relay's Live Activity budget.
 */
export const LIVE_ACTIVITY_ROUTINE_GAP_MS = 5 * 60_000;
/** A card dims (Apple's stale date) this long after the server last reached it. */
export const LIVE_ACTIVITY_STALE_AFTER_SECONDS = 2 * 60 * 60;
/** A card that shows work and had no push this long gets its counts again before it dims. */
export const LIVE_ACTIVITY_REFRESH_MS = 105 * 60_000;
/** Apple ends a Live Activity after 8 hours; the server starts a new one if work goes on. */
export const LIVE_ACTIVITY_MAX_AGE_MS = 8 * 60 * 60 * 1000;
/** After a restart, sessions resume and settle this long before any device gets a push. */
const RECONCILE_DELAY_MS = 60_000;
/**
 * A suspended app can hold its streams open for about 90 seconds and miss what changed in
 * that time. A change this close before a device leaves gets pushed when it does.
 */
const LEAVE_GRACE_MS = 120_000;
/** After a failed send (relay or network down), try once more after this. */
const RETRY_AFTER_FAILURE_MS = 5 * 60_000;
/**
 * A restarted server keeps updating a card it remembers while it is younger than this, and
 * ends and restarts it only when it is nearer Apple's 8 hours: the margin covers a card that
 * started earlier than the server noted.
 */
export const LIVE_ACTIVITY_RESTORE_MAX_AGE_MS = 7.5 * 60 * 60 * 1000;
/** Cards are written to disk this long after the last change, so one burst is one write. */
const PERSIST_DEBOUNCE_MS = 2_000;
/** The relay takes a timer start in Unix seconds after 2020; an earlier one shows no timer. */
const SINCE_MIN_MS = Date.UTC(2020, 0, 1);

/**
 * What the card shows (protocol/push/spec.md "Live Activity"). Counts are threads: a top-level
 * session with its subagents, since a subagent is part of its lead's work, not another item.
 */
export interface LiveActivityCard {
  /** Threads on the card that work and wait on no one. */
  running: number;
  /** Threads where a session waits on the person: an approval, a question, a sign-in. */
  needsYou: number;
  /** Threads that were on the card and stopped since it came up. */
  finished: number;
  /**
   * Epoch ms the card's timer counts from: while anything needs you, when the longest wait
   * began; else when the longest-running thread began. None once all are done.
   */
  since?: number;
  /** The session that has waited longest, while anything needs you. */
  topSessionId?: string;
  /**
   * Every session that waits on the person, sorted. Not something the card shows (`sameCard`
   * skips it): it tells a new wait from one the card already counted.
   */
  waiting: string[];
}

/**
 * Something new waits on the person: more threads need you than the card shows, or a session
 * the card did not count as waiting now waits longest. That push goes at high priority and
 * without the routine wait. A wait that ends is routine: it goes with the next routine push,
 * since the person is most often in the app answering it, and each push shares the phone's
 * daily pool with its alerts.
 */
function newWait(shown: LiveActivityCard | undefined, card: LiveActivityCard): boolean {
  if (card.needsYou === 0) return false;
  if (shown === undefined) return true;
  return (
    card.needsYou > shown.needsYou ||
    (card.topSessionId !== undefined &&
      card.topSessionId !== shown.topSessionId &&
      !shown.waiting.includes(card.topSessionId))
  );
}

function sameCard(a: LiveActivityCard | undefined, b: LiveActivityCard | undefined): boolean {
  if (a === undefined || b === undefined) return a === b;
  return (
    a.running === b.running &&
    a.needsYou === b.needsYou &&
    a.finished === b.finished &&
    a.since === b.since &&
    a.topSessionId === b.topSessionId
  );
}

/** A thread the board has seen active. */
interface BoardThread {
  /** When the thread last became active (a session in it working or blocked), epoch ms. */
  activeSince: number;
  /** On the card: active a minute, or it waited on the person. Stays until it finishes. */
  shown: boolean;
  /** A shown thread with no session working or waiting since then, not yet finished. */
  stoppedAt?: number;
}

/**
 * The card's model, folded from the live sessions each time the notifier settles. One per
 * server: every phone's card shows the same thing.
 *
 * A thread shows once it has been active a minute, or as soon as it waits on the person, and
 * stays until no session in it has worked or waited for `LIVE_ACTIVITY_FINISH_GRACE_MS`: then
 * it counts as finished. Until then it shows as running, and work that resumes keeps it on the
 * card as if it never stopped. The card lasts from the first thread that shows until
 * `LIVE_ACTIVITY_LINGER_MS` after the last one finished with none shown since: then it is gone
 * and the finished count starts again.
 *
 * Only what the sessions look like when the notifier settles counts: a session that stops and
 * starts again inside one settle never stopped.
 */
export class LiveActivityBoard {
  private readonly threads = new Map<string, BoardThread>();
  private finished = 0;
  /** When the last thread on the card stopped, while none is on it. */
  private doneAt: number | undefined;

  /** The card for `sessions` at `now`; undefined when there is none. */
  observe(sessions: Iterable<Session>, now: number): LiveActivityCard | undefined {
    const byId = new Map<string, Session>();
    for (const session of sessions) byId.set(session.id, session);
    const active = new Map<string, { blocked: boolean; since: number }>();
    let top: { sessionId: string; since: number } | undefined;
    const waiting: string[] = [];
    for (const session of byId.values()) {
      const status = session.programStatus;
      if (status?.state !== "working" && status?.state !== "blocked") continue;
      const root = threadRoot(session, byId);
      const since = Math.min(status.since, now);
      const blocked = status.state === "blocked";
      const entry = active.get(root);
      if (entry) {
        entry.since = Math.min(entry.since, since);
        entry.blocked ||= blocked;
      } else {
        active.set(root, { blocked, since });
      }
      if (blocked) {
        waiting.push(session.id);
        if (!top || since < top.since) top = { sessionId: session.id, since };
      }
    }
    waiting.sort();

    let running = 0;
    let needsYou = 0;
    let runningSince = Infinity;
    for (const [root, thread] of this.threads) {
      if (active.has(root)) continue;
      if (!thread.shown) {
        this.threads.delete(root);
        continue;
      }
      thread.stoppedAt ??= now;
      if (now - thread.stoppedAt >= LIVE_ACTIVITY_FINISH_GRACE_MS) {
        this.threads.delete(root);
        this.finished += 1;
      } else {
        running += 1;
        runningSince = Math.min(runningSince, thread.activeSince);
      }
    }

    for (const [root, entry] of active) {
      let thread = this.threads.get(root);
      if (!thread) {
        thread = { activeSince: entry.since, shown: false };
        this.threads.set(root, thread);
      }
      thread.stoppedAt = undefined;
      if (entry.blocked || now - thread.activeSince >= LIVE_ACTIVITY_SHOW_AFTER_MS) {
        thread.shown = true;
      }
      if (!thread.shown) continue;
      if (entry.blocked) {
        needsYou += 1;
      } else {
        running += 1;
        runningSince = Math.min(runningSince, thread.activeSince);
      }
    }

    if (running + needsYou > 0) {
      this.doneAt = undefined;
    } else if (this.finished > 0) {
      this.doneAt ??= now;
      if (now - this.doneAt >= LIVE_ACTIVITY_LINGER_MS) {
        this.finished = 0;
        this.doneAt = undefined;
      }
    }
    if (running + needsYou + this.finished === 0) return undefined;

    const card: LiveActivityCard = {
      running: Math.min(running, LIVE_ACTIVITY_MAX_COUNT),
      needsYou: Math.min(needsYou, LIVE_ACTIVITY_MAX_COUNT),
      finished: Math.min(this.finished, LIVE_ACTIVITY_MAX_COUNT),
      waiting,
    };
    if (needsYou > 0 && top) {
      card.since = top.since;
      card.topSessionId = top.sessionId;
    } else if (running > 0) {
      card.since = runningSince;
    }
    return card;
  }

  /**
   * When the card would change with no session change: the next thread to reach its minute or
   * to finish, or the end of the "All done" linger.
   */
  nextChangeAt(): number | undefined {
    let at = this.doneAt === undefined ? Infinity : this.doneAt + LIVE_ACTIVITY_LINGER_MS;
    for (const thread of this.threads.values()) {
      if (!thread.shown) at = Math.min(at, thread.activeSince + LIVE_ACTIVITY_SHOW_AFTER_MS);
      else if (thread.stoppedAt !== undefined) {
        at = Math.min(at, thread.stoppedAt + LIVE_ACTIVITY_FINISH_GRACE_MS);
      }
    }
    return at === Infinity ? undefined : at;
  }
}

/** The thread's top-level session id, or the topmost ancestor id when that session is gone. */
function threadRoot(session: Session, byId: ReadonlyMap<string, Session>): string {
  let current = session;
  const seen = new Set<string>([current.id]);
  let parentId = current.launch?.parentSessionId;
  while (parentId) {
    const parent = byId.get(parentId);
    if (!parent || seen.has(parentId)) return parentId;
    seen.add(parentId);
    current = parent;
    parentId = current.launch?.parentSessionId;
  }
  return current.id;
}

/** Resolves when `work` does or after `ms`, whichever is first; `work` keeps running. */
async function within(work: Promise<unknown>, ms: number): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  await Promise.race([
    work,
    new Promise<void>((resolve) => {
      timer = setTimeout(resolve, ms);
    }),
  ]);
  clearTimeout(timer);
}

interface DeviceState {
  /**
   * `none`: no card, as far as this server knows; the next work starts one. `unknown`: the
   * phone drove the card while present, or the server restarted. `live`: this server started
   * the card. `gone`: the relay has no card to reach (the person dismissed it, Live Activities
   * are off, or the phone does not list this server): nothing goes out until the phone opens
   * Oppi again, where the app starts its own card.
   */
  activity: "none" | "unknown" | "live" | "gone";
  /**
   * `live`: when this server started the card. `unknown`: the earliest the card can have
   * started, so its 8-hour restart comes no later than Apple's end.
   */
  startedAt?: number;
  /** What the card shows: what was last delivered. Undefined: no card, or not known. */
  shown?: LiveActivityCard;
  lastSentAt: number;
  /** When the card's stale date was last pushed out: a delivered push, or the app as it left. */
  refreshedAt: number;
  /**
   * No start or update before this: a failure or a relay `429`. Kept apart from `endRetryAt`:
   * the relay's daily limit that stops an update leaves room for the end, so a long wait on
   * an update must not hold the card's end back.
   */
  retryAt: number;
  /** No end before this: a failure or a relay `429` of an end. */
  endRetryAt: number;
  timer?: ReturnType<typeof setTimeout>;
  sending: boolean;
}

export interface LiveActivityNotifierOptions {
  /** True while this paired device holds a live stream: the app drives its card itself. */
  isDevicePresent: (deviceId: string) => boolean;
  /** Sessions with a live runtime; their `programStatus` is current. */
  liveSessions: () => Iterable<Session>;
  /** The Needs you alert of a waiting session: the card's top line, sealed to each phone. */
  needsYouOf?: (sessionId: string) => PushNotification | undefined;
  /** Where the cards survive a restart; without it a restart forgets them. */
  state?: LiveActivityStateStore;
  now?: () => number;
}

/**
 * Keeps each away phone's Live Activity, one card per server for all its agents, in step with
 * `LiveActivityBoard` through the push relay (protocol/push/spec.md "Live Activity").
 *
 * Only devices whose registration accepts Live Activities, and only while they hold no live
 * stream: a present app updates its own card, so the server never drives the same activity.
 * A push goes out only when what the card shows changes: a thread shows, stops, or starts or
 * stops waiting on the person. A burst of changes settles into one push, and pushes to one
 * device are at least 20 seconds apart. Something new waiting on the person goes at once at
 * APNs priority 10; anything else, a wait that ends included, waits 5 minutes since the
 * device's last push and goes at 5. None alerts, so `SessionPushNotifier`'s Needs you stays
 * the one alert. The card says "All done" for ten minutes after the last thread stops, then
 * ends. Each push sets the card's stale date 2 hours out, so it dims when the server goes
 * quiet; a card that shows work and had no push for 1 hour 45 minutes gets one again before
 * then. A card is ended and started again before Apple's 8 hours run out while work goes on.
 *
 * A start goes out only when something is running (waiting alone has its alert) and this
 * server knows there is no card: it ended the last one, or the card went away. The relay
 * answering `no_activity` means it has no card to reach: then nothing more goes out to that
 * phone until it opens Oppi again, where the app starts a card itself. One exception: a card
 * the app drove whose update finds no token (the app may not have reported it) gets one start,
 * which replaces it on the phone; a refused start is final.
 */
export class LiveActivityNotifier {
  private readonly devices = new Map<string, DeviceState>();
  private readonly board = new LiveActivityBoard();
  private readonly now: () => number;
  /** The card as of the last settle; undefined while there is none. */
  private card: LiveActivityCard | undefined;
  private lastCardChangeAt = Number.NEGATIVE_INFINITY;
  /**
   * When the card last came up. Both the app and this server end the card when it goes, so no
   * card shown now started before this. Undefined until seen.
   */
  private cardRoseAt: number | undefined;
  /**
   * Whether a card coming up is work starting. False after `start` restored a card: the new
   * process sees the card come up from its own empty start as sessions resume, which says
   * nothing about the restored cards, so it must not re-date them. `start` seeds `cardRoseAt`
   * with the earliest restored start instead, which also dates the card of a device that was
   * not restored. True again once the card has gone here, as the cards then ended.
   */
  private cardRiseTrusted = true;
  /** The first status change the next settle folds in. */
  private settleFirstAt: number | undefined;
  private settleTimer: ReturnType<typeof setTimeout> | undefined;
  /** Settles when a thread reaches its minute or the linger runs out. */
  private wakeTimer: ReturnType<typeof setTimeout> | undefined;
  /** No push before this: after a restart, sessions resume first. */
  private holdUntil = 0;
  private stopped = false;
  /** False until `start` has read the saved cards; nothing is written before that. */
  private stateLoaded = false;
  private persistTimer: ReturnType<typeof setTimeout> | undefined;
  private lastPersisted: string | undefined;

  constructor(
    private readonly push: Pick<PushSender, "registrations" | "sendLiveActivity">,
    private readonly options: LiveActivityNotifierOptions,
  ) {
    this.now = options.now ?? Date.now;
  }

  /**
   * After a restart the server does not know what any card shows. Reconcile each device once,
   * a minute in so sessions resume first: a card left from before the restart ends when
   * nothing runs, and is updated otherwise. The relay answers `no_activity`, at no quota cost,
   * when there is no card.
   *
   * A card saved by the last process keeps its start time while it is under 7.5 hours old, so
   * work that goes on gets an update, not an end and a start (whose alert lights the screen).
   * With nothing saved, or a card that old, the card may be near Apple's 8 hours: it is ended
   * and, while work goes on, restarted. A phone whose card was gone stays left alone.
   */
  start(): void {
    const now = this.now();
    const saved = this.options.state?.load() ?? new Map<string, PersistedCard>();
    this.stateLoaded = true;
    this.holdUntil = now + RECONCILE_DELAY_MS;
    const restoredStarts: number[] = [];
    for (const registration of this.registrations()) {
      const device = this.device(registration.deviceId);
      const card = saved.get(registration.deviceId);
      if (!card || device.activity !== "unknown") continue;
      if (card.activity === "gone") {
        device.activity = "gone";
        device.startedAt = undefined;
      } else if (card.startedAt <= now && now - card.startedAt < LIVE_ACTIVITY_RESTORE_MAX_AGE_MS) {
        device.startedAt = card.startedAt;
        device.activity = card.activity;
        restoredStarts.push(card.startedAt);
      }
    }
    if (restoredStarts.length > 0) {
      this.cardRiseTrusted = false;
      this.cardRoseAt = Math.min(this.cardRoseAt ?? Infinity, ...restoredStarts);
    }
    this.settle();
    this.persistSoon();
  }

  /** Cancel every timer and write the cards down. Sends nothing; see `endLiveCards`. */
  stop(): void {
    this.stopped = true;
    clearTimeout(this.settleTimer);
    clearTimeout(this.wakeTimer);
    this.settleTimer = undefined;
    this.wakeTimer = undefined;
    for (const device of this.devices.values()) this.cancel(device);
    this.persistNow();
  }

  /**
   * End each card this server may have up, once, within `timeoutMs` in all: for a server that
   * stops for good, which would leave the card showing stale counts. Skips a device the app
   * drives (present) and one with a send in flight. Stops the notifier first, so no timer
   * races these sends. Never throws.
   */
  async endLiveCards(timeoutMs: number): Promise<void> {
    this.stop();
    const registrations = this.registrations();
    const ends: Promise<void>[] = [];
    for (const [deviceId, device] of this.devices) {
      const registration = registrations.find((entry) => entry.deviceId === deviceId);
      if (registration && !this.options.isDevicePresent(deviceId) && this.cardMayBeUp(device)) {
        ends.push(this.endCard(registration, device));
      }
    }
    await within(Promise.all(ends), timeoutMs);
    this.persistNow();
  }

  /**
   * End one device's card, best effort, within `timeoutMs`: for a device that is being revoked,
   * whose registration is about to go. Call it before the registration is removed, since a
   * send checks the registration when it starts. Resolves when the end is done or the time is
   * up; never throws. The app is not asked whether it drives the card: the device is leaving.
   */
  async endCardOf(deviceId: string, timeoutMs: number): Promise<void> {
    const registration = this.registrations().find((entry) => entry.deviceId === deviceId);
    const device = this.devices.get(deviceId);
    if (!registration || !device || !this.cardMayBeUp(device)) return;
    await within(this.endCard(registration, device), timeoutMs);
  }

  /** Whether this server may have a card up on the device. */
  private cardMayBeUp(device: DeviceState): boolean {
    if (device.sending) return false;
    if (device.activity === "live") return true;
    return device.activity === "unknown" && device.shown !== undefined;
  }

  /** One `end`, outside the flush cycle. A card the relay has no token for is gone as well. */
  private async endCard(registration: PushRegistration, device: DeviceState): Promise<void> {
    device.sending = true;
    try {
      if ((await this.send(registration, device, "end", device.shown)) !== "failed") {
        this.settleDevice(device, "none");
      }
    } catch (err: unknown) {
      log.warn("live_activity.send_failed", { error: safeErrorMessage(err) });
    } finally {
      device.sending = false;
    }
    this.persistSoon();
  }

  /** Write the cards this server believes are up, soon; a burst of changes is one write. */
  private persistSoon(): void {
    if (!this.stateLoaded || !this.options.state || this.persistTimer) return;
    this.persistTimer = setTimeout(() => {
      this.persistTimer = undefined;
      this.persistNow();
    }, PERSIST_DEBOUNCE_MS);
    this.persistTimer.unref?.();
  }

  private persistNow(): void {
    if (this.persistTimer) clearTimeout(this.persistTimer);
    this.persistTimer = undefined;
    const store = this.options.state;
    if (!this.stateLoaded || !store) return;
    const cards = new Map<string, PersistedCard>();
    for (const [deviceId, device] of this.devices) {
      if (device.activity === "gone") {
        cards.set(deviceId, { activity: "gone" });
      } else if (
        (device.activity === "live" || device.activity === "unknown") &&
        device.startedAt !== undefined
      ) {
        cards.set(deviceId, { activity: device.activity, startedAt: device.startedAt });
      }
    }
    const snapshot = JSON.stringify([...cards]);
    if (snapshot === this.lastPersisted) return;
    try {
      store.save(cards);
      this.lastPersisted = snapshot;
    } catch (err: unknown) {
      // A restart then falls back to ending and restarting the card.
      log.warn("live_activity.state_save_failed", { error: safeErrorMessage(err) });
    }
  }

  /** A session's program status changed: the card settles once the burst is over. */
  sessionsChanged(): void {
    if (this.stopped) return;
    const now = this.now();
    this.settleFirstAt ??= now;
    const at = Math.min(
      now + LIVE_ACTIVITY_SETTLE_MS,
      this.settleFirstAt + LIVE_ACTIVITY_SETTLE_MAX_MS,
    );
    clearTimeout(this.settleTimer);
    this.settleTimer = setTimeout(() => this.settle(), Math.max(0, at - now));
    this.settleTimer.unref?.();
  }

  /** Fold the sessions into the card now and bring every device toward it. */
  private settle(): void {
    if (this.stopped) return;
    clearTimeout(this.settleTimer);
    this.settleTimer = undefined;
    this.settleFirstAt = undefined;
    const now = this.now();
    const card = this.board.observe(this.options.liveSessions(), now);
    if (!sameCard(this.card, card)) {
      // A card this server started and has not ended may have outlived a short gap in the
      // work: dating it later would let it reach Apple's 8 hours before the server restarts it.
      if (this.card === undefined && this.cardRiseTrusted && !this.anyCardLive()) {
        this.cardRoseAt = now;
      }
      if (card === undefined) this.cardRiseTrusted = true;
      this.card = card;
      this.lastCardChangeAt = now;
    }
    clearTimeout(this.wakeTimer);
    this.wakeTimer = undefined;
    const wakeAt = this.board.nextChangeAt();
    if (wakeAt !== undefined) {
      this.wakeTimer = setTimeout(() => this.settle(), Math.max(0, wakeAt - now));
      this.wakeTimer.unref?.();
    }
    const deviceIds = new Set(this.registrations().map((entry) => entry.deviceId));
    for (const deviceId of this.devices.keys()) {
      if (!deviceIds.has(deviceId)) this.forget(deviceId);
    }
    for (const deviceId of deviceIds) this.schedule(deviceId);
  }

  /** Whether this server started a card that no delivered `end` has since removed. */
  private anyCardLive(): boolean {
    for (const device of this.devices.values()) if (device.activity === "live") return true;
    return false;
  }

  /**
   * A device opened its first or closed its last live stream. While present the app drives
   * the card and may start one, so a card that was gone may be back: the state starts over
   * when the device leaves.
   */
  presenceChanged(deviceId: string): void {
    if (!this.registrations().some((entry) => entry.deviceId === deviceId)) return;
    const device = this.device(deviceId);
    if (this.options.isDevicePresent(deviceId)) {
      this.cancel(device);
      return;
    }
    // The app drove the card until now: it ends it when the card goes and shows the card
    // otherwise, unless that changed while it may already have been suspended.
    const now = this.now();
    const recentChange = now - this.lastCardChangeAt < LEAVE_GRACE_MS;
    if (this.card === undefined && !recentChange) {
      this.settleDevice(device, "none");
    } else {
      device.startedAt = this.earliestCardStart(device);
      device.activity = "unknown";
      device.shown = recentChange ? undefined : this.card;
    }
    // The app pushes its card's stale date out as it goes to the background.
    device.refreshedAt = now;
    this.schedule(deviceId);
    this.persistSoon();
  }

  private registrations(): PushRegistration[] {
    return this.push.registrations().filter((entry) => entry.liveActivity === true);
  }

  private device(deviceId: string): DeviceState {
    let device = this.devices.get(deviceId);
    if (!device) {
      device = {
        activity: "unknown",
        lastSentAt: Number.NEGATIVE_INFINITY,
        refreshedAt: this.now(),
        retryAt: 0,
        endRetryAt: 0,
        sending: false,
      };
      device.startedAt = this.earliestCardStart(device);
      this.devices.set(deviceId, device);
    }
    return device;
  }

  /**
   * The earliest a card the phone shows now can have started: not before the card last came
   * up, nor before this server last started one (a newer card replaces it), nor more than 8
   * hours ago (Apple would have ended it). Restarting by this keeps a card up even when the app
   * started it, at the cost of an early restart now and then.
   */
  private earliestCardStart(device: DeviceState): number {
    return Math.max(
      this.cardRoseAt ?? Number.NEGATIVE_INFINITY,
      device.startedAt ?? Number.NEGATIVE_INFINITY,
      this.now() - LIVE_ACTIVITY_MAX_AGE_MS,
    );
  }

  private forget(deviceId: string): void {
    const device = this.devices.get(deviceId);
    if (device) this.cancel(device);
    this.devices.delete(deviceId);
    this.persistSoon();
  }

  private cancel(device: DeviceState): void {
    if (device.timer) clearTimeout(device.timer);
    device.timer = undefined;
  }

  /** The card may be at Apple's 8 hours: end it and start a new one. */
  private dueForRestart(device: DeviceState, now: number): boolean {
    return (
      (device.activity === "live" || device.activity === "unknown") &&
      device.startedAt !== undefined &&
      now - device.startedAt >= LIVE_ACTIVITY_MAX_AGE_MS
    );
  }

  /** A card that shows work and had no push for a while: push it again before it dims. */
  private dueForRefresh(device: DeviceState, card: LiveActivityCard, now: number): boolean {
    return card.running + card.needsYou > 0 && now - device.refreshedAt >= LIVE_ACTIVITY_REFRESH_MS;
  }

  /** Whether the card should change now, given what it shows. */
  private needsSend(device: DeviceState, card: LiveActivityCard | undefined, now: number): boolean {
    switch (device.activity) {
      case "none":
        // A card starts for running work; waiting alone has its Needs you alert, and a start
        // would be a second.
        return card !== undefined && card.running > 0;
      case "gone":
        return false;
      default:
        return (
          card === undefined ||
          this.dueForRestart(device, now) ||
          !sameCard(device.shown, card) ||
          this.dueForRefresh(device, card, now)
        );
    }
  }

  /** Whether the send due now is an `end`: the card is gone, or the 8-hour restart's end. */
  private sendsEnd(device: DeviceState, card: LiveActivityCard | undefined, now: number): boolean {
    return card === undefined || this.dueForRestart(device, now);
  }

  /** Arm the device's one timer for its next send, refresh, or 8-hour restart. */
  private schedule(deviceId: string): void {
    if (this.stopped) return;
    const device = this.device(deviceId);
    // A send in flight reschedules when it ends, with the card it finds then.
    if (device.sending) return;
    this.cancel(device);
    if (this.options.isDevicePresent(deviceId)) return;
    const now = this.now();
    const card = this.card;
    let at: number | undefined;
    if (this.needsSend(device, card, now)) {
      const ends = this.sendsEnd(device, card, now);
      const retryAt = ends ? device.endRetryAt : device.retryAt;
      const routine =
        !ends && device.activity !== "none" && card !== undefined && !newWait(device.shown, card);
      const gap = routine ? LIVE_ACTIVITY_ROUTINE_GAP_MS : LIVE_ACTIVITY_MIN_GAP_MS;
      at = Math.max(now, this.holdUntil, device.lastSentAt + gap, retryAt);
    } else if (device.activity === "live" || device.activity === "unknown") {
      const restartAt =
        device.startedAt === undefined ? Infinity : device.startedAt + LIVE_ACTIVITY_MAX_AGE_MS;
      const refreshAt =
        card && card.running + card.needsYou > 0
          ? device.refreshedAt + LIVE_ACTIVITY_REFRESH_MS
          : Infinity;
      const next = Math.min(restartAt, refreshAt);
      if (next !== Infinity) at = next;
    }
    if (at === undefined) return;
    if (at <= now) {
      // Due now: `flush` marks the device sending before it awaits, so nothing doubles it.
      void this.flush(deviceId);
      return;
    }
    device.timer = setTimeout(() => void this.flush(deviceId), at - now);
    device.timer.unref?.();
  }

  private async flush(deviceId: string): Promise<void> {
    const device = this.devices.get(deviceId);
    if (!device || this.stopped) return;
    device.timer = undefined;
    const registration = this.registrations().find((entry) => entry.deviceId === deviceId);
    if (!registration) {
      this.forget(deviceId);
      return;
    }
    if (this.options.isDevicePresent(deviceId)) return;
    const card = this.card;
    if (!this.needsSend(device, card, this.now())) {
      this.schedule(deviceId);
      return;
    }
    device.sending = true;
    try {
      await this.drive(registration, device, card);
    } catch (err: unknown) {
      log.warn("live_activity.send_failed", { error: safeErrorMessage(err) });
    } finally {
      device.sending = false;
      device.lastSentAt = this.now();
    }
    this.persistSoon();
    if (this.devices.get(deviceId) === device) this.schedule(deviceId);
  }

  /** One flush: the sends that bring the device's card to `card`. */
  private async drive(
    registration: PushRegistration,
    device: DeviceState,
    card: LiveActivityCard | undefined,
  ): Promise<void> {
    if (card === undefined) {
      // Delivered, or no card: either way there is none now.
      if ((await this.send(registration, device, "end", device.shown)) !== "failed") {
        this.settleDevice(device, "none");
      }
      return;
    }
    if (device.activity === "none") {
      await this.begin(registration, device, card);
      return;
    }
    if (this.dueForRestart(device, this.now())) {
      const ended = await this.send(registration, device, "end", device.shown ?? card);
      if (ended === "delivered") {
        this.settleDevice(device, "none");
        // The start waits out a failure or `429` of its own kind; `schedule` sends it then.
        if (card.running > 0 && this.now() >= device.retryAt) {
          await this.begin(registration, device, card);
        }
      } else if (ended === "no_activity") {
        // No token to end: the card is out of reach. Starting one could sit next to it.
        this.settleDevice(device, "gone");
      }
      return;
    }
    const result = await this.send(registration, device, "update", card);
    if (result === "delivered") {
      device.shown = card;
      device.refreshedAt = this.now();
    } else if (result === "no_activity") {
      if (device.activity === "live") {
        // A card this server started has no token now: the person dismissed it.
        this.settleDevice(device, "gone");
      } else if (card.running > 0) {
        // The app drove this card, and the relay holds no token for it: the app may not have
        // reported it before it was suspended, or the server restarted with no card up. One
        // start; `begin` leaves the phone alone if the relay refuses it.
        log.info("live_activity.card_missing_start");
        await this.begin(registration, device, card);
      } else {
        this.settleDevice(device, "none");
      }
    }
  }

  private settleDevice(device: DeviceState, activity: "none" | "gone"): void {
    device.activity = activity;
    device.startedAt = undefined;
    device.shown = undefined;
  }

  private async begin(
    registration: PushRegistration,
    device: DeviceState,
    card: LiveActivityCard,
  ): Promise<void> {
    const result = await this.send(registration, device, "start", card);
    if (result === "delivered") {
      device.activity = "live";
      device.startedAt = this.now();
      device.shown = card;
      device.refreshedAt = this.now();
    } else if (result === "no_activity") {
      // No start token at the relay (Live Activities are off), the person dismissed the card,
      // or the phone does not list this server. Each refused start still costs the relay a
      // request, and the relay refuses a dismissed card's start until an `end`: leave the phone
      // alone until it opens Oppi, whose app starts a card itself and lifts the dismissal.
      this.settleDevice(device, "gone");
    }
  }

  /** The relay push for `event` toward `card`: an end keeps only what finished. */
  private cardPush(
    device: DeviceState,
    event: LiveActivityCardPush["event"],
    card: LiveActivityCard | undefined,
  ): LiveActivityCardPush {
    const finished = card && card.finished > 0 ? { finished: card.finished } : {};
    if (event === "end" || !card) return { event: "end", running: 0, needsYou: 0, ...finished };
    const top =
      card.needsYou > 0 && card.topSessionId !== undefined
        ? this.options.needsYouOf?.(card.topSessionId)
        : undefined;
    const urgent = event === "update" && newWait(device.shown, card);
    return {
      event,
      running: card.running,
      needsYou: card.needsYou,
      ...finished,
      ...(card.since !== undefined && card.since >= SINCE_MIN_MS
        ? { since: Math.floor(card.since / 1000) }
        : {}),
      ...(top ? { top } : {}),
      ...(urgent ? { urgent } : {}),
      staleAfter: LIVE_ACTIVITY_STALE_AFTER_SECONDS,
    };
  }

  /**
   * Send one event. Failures set the retry time of its kind (end, or start and update). The
   * relay stamps its time.
   */
  private async send(
    registration: PushRegistration,
    device: DeviceState,
    event: LiveActivityCardPush["event"],
    card: LiveActivityCard | undefined,
  ): Promise<"delivered" | "no_activity" | "failed"> {
    const result = await this.push.sendLiveActivity(
      registration,
      this.cardPush(device, event, card),
    );
    const retry = (ms: number): void => {
      // Keep the later time: a short failure must not shorten a day-long `429`.
      const at = this.now() + ms;
      if (event === "end") device.endRetryAt = Math.max(device.endRetryAt, at);
      else device.retryAt = Math.max(device.retryAt, at);
    };
    switch (result?.status) {
      case "delivered":
        return "delivered";
      case "no_activity":
        return "no_activity";
      case "rejected":
        retry(
          result.retryAfterSeconds !== undefined
            ? result.retryAfterSeconds * 1000
            : RETRY_AFTER_FAILURE_MS,
        );
        return "failed";
      case "unavailable":
      case "failed":
        retry(RETRY_AFTER_FAILURE_MS);
        return "failed";
      case "throttled":
        // Out of today's budget: the next change after the budget resets tries again.
        retry(RETRY_AFTER_FAILURE_MS);
        return "failed";
      default:
        // Gone or no longer current: the registration is pruned or replaced.
        return "failed";
    }
  }
}
