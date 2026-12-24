import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  LIVE_ACTIVITY_FINISH_GRACE_MS,
  LIVE_ACTIVITY_LINGER_MS,
  LIVE_ACTIVITY_MAX_AGE_MS,
  LIVE_ACTIVITY_REFRESH_MS,
  LIVE_ACTIVITY_RESTORE_MAX_AGE_MS,
  LIVE_ACTIVITY_STALE_AFTER_SECONDS,
  LiveActivityBoard,
  LiveActivityNotifier,
} from "../src/live-activity-notifier.js";
import type { PersistedCard } from "../src/live-activity-state-store.js";
import type {
  LiveActivityCardPush,
  PushNotification,
  PushSender,
} from "../src/shared/push/push-sender.js";
import type { LiveActivitySendResult } from "../src/shared/push/relay-client.js";
import type { ProgramStatusState, PushRegistration, Session } from "../src/types.js";

const phone: PushRegistration = {
  deviceId: "d_phone",
  keyId: "k",
  publicKey: "p",
  sendToken: "osp1.r.p.s",
  registeredAt: 0,
  liveActivity: true,
  events: ["blocked", "error", "notify", "pairing_approval", "device_enrolled"],
  suites: ["aes-256-gcm"],
};

const ipad: PushRegistration = { ...phone, deviceId: "d_ipad", sendToken: "osp1.r.p.i" };

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;

function session(
  id: string,
  state: ProgramStatusState,
  options: { parent?: string; since?: number } = {},
): Session {
  return {
    id,
    status: "busy",
    createdAt: 0,
    lastActivity: 0,
    messageCount: 0,
    tokens: { input: 0, output: 0 },
    cost: 0,
    programStatus: {
      state,
      since: options.since ?? 0,
      ...(state === "blocked" ? { kind: "question", message: `Question from ${id}` } : {}),
    },
    ...(options.parent ? { launch: { parentSessionId: options.parent } } : {}),
  } as unknown as Session;
}

describe("LiveActivityBoard", () => {
  it("counts each thread once: needs you if any session in it is blocked, else running if any works", () => {
    const board = new LiveActivityBoard();
    const card = board.observe(
      [
        session("a", "working"),
        session("b", "working"),
        session("c", "blocked", { since: 50 }),
        session("d", "done"),
        session("e", "idle"),
        // A lead idling while its subagents work runs, once.
        session("lead", "idle"),
        session("lead-child-1", "working", { parent: "lead" }),
        session("lead-child-2", "working", { parent: "lead" }),
        session("lead-grandchild", "working", { parent: "lead-child-1" }),
        // A blocked subagent makes its working lead's thread need you; it waited longest.
        session("child-1", "working", { parent: "a" }),
        session("child-2", "blocked", { parent: "b", since: 10 }),
        // Finished subagents add nothing.
        session("child-3", "done", { parent: "e" }),
        // Subagents of a session that is gone still count, once per missing parent.
        session("orphan-1", "working", { parent: "gone" }),
        session("orphan-2", "working", { parent: "gone" }),
      ],
      HOUR,
    );
    expect(card).toEqual({
      running: 3,
      needsYou: 2,
      finished: 0,
      since: 10,
      topSessionId: "child-2",
      waiting: ["c", "child-2"],
    });
  });

  it("caps each count at the relay's bound", () => {
    const many = Array.from({ length: 120 }, (_, index) => session(`s${index}`, "working"));
    expect(new LiveActivityBoard().observe(many, HOUR)).toMatchObject({ running: 99, needsYou: 0 });
  });
});

describe("LiveActivityNotifier", () => {
  let sessions: Map<string, Session>;
  let present: boolean;
  let registrations: PushRegistration[];
  let sent: LiveActivityCardPush[];
  /** The device each entry of `sent` went to, and when (seconds into the test). */
  let sentTo: string[];
  let sentAt: number[];
  let startedAt: number;
  /** Devices holding a live stream, besides all of them while `present`. */
  let presentIds: Set<string>;
  let answer: (push: LiveActivityCardPush) => LiveActivitySendResult;
  let notifier: LiveActivityNotifier;
  /** What the notifier saved: the card file that outlives a process. */
  let saved: Map<string, PersistedCard>;
  /** The relay never answers. */
  let hang: boolean;

  function build(): LiveActivityNotifier {
    const push = {
      registrations: () => registrations,
      sendLiveActivity: async (registration: PushRegistration, payload: LiveActivityCardPush) => {
        sent.push(payload);
        sentTo.push(registration.deviceId);
        sentAt.push((Date.now() - startedAt) / 1000);
        if (hang) return new Promise<never>(() => undefined);
        return answer(payload);
      },
    } as unknown as Pick<PushSender, "registrations" | "sendLiveActivity">;
    return new LiveActivityNotifier(push, {
      isDevicePresent: (deviceId) => present || presentIds.has(deviceId),
      liveSessions: () => sessions.values(),
      needsYouOf: (sessionId): PushNotification | undefined =>
        sessions.get(sessionId)?.programStatus?.state === "blocked"
          ? { event: "blocked", kind: "question", sessionId, title: "Question", body: sessionId }
          : undefined,
      state: { load: () => new Map(saved), save: (cards) => void (saved = new Map(cards)) },
    });
  }

  beforeEach(() => {
    vi.useFakeTimers({ now: Date.parse("2026-10-17T09:00:00Z") });
    startedAt = Date.now();
    sessions = new Map();
    present = false;
    registrations = [phone];
    sent = [];
    sentTo = [];
    sentAt = [];
    presentIds = new Set();
    answer = () => ({ status: "delivered" });
    saved = new Map();
    hang = false;
    notifier = build();
  });

  afterEach(() => {
    notifier.stop();
    vi.useRealTimers();
  });

  const advance = (ms: number) => vi.advanceTimersByTimeAsync(ms);

  /** Set a session's program status as of now, as the server's status sync does. */
  function set(id: string, state: ProgramStatusState, parent?: string): void {
    const previous = sessions.get(id)?.programStatus;
    const since = previous?.state === state ? previous.since : Date.now();
    sessions.set(id, session(id, state, { parent, since }));
    notifier.sessionsChanged();
  }
  const work = (id: string, parent?: string) => set(id, "working", parent);
  const block = (id: string, parent?: string) => set(id, "blocked", parent);
  const finish = (id: string) => set(id, "done");

  /** The phone was present with nothing running, then left. */
  function leave(): void {
    present = false;
    notifier.presenceChanged(phone.deviceId);
  }

  function arrive(): void {
    present = true;
    notifier.presenceChanged(phone.deviceId);
  }

  const describePush = (push: LiveActivityCardPush): string =>
    [
      `${push.event} ${push.running}/${push.needsYou}`,
      push.finished ? `finished ${push.finished}` : "",
      push.urgent ? "urgent" : "",
      push.top && "sessionId" in push.top ? `top ${push.top.sessionId}` : "",
    ]
      .filter(Boolean)
      .join(" ");
  const events = () => sent.map(describePush);
  /** `<seconds into the test>s <push>`, for tests about when pushes go. */
  const timeline = () => sent.map((push, index) => `${sentAt[index]}s ${describePush(push)}`);
  const eventsFor = (registration: PushRegistration) =>
    sent.filter((_, index) => sentTo[index] === registration.deviceId).map(describePush);

  /** Away, with one thread that has worked a minute: the server's card is up. */
  async function liveCard(id = "a"): Promise<void> {
    leave();
    work(id);
    await advance(MINUTE);
    expect(events()).toEqual(["start 1/0"]);
  }

  it("never shows a run under a minute, and starts the card when one passes it", async () => {
    leave();
    work("quick");
    await advance(50_000);
    finish("quick");
    await advance(10 * MINUTE);
    expect(sent).toEqual([]);

    work("long");
    await advance(MINUTE - 1);
    expect(sent).toEqual([]);
    await advance(1);
    expect(events()).toEqual(["start 1/0"]);
    // The card's timer counts from when the thread began, in Unix seconds, and it dims an hour
    // after the last push unless another comes first.
    expect(sent[0]).toMatchObject({
      since: Math.floor((Date.now() - MINUTE) / 1000),
      staleAfter: LIVE_ACTIVITY_STALE_AFTER_SECONDS,
    });
  });

  it("says All done for ten minutes after the last thread finishes, then ends", async () => {
    await liveCard();
    finish("a");
    await advance(HOUR);
    // Stopped at 60 s, settled at 65 s, finished 2 minutes on (185 s); the routine update waits
    // for 5 minutes after the start; the card ends 10 minutes after the finish.
    expect(timeline()).toEqual([
      "60s start 1/0",
      "360s update 0/0 finished 1",
      "785s end 0/0 finished 1",
    ]);
    expect(sent[1]?.since).toBeUndefined();
  });

  it("never counts a thread finished that works again within two minutes", async () => {
    await liveCard();
    finish("a");
    await advance(LIVE_ACTIVITY_FINISH_GRACE_MS);
    work("a");
    await advance(HOUR);
    expect(events()).toEqual(["start 1/0"]);
  });

  it("keeps the card through work that resumes inside the ten minutes, counting what finished", async () => {
    await liveCard();
    finish("a");
    await advance(6 * MINUTE);
    work("b");
    await advance(2 * MINUTE);
    finish("b");
    await advance(HOUR);
    // b showed at 480 s and finished at 665 s; routine updates go 5 minutes apart with the
    // latest card, and the card ends 10 minutes after b finished.
    expect(timeline()).toEqual([
      "60s start 1/0",
      "360s update 0/0 finished 1",
      "660s update 1/0 finished 1",
      "960s update 0/0 finished 2",
      "1265s end 0/0 finished 2",
    ]);
    // The next work, after the card ended, starts a new card with its own count.
    work("c");
    await advance(MINUTE);
    expect(events().at(-1)).toBe("start 1/0");
  });

  it("pushes only real changes: a thread showing, stopping, or waiting, not status chatter", async () => {
    await liveCard();
    // A same-state status update and a run under a minute alongside change nothing on the card.
    work("a");
    work("brief");
    await advance(30_000);
    finish("brief");
    await advance(10 * MINUTE);
    expect(events()).toEqual(["start 1/0"]);
  });

  it("settles a burst of changes into one push, at most ten seconds after the first", async () => {
    await liveCard();
    await advance(MINUTE);
    // Changes 3 seconds apart: the burst settles 10 seconds after its first change.
    for (const id of ["b", "c", "d"]) {
      block(id);
      await advance(3_000);
    }
    block("e");
    await advance(999);
    expect(events()).toEqual(["start 1/0"]);
    await advance(1);
    expect(events()).toEqual(["start 1/0", "update 1/4 urgent top b"]);
    await advance(10 * MINUTE);
    expect(sent).toHaveLength(2);
  });

  it("sends a new wait within seconds at high priority, and the rest, its end included, 5 minutes apart at low", async () => {
    await liveCard();
    work("b");
    await advance(5 * MINUTE + 40_000);
    block("a");
    await advance(30_000);
    work("a");
    finish("b");
    await advance(HOUR);
    // a's wait ends at 435 s and b finishes at 560 s: both go with the routine push at 705 s.
    expect(timeline()).toEqual([
      "60s start 1/0",
      "360s update 2/0",
      "405s update 1/1 urgent top a",
      "705s update 1/0 finished 1",
    ]);
  });

  it("folds routine changes inside the 5 minutes into one update with the latest card", async () => {
    await liveCard();
    work("b");
    await advance(MINUTE);
    work("c");
    await advance(HOUR);
    expect(timeline()).toEqual(["60s start 1/0", "360s update 3/0"]);
  });

  it("starts no card for a wait alone: its Needs you alert is the one alert", async () => {
    leave();
    block("a");
    await advance(10 * MINUTE);
    expect(sent).toEqual([]);
    // Work that shows starts the card, which then shows the wait too.
    work("b");
    await advance(MINUTE);
    expect(events()).toEqual(["start 1/1 top a"]);
  });

  it("names what has waited longest, urgent only when that is a new wait", async () => {
    await liveCard();
    block("b");
    await advance(30_000);
    block("c");
    await advance(30_000);
    // b is answered while c, already on the card, still waits: c leads, in a routine push.
    work("b");
    await advance(5 * MINUTE);
    // c is answered as d starts to wait: as many wait as before, but d is new and leads.
    work("c");
    block("d");
    await advance(HOUR);
    expect(timeline()).toEqual([
      "60s start 1/0",
      "80s update 1/1 urgent top b",
      "100s update 1/2 urgent top b",
      "400s update 2/1 top c",
      "425s update 3/1 urgent top d",
    ]);
  });

  it("stops pushing to a phone whose card is gone until it opens Oppi again", async () => {
    await liveCard();
    // The person dismissed the card: the relay has no token for it.
    answer = () => ({ status: "no_activity" });
    work("b");
    await advance(5 * MINUTE);
    expect(events()).toEqual(["start 1/0", "update 2/0"]);
    block("c");
    finish("a");
    finish("b");
    await advance(LIVE_ACTIVITY_LINGER_MS + HOUR);
    expect(sent).toHaveLength(2);

    // Oppi opens and leaves; the app may have started a card, so the server tries again.
    arrive();
    await advance(5 * MINUTE);
    leave();
    answer = () => ({ status: "delivered" });
    work("d");
    await advance(MINUTE);
    expect(events()).toEqual(["start 1/0", "update 2/0", "update 1/1 finished 2 top c"]);
  });

  it("leaves a phone alone after the relay refuses a start", async () => {
    answer = () => ({ status: "no_activity" });
    await liveCard();
    work("b");
    await advance(HOUR);
    finish("a");
    finish("b");
    await advance(HOUR);
    work("c");
    await advance(HOUR);
    expect(events()).toEqual(["start 1/0"]);
  });

  it("tries one start for a card the app drove whose token the relay lacks", async () => {
    arrive();
    work("a");
    await advance(5 * MINUTE);
    // The app's card shows "1 running", but its token never reached the relay.
    leave();
    answer = (push) =>
      push.event === "update" ? { status: "no_activity" } : { status: "delivered" };
    work("b");
    await advance(MINUTE);
    expect(events()).toEqual(["update 2/0", "start 2/0"]);
    // The new card is this server's: it updates it like any other.
    answer = () => ({ status: "delivered" });
    finish("b");
    await advance(5 * MINUTE);
    expect(events()).toEqual(["update 2/0", "start 2/0", "update 1/0 finished 1"]);
  });

  it("leaves a present phone's card to the app", async () => {
    arrive();
    work("a");
    await advance(10 * MINUTE);
    expect(sent).toEqual([]);

    // Leaving long after the change: the app's card already shows it.
    leave();
    await advance(10 * MINUTE);
    expect(sent).toEqual([]);
    block("a");
    await advance(5_000);
    expect(events()).toEqual(["update 0/1 urgent top a"]);

    // Coming back cancels a pending send.
    work("a");
    arrive();
    await advance(10 * MINUTE);
    expect(events()).toEqual(["update 0/1 urgent top a"]);
  });

  it("pushes a change made just before the phone left, which a suspended app may have missed", async () => {
    arrive();
    work("a");
    await advance(MINUTE + 30_000);
    leave();
    await advance(0);
    expect(events()).toEqual(["update 1/0"]);
  });

  it("pushes the card again before it dims while work goes on unchanged", async () => {
    await liveCard();
    await advance(LIVE_ACTIVITY_REFRESH_MS - 1);
    expect(sent).toHaveLength(1);
    await advance(1);
    expect(events()).toEqual(["start 1/0", "update 1/0"]);
    expect(sent[1]?.staleAfter).toBe(LIVE_ACTIVITY_STALE_AFTER_SECONDS);
    // Not while the card only says All done: it ends within ten minutes.
    finish("a");
    await advance(LIVE_ACTIVITY_REFRESH_MS);
    expect(events().slice(2)).toEqual(["update 0/0 finished 1", "end 0/0 finished 1"]);
  });

  it("restarts the card after Apple's 8 hours while work goes on", async () => {
    await liveCard();
    await advance(LIVE_ACTIVITY_MAX_AGE_MS - 1);
    expect(events().filter((event) => event !== "update 1/0")).toEqual(["start 1/0"]);
    await advance(1);
    expect(events().slice(-2)).toEqual(["end 0/0", "start 1/0"]);
  });

  it("restarts a card the app started before Apple's 8 hours run out", async () => {
    arrive();
    work("a");
    await advance(3 * HOUR);
    leave();
    // The app started its card when the thread showed, a minute in.
    await advance(5 * HOUR + MINUTE - 1);
    expect(events().filter((event) => event !== "update 1/0")).toEqual([]);
    await advance(1);
    expect(events().slice(-2)).toEqual(["end 0/0", "start 1/0"]);
  });

  it("starts no card over one it could not end", async () => {
    arrive();
    work("a");
    await advance(5 * MINUTE);
    leave();
    answer = (push) => (push.event === "end" ? { status: "no_activity" } : { status: "delivered" });
    await advance(LIVE_ACTIVITY_MAX_AGE_MS);
    expect(events().filter((event) => event !== "update 1/0")).toEqual(["end 0/0"]);
    const before = sent.length;
    work("b");
    await advance(HOUR);
    expect(sent).toHaveLength(before);
  });

  it("keeps any two pushes to a device 20 seconds apart, as the relay takes 3 a minute", async () => {
    await liveCard();
    block("b");
    await advance(20_000);
    block("c");
    await advance(HOUR);
    expect(timeline()).toEqual([
      "60s start 1/0",
      "80s update 1/1 urgent top b",
      "100s update 1/2 urgent top b",
    ]);
  });

  it("sends nothing for a wait that ends before its push could go", async () => {
    await liveCard();
    block("a");
    await advance(10_000);
    work("a");
    await advance(HOUR);
    expect(events()).toEqual(["start 1/0"]);
  });

  it("retries after a relay outage and waits out a quota's Retry-After", async () => {
    answer = () => ({ status: "unavailable" });
    leave();
    work("a");
    await advance(MINUTE);
    answer = () => ({ status: "rejected", httpStatus: 429, retryAfterSeconds: 600 });
    await advance(5 * MINUTE);
    expect(events()).toEqual(["start 1/0", "start 1/0"]);
    answer = () => ({ status: "delivered" });
    await advance(599_000);
    expect(sent).toHaveLength(2);
    await advance(1_000);
    expect(events()).toEqual(["start 1/0", "start 1/0", "start 1/0"]);
  });

  it("ends the card on time though an update's 429 asked for hours", async () => {
    await liveCard();
    // The day's quota is full: updates wait until midnight.
    answer = () => ({ status: "rejected", httpStatus: 429, retryAfterSeconds: 15 * 3600 });
    work("b");
    await advance(5 * MINUTE);
    finish("a");
    finish("b");
    answer = () => ({ status: "delivered" });
    await advance(HOUR);
    // The All done update waits on the 429; the end, under its own limit, goes 10 minutes after
    // both finished.
    expect(timeline()).toEqual(["60s start 1/0", "360s update 2/0", "1085s end 0/0"]);
  });

  it("ignores devices that do not accept Live Activities", async () => {
    registrations = [{ ...phone, liveActivity: undefined }];
    leave();
    work("a");
    await advance(10 * MINUTE);
    expect(sent).toEqual([]);
  });

  it("ends a card left from before a restart once sessions resume", async () => {
    notifier.start();
    await advance(MINUTE - 1);
    expect(sent).toEqual([]);
    answer = () => ({ status: "no_activity" });
    await advance(1);
    expect(events()).toEqual(["end 0/0"]);
    // No card, which is not a refusal: the next work starts one.
    answer = () => ({ status: "delivered" });
    work("a");
    await advance(MINUTE);
    expect(events()).toEqual(["end 0/0", "start 1/0"]);
  });

  it("restarts a card it knows nothing about while work goes on: it may be near 8 hours", async () => {
    sessions.set("a", session("a", "working", { since: Date.now() - HOUR }));
    notifier.start();
    await advance(MINUTE);
    expect(events()).toEqual(["end 0/0", "start 1/0"]);
  });

  describe("across a server restart", () => {
    /** A new server process: the old notifier is gone, the saved cards stay. */
    function restart(): void {
      notifier.stop();
      notifier = build();
    }

    async function startCardAndRestart(cardAgeMs: number): Promise<void> {
      notifier.start();
      leave();
      work("a");
      await advance(MINUTE);
      expect(events()).toEqual(["start 1/0"]);
      await advance(cardAgeMs);
      restart();
      sent.length = 0;
      sentTo.length = 0;
      block("b");
      notifier.start();
    }

    it("updates the card the last process started, with no alert-bearing end and start", async () => {
      await startCardAndRestart(HOUR);
      await advance(MINUTE);
      expect(events()).toEqual(["update 1/1 urgent top b"]);
      // The card still gets its 8-hour restart, counted from its real start.
      await advance(7 * HOUR - MINUTE - 1);
      expect(events().filter((event) => !event.startsWith("update"))).toEqual([]);
      await advance(1);
      expect(events().slice(-2)).toEqual(["end 0/0", "start 1/1 top b"]);
    });

    it("keeps a restored card's real start when the app comes and goes", async () => {
      await startCardAndRestart(HOUR);
      arrive();
      await advance(10 * MINUTE);
      leave();
      await advance(7 * HOUR - 10 * MINUTE - 1);
      expect(events().filter((event) => !event.startsWith("update"))).toEqual([]);
      await advance(1);
      expect(events().slice(-2)).toEqual(["end 0/0", "start 1/1 top b"]);
    });

    it("keeps a device that was not restored from restarting at once when it leaves", async () => {
      // The iPad's app drives its card across the restart; the phone has a restored card.
      registrations = [phone, ipad];
      presentIds.add(ipad.deviceId);
      await startCardAndRestart(HOUR);
      await advance(10 * MINUTE);
      presentIds.delete(ipad.deviceId);
      notifier.presenceChanged(ipad.deviceId);
      await advance(7 * HOUR - 10 * MINUTE - 1);
      const restarts = (entries: string[]) =>
        entries.filter((event) => !event.startsWith("update"));
      expect(restarts(eventsFor(ipad))).toEqual([]);
      expect(restarts(eventsFor(phone))).toEqual([]);
      await advance(1);
      expect(restarts(eventsFor(ipad))).toEqual(["end 0/0", "start 1/1 top b"]);
      expect(restarts(eventsFor(phone))).toEqual(["end 0/0", "start 1/1 top b"]);
    });

    it("ends a card the last process started when the server is stopped before the reconcile", async () => {
      await startCardAndRestart(HOUR);
      await notifier.endLiveCards(3_000);
      expect(events()).toEqual(["end 0/0"]);
      expect([...saved.keys()]).toEqual([]);
    });

    it("ends and restarts a card that is near 8 hours old", async () => {
      await startCardAndRestart(LIVE_ACTIVITY_RESTORE_MAX_AGE_MS);
      await advance(MINUTE);
      expect(events()).toEqual(["end 0/0", "start 1/1 top b"]);
    });

    it("keeps leaving a phone alone whose card was gone", async () => {
      notifier.start();
      answer = () => ({ status: "no_activity" });
      await liveCard();
      await advance(2_000);
      expect(saved.get(phone.deviceId)).toEqual({ activity: "gone" });
      restart();
      sent.length = 0;
      answer = () => ({ status: "delivered" });
      notifier.start();
      work("b");
      await advance(HOUR);
      expect(sent).toEqual([]);
    });

    it("saves the card soon after it starts, so a crash keeps it", async () => {
      notifier.start();
      await liveCard();
      await advance(2_000);
      expect([...saved.keys()]).toEqual([phone.deviceId]);
      // Not a card: nothing saved once the card ended.
      finish("a");
      await advance(HOUR);
      expect([...saved.keys()]).toEqual([]);
    });
  });

  describe("ending cards when the server stops", () => {
    it("ends a live card once, and leaves nothing for a restart to find", async () => {
      await liveCard();
      await notifier.endLiveCards(3_000);
      expect(events()).toEqual(["start 1/0", "end 0/0"]);
      expect([...saved.keys()]).toEqual([]);
      // Stopped: no timer sends anything more.
      finish("a");
      await advance(HOUR);
      expect(sent).toHaveLength(2);
    });

    it("ends the card of a device that left with the app's card up", async () => {
      arrive();
      work("a");
      await advance(5 * MINUTE);
      leave();
      await notifier.endLiveCards(3_000);
      expect(events()).toEqual(["end 0/0"]);
    });

    it("leaves alone a device with no card, one the app drives, and one it knows nothing about", async () => {
      // No card.
      await notifier.endLiveCards(3_000);
      expect(sent).toEqual([]);
      // Unknown, as after a restart.
      notifier = build();
      notifier.start();
      await notifier.endLiveCards(3_000);
      expect(sent).toEqual([]);
      // The app drives the card.
      notifier = build();
      arrive();
      work("a");
      await advance(MINUTE);
      await notifier.endLiveCards(3_000);
      expect(sent).toEqual([]);
    });

    it("gives up after the time it was given when the relay does not answer", async () => {
      await liveCard();
      hang = true;
      let done = false;
      void notifier.endLiveCards(3_000).then(() => {
        done = true;
      });
      await advance(2_999);
      expect(done).toBe(false);
      await advance(1);
      expect(done).toBe(true);
    });

    it("sends the end of a revoked device's card before its registration goes", async () => {
      await liveCard();
      const ended = notifier.endCardOf(phone.deviceId, 3_000);
      // The send started now, while the registration is still there.
      expect(events()).toEqual(["start 1/0", "end 0/0"]);
      registrations = [];
      await ended;
    });

    it("is quiet for a revoked device without a card, and bounded when the relay hangs", async () => {
      await notifier.endCardOf(phone.deviceId, 3_000);
      expect(sent).toEqual([]);
      await liveCard();
      hang = true;
      let done = false;
      void notifier.endCardOf(phone.deviceId, 3_000).then(() => {
        done = true;
      });
      await advance(3_000);
      expect(done).toBe(true);
    });
  });
});
