// The schedules and their runs. Checks no caller. A run's row carries the time it is for and is written, once, before
// anything of the run starts: so no time is ever run twice, whatever stops in between.

import {
  and,
  arr,
  bool,
  EpochMs,
  eq,
  evolveTable,
  type FacetHost,
  gt,
  gte,
  type IdOf,
  inArray,
  int,
  invalid,
  json,
  lt,
  method,
  NO_TIME,
  nul,
  num,
  obj,
  oneOf,
  opt,
  PersonId,
  type PiRoamPrincipal,
  queries,
  query,
  type RowOf,
  type Static,
  str,
  type TableDefinition,
  type Tx,
  union,
  WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { askMembers, serveAsks } from "./asks-store.ts";
import { Clock } from "./clock.ts";
import { Chat, type Chosen, Decided, Definition, LATE_MS, LIMIT_MS, LONGEST_MS, Model, ProposalId, Reason, Run, RunId, RunState, ScheduleAgent, type ScheduleKind, Status, Taken, Trigger } from "./contract.ts";
import { messages } from "./messages.ts";
import { schedulePlugin } from "./plugin.ts";
import { next, wrongWith } from "./times.ts";

export type ScheduleId = IdOf<typeof ScheduleKind>;
export const ScheduleId = str<ScheduleId>();

const SchedulesV1 = schedulePlugin.table("schedules", {
  version: 1,
  columns: {
    schedule: ScheduleId,
    status: str<Status>(),
    trigger: json(Trigger, { version: 1 }),
    prompt: str(),
    model: json(Model, { version: 1 }),
    lateMs: int(),
    limitMs: int(),
    revision: int(),
    /** The project somebody decided it for: it runs nowhere else. */
    place: WorkspaceId,
    /** It was moved away from there. */
    moved: bool(),
    /** The Oppi schedule it was brought over from; "": none. It stays off here until it was seen off there. */
    oppi: str(),
    waitsForOppi: bool(),
    /** Deleted while a run was open: the rest of it goes when that run has ended. */
    gone: bool(),
    /** Where an interval counts from. */
    anchor: EpochMs,
    /** Every time up to here is dealt with. */
    since: EpochMs,
    /** The next time; `NO_TIME`: none. */
    next: EpochMs,
    /** Who decided it last: its runs act for them, with what they may do then. */
    person: PersonId,
    createdAt: EpochMs,
    updatedAt: EpochMs,
    /** What it was asked for with, to know the same asked for twice; "": nothing. */
    asked: str(),
  },
  key: ["schedule"],
  indexes: { by_asked: ["asked", "schedule"], by_oppi: ["oppi", "schedule"] },
});
/** Version 2 adds the agent its runs start as; one from before has none. */
const Schedules = evolveTable(SchedulesV1, (t) => t.add("agent", opt(json(ScheduleAgent, { version: 1 }))));

const RunsV1 = schedulePlugin.table("runs", {
  version: 1,
  columns: {
    run: RunId,
    schedule: ScheduleId,
    kind: str<Run["kind"]>(),
    at: EpochMs,
    state: str<RunState>(),
    reason: str<Reason>(),
    count: int(),
    startedAt: EpochMs,
    endedAt: EpochMs,
    session: str(),
    chat: str<Chat>(),
    quiet: bool(),
    cost: opt(num()),
    said: str(),
    /** What its time limit counts from: its start, moved on by the time it waited for a person. */
    countsFrom: EpochMs,
    /** Since when it waits for a person; `NO_TIME`: it doesn't. */
    waitingSince: EpochMs,
  },
  key: ["run"],
  indexes: { by_schedule: ["schedule", "at", "run"], by_at: ["at", "run"], by_state: ["state", "run"], by_chat: ["chat", "run"], by_session: ["session"] },
});
/** Version 2 adds how long a run waited for a person, up to the end of its last wait: 0 also where that isn't known, as of a run from before. */
const Runs = evolveTable(RunsV1, (t) => t.add("waited", int({ default: 0 })));

/** How long asking for a schedule again answers the one there is: whoever got no answer tries again soon. */
const AGAIN_MS = 5 * 60_000;
/** How many runs of a schedule are kept, the newest. */
export const KEPT = 200;
/** How many of a schedule's newest runs keep their session open. */
const CHATS = 5;
export const OPEN: readonly RunState[] = ["starting", "working", "waiting"];
/** The run asked for by hand with `request`. */
export const manualRun = (schedule: ScheduleId, request: string) => `${schedule}:by-hand:${request}` as RunId;

const Kept = obj({ schedule: ScheduleId, definition: Definition, person: PersonId, place: WorkspaceId, since: EpochMs, anchor: EpochMs });
export type Kept = Static<typeof Kept>;
export const RunOf = obj({ schedule: ScheduleId, run: Run });
export type RunOf = Static<typeof RunOf>;
export const OpenRun = obj({ schedule: ScheduleId, run: Run, countsFrom: EpochMs });
export type OpenRun = Static<typeof OpenRun>;

export const Store = schedulePlugin.local("store", {
  version: 1,
  params: {},
  members: {
    definitions: queries(Definition, { of: obj({ schedule: ScheduleId }) }),
    runs: queries(Run, { of: obj({ schedule: ScheduleId }) }),
    /** Changes with every schedule and run. */
    revision: str(),
    make: method(obj({ schedule: ScheduleId, draft: Decided, asked: str(), oppi: str(), person: PersonId, place: WorkspaceId })),
    /** The schedule `person` made with `asked` a moment ago, if nobody changed it since. */
    asked: method(obj({ asked: str(), person: PersonId }), union([ScheduleId, nul()])),
    /** Refused when `version` is no longer the current one, unless the schedule says all of `draft` already. */
    change: method(obj({ schedule: ScheduleId, version: int(), draft: Decided, person: PersonId })),
    /**
     * Writes a proposal into the schedule exactly as it is kept, once: a new one's while it is made (`now` is null), a
     * change's into its own, where that is as it was shown. `now`: its name and place at this moment, which Roam keeps.
     */
    take: method(obj({ proposal: ProposalId, schedule: ScheduleId, person: PersonId, now: union([obj({ name: str(), place: WorkspaceId }), nul()]) }), Taken),
    ...askMembers,
    /**
     * Whoever sets it active is who its runs act for from then on, in `place`: that is deciding that it runs unattended
     * there. Refused where it was moved since somebody decided that, unless they were told.
     */
    setStatus: method(obj({ schedule: ScheduleId, status: Status, person: PersonId, place: WorkspaceId, toldOfMove: bool() })),
    /** It is off in Oppi, where it came from. */
    offInOppi: method(obj({ schedule: ScheduleId })),
    /** Marks it, and pauses it, as it is no longer where somebody decided it runs. */
    moved: method(obj({ schedule: ScheduleId })),
    /** Deletes it; an open run is followed to its end first. */
    forget: method(obj({ schedule: ScheduleId })),
    all: method(obj({}), arr(Kept)),
    one: method(obj({ schedule: ScheduleId }), union([Kept, nul()])),
    /**
     * Writes the run of a time that came, and with it, that every time up to it is dealt with. It is skipped when `late`,
     * or when the run before has not ended: all it stands in the way of are one row.
     */
    claim: method(obj({ schedule: ScheduleId, run: RunId, at: EpochMs, late: bool() })),
    /** Writes a run asked for by hand, unless one is open: answers the one there is. */
    claimByHand: method(obj({ schedule: ScheduleId, run: RunId }), RunId),
    /** Deals with every time up to `at` without a run. */
    pass: method(obj({ schedule: ScheduleId, at: EpochMs })),
    /** Its times count from now: a clock that was far ahead dealt with times that are still to come. */
    setBack: method(obj({ schedule: ScheduleId })),
    /** The session made for an open run; false when another run has it. */
    made: method(obj({ run: RunId, session: WorkspaceId }), bool()),
    /** An open run works, or waits for a person. */
    follow: method(obj({ run: RunId, state: oneOf("working", "waiting") })),
    /** This computer slept for `ms`: that doesn't count towards the limit of what is at work. */
    slept: method(obj({ ms: int({ min: 0 }) })),
    /** Its limit counts anew: a stop of Roam cut it off, or the clock was set back. */
    again: method(obj({ run: RunId })),
    /** Ends an open run. The session of a quiet one before it may leave now, and that of each beyond the newest `CHATS`. */
    end: method(obj({ run: RunId, set: obj({ state: RunState, reason: Reason, said: str(), session: union([WorkspaceId, nul()]), quiet: bool(), cost: union([num(), nul()]) }) })),
    /** The runs that have not ended. */
    open: method(obj({}), arr(OpenRun)),
    /** The runs whose session is to be put away. */
    leaving: method(obj({}), arr(RunOf)),
    left: method(obj({ run: RunId, chat: oneOf("away", "kept") })),
    /** The run that has this session. */
    runIn: method(obj({ session: WorkspaceId }), union([RunOf, nul()])),
    run: method(obj({ run: RunId }), union([RunOf, nul()])),
    newest: method(obj({ schedule: ScheduleId, limit: int({ min: 1, max: KEPT }) }), arr(Run)),
    /** The runs of before `at` that hadn't ended by then. */
    openAt: method(obj({ at: EpochMs }), arr(RunOf)),
    /** The newest `limit` runs of a time. */
    between: method(obj({ from: EpochMs, to: EpochMs, limit: int({ min: 1 }) }), arr(RunOf)),
  },
});

type RowIn<T> = T extends TableDefinition<infer C, infer _K> ? RowOf<C> : never;
type ScheduleRow = RowIn<typeof Schedules>;
type RunRow = RowIn<typeof Runs>;

const definitionOf = ({ status, moved, oppi, waitsForOppi, trigger, prompt, model, agent, lateMs, limitMs, revision, next, createdAt, updatedAt }: Pick<ScheduleRow, (typeof DEFINITION)[number]>): Definition => ({
  status, moved, oppi, waitsForOppi, trigger, prompt, model, agent: agent ?? null, lateMs, limitMs, version: revision, next, createdAt, updatedAt,
});
const keptOf = (row: ScheduleRow): Kept => ({
  schedule: row.schedule,
  definition: definitionOf(row),
  person: row.person,
  place: row.place,
  since: row.since,
  anchor: row.anchor,
});
const runOf = ({ run, kind, at, state, reason, count, startedAt, endedAt, waited, session, chat, quiet, cost, said }: Pick<RunRow, (typeof RUN)[number]>): Run => ({
  run, kind, at, state, reason, count, startedAt, endedAt, workFrom: startedAt === NO_TIME ? NO_TIME : ((startedAt + waited) as EpochMs), session: session === "" ? null : (session as WorkspaceId), chat, quiet, cost: cost ?? null, said,
});
/** How long a run waited once it waits no more. A restart or a sleep moves `countsFrom`, but is no wait. */
const waitedBy = ({ waited, waitingSince }: Pick<RunRow, "waited" | "waitingSince">, now: number) => (waitingSince === NO_TIME ? waited : waited + Math.max(0, now - waitingSince));
/** A run as it is first written. */
const newRun = (schedule: ScheduleId, run: RunId, kind: Run["kind"], at: EpochMs, now: EpochMs, skipped: Reason = "none"): RunRow => ({
  run, schedule, kind, at, state: skipped === "none" ? "starting" : "skipped", reason: skipped, count: 1, startedAt: NO_TIME, endedAt: skipped === "none" ? NO_TIME : now,
  session: "", chat: "open", quiet: false, said: "", countsFrom: now, waitingSince: NO_TIME, waited: 0,
});
const DEFINITION = ["status", "moved", "oppi", "waitsForOppi", "trigger", "prompt", "model", "agent", "lateMs", "limitMs", "revision", "next", "createdAt", "updatedAt"] as const;
const RUN = ["run", "kind", "at", "state", "reason", "count", "startedAt", "endedAt", "waited", "session", "chat", "quiet", "cost", "said"] as const;

/** What runs start with: an agent, which brings its own model, or the model given. */
const runsAs = (agent: ScheduleAgent | undefined, { model = null }: Pick<Decided, "model">) => {
  if (agent !== undefined && model !== null) throw invalid("args", "schedule: an agent and a model", { message: messages.message("agentModel") });
  return { agent, model };
};
/** Whether both are the same agent on the same provider; how it is called since is no change of the schedule. */
export const sameAgent = (one: Chosen | undefined, other: Chosen | undefined) => one?.id === other?.id && one?.provider.id === other?.provider.id && one?.provider.type === other?.provider.type;

/** Refuses a trigger that is wrong, or whose one time is past. */
export function checked(trigger: Trigger, now: number): void {
  const wrong = wrongWith(trigger);
  if (wrong !== undefined) throw invalid("args", `schedule: ${wrong}`, { message: messages.message("wrongTimes", wrong) });
  if (trigger.type === "at" && trigger.at <= now) throw invalid("args", "schedule: that time is past", { message: messages.message("past") });
}

export function serveStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Store, (_params, self) => {
    const schedules = self.table(Schedules);
    const runs = self.table(Runs);
    const clock = self.registry(Clock);
    const time = () => clock.value() as EpochMs;
    const { inTx: asks, methods: askMethods } = serveAsks(self, () => clock.value());
    const nextOf = (row: Pick<ScheduleRow, "status" | "trigger" | "since" | "anchor">) =>
      (row.status === "active" ? (next(row.trigger, row.since, row.anchor) ?? NO_TIME) : NO_TIME) as EpochMs;
    const deal = (tx: Tx, row: ScheduleRow, at: EpochMs) => {
      if (at <= row.since) return;
      // Its one time is over: put away.
      const status = row.trigger.type === "at" && row.status === "active" ? "archived" : row.status;
      tx.update(schedules, { schedule: row.schedule }, { since: at, status, next: nextOf({ ...row, status, since: at }) });
    };
    const openOf = async (tx: Tx, schedule: ScheduleId) =>
      (await tx.page(runs, query(Runs).where((row) => and(inArray(row.state, [...OPEN]), eq(row.schedule, schedule))), 1)).items[0];
    const openRun = async (tx: Tx, run: RunId) => {
      const row = await tx.get(runs, { run });
      return row !== undefined && OPEN.includes(row.state) ? row : undefined;
    };
    /** Writes `run` and drops the oldest over `KEPT`, but none that is open or whose session is still to leave. */
    const add = async (tx: Tx, run: RunRow) => {
      let count = 1;
      for await (const old of tx.rows(runs, ofSchedule(run.schedule))) {
        count += 1;
        if (count > KEPT && !OPEN.includes(old.state) && old.chat !== "leaving" && !(old.quiet && old.chat === "open")) tx.delete(runs, { run: old.run });
      }
      tx.put(runs, run);
    };
    const existing = async (tx: Tx, schedule: ScheduleId) => {
      const row = await tx.get(schedules, { schedule });
      if (row === undefined) throw invalid("args", "schedule: it is gone", { message: messages.message("gone") });
      return row;
    };
    const ofSchedule = (schedule: ScheduleId) =>
      query(Runs)
        .where((row) => eq(row.schedule, schedule))
        .orderBy((row) => row.at, "desc");
    const putNew = (tx: Tx, { schedule, draft, person, place, asked = "", oppi = "" }: { schedule: ScheduleId; draft: Decided; person: PersonId; place: WorkspaceId; asked?: string; oppi?: string }) => {
      const now = time();
      checked(draft.trigger, now);
      const row = {
        schedule, status: oppi === "" ? ("active" as const) : ("paused" as const), oppi, waitsForOppi: oppi !== "", trigger: draft.trigger, prompt: draft.prompt,
        ...runsAs(draft.agent ?? undefined, draft), lateMs: draft.lateMs ?? LATE_MS, limitMs: draft.limitMs ?? LIMIT_MS, revision: 0, place, moved: false, gone: false,
        anchor: now, since: now, person, createdAt: now, updatedAt: now, asked,
      };
      tx.put(schedules, { ...row, next: nextOf(row) });
    };
    const askedBefore = async (tx: Tx, asked: string, person: PersonId) => {
      const same = await tx.page(schedules, query(Schedules).where((row) => and(eq(row.asked, asked), eq(row.person, person))), 100);
      const unchanged = ({ status, revision, gone, trigger, createdAt, updatedAt }: ScheduleRow) =>
        // A one-time schedule is put away by its run.
        revision === 0 && !gone && time() - createdAt < AGAIN_MS && (status === "active" || (status === "archived" && trigger.type === "at" && updatedAt === createdAt));
      return same.items.find(unchanged)?.schedule ?? null;
    };
    /** Whether `row` says all of `draft`. */
    const says = (row: ScheduleRow, draft: Decided) =>
      row.prompt === draft.prompt && JSON.stringify([row.trigger, row.model]) === JSON.stringify([draft.trigger, draft.model ?? null]) &&
      (draft.agent === undefined || sameAgent(row.agent, draft.agent ?? undefined)) && (draft.lateMs ?? row.lateMs) === row.lateMs && (draft.limitMs ?? row.limitMs) === row.limitMs;
    const putChanged = (tx: Tx, row: ScheduleRow, { draft, person }: { draft: Decided; person: PersonId }) => {
      const now = time();
      const other = JSON.stringify(row.trigger) !== JSON.stringify(draft.trigger);
      if (other) checked(draft.trigger, now);
      const changed = {
        ...row, trigger: draft.trigger, prompt: draft.prompt, ...runsAs(draft.agent === undefined ? row.agent : (draft.agent ?? undefined), draft), lateMs: draft.lateMs ?? row.lateMs,
        limitMs: draft.limitMs ?? row.limitMs, revision: row.revision + 1, person, updatedAt: now,
        // New times count from now: none of the past is missed.
        ...(other ? { anchor: now, since: now } : {}),
      };
      tx.put(schedules, { ...changed, next: nextOf(changed) });
    };
    /** Asks its person about a run that went wrong; not of a schedule put away, unless its one time was this run's. */
    const alarm = (tx: Tx, { run, kind }: Pick<RunRow, "run" | "kind">, { schedule, status, trigger, place }: ScheduleRow) => {
      if (status !== "archived" || (trigger.type === "at" && kind === "due")) asks.alarm(tx, { run, schedule, place });
    };
    const remove = (tx: Tx, schedule: ScheduleId) => {
      tx.delete(schedules, { schedule });
      tx.deleteWhere(runs, (row) => eq(row.schedule, schedule));
    };
    // What the book's readers wait on: a page reads the book itself again after a change.
    const allSchedules = self.query(schedules, query(Schedules), 2_000);
    const newestRuns = self.query(runs, query(Runs).orderBy((row) => row.at, "desc"), 100);
    return {
      definitions: self.queries(schedules, { map: definitionOf, reads: DEFINITION }, {
        // The key.
        of: ({ schedule }: { schedule: ScheduleId }) => query(Schedules).where((row) => eq(row.schedule, schedule)),
      }),
      runs: self.queries(runs, { map: runOf, reads: RUN }, {
        // `by_schedule`.
        of: ({ schedule }: { schedule: ScheduleId }) => ofSchedule(schedule),
      }),
      revision: self.derive([allSchedules, newestRuns], ([all, newest]) =>
        [
          ...all.map(({ schedule, revision, status, moved, waitsForOppi, next, updatedAt }) => `${schedule}${revision}${status}${moved}${waitsForOppi}${next}${updatedAt}`),
          ...newest.map(({ run, state, quiet, chat }) => `${run}${state}${quiet}${chat}`),
        ].reduce((hash, text) => {
          let mixed = hash;
          for (let at = 0; at < text.length; at += 1) mixed = Math.imul(mixed ^ text.charCodeAt(at), 16_777_619);
          return mixed;
        }, 2_166_136_261).toString(36),
      ),
      ...askMethods,
      asked: ({ asked, person }, ctx) => self.tx((tx) => askedBefore(tx, asked, person), ctx),
      make: (made, ctx) =>
        self.tx(async (tx) => {
          if (made.asked !== "" && (await askedBefore(tx, made.asked, made.person)) !== null) throw invalid("args", "schedule: made already");
          if (made.oppi !== "" && (await tx.page(schedules, query(Schedules).where((row) => and(eq(row.oppi, made.oppi), eq(row.gone, false))), 1)).items.length > 0)
            throw invalid("args", "schedule: brought over already", { message: messages.message("fromOppiTwice") });
          putNew(tx, made);
          return null;
        }, ctx),
      take: ({ proposal, schedule, person, now }, ctx) =>
        self.tx(async (tx) => {
          const asked = await asks.asking(tx, proposal);
          if (asked === undefined || asked.fresh !== (now === null) || (now !== null && asked.schedule !== schedule)) throw invalid("args", "schedule: that proposal waits for no answer", { message: messages.message("notWaiting") });
          const { trigger, prompt, agent } = asked.proposed;
          if (trigger?.type === "at" && trigger.at <= time()) return "past";
          if (now === null) putNew(tx, { schedule, draft: { trigger: trigger!, prompt: prompt!, agent }, person, place: asked.place });
          else {
            const row = await existing(tx, schedule);
            if (row.revision !== asked.version || row.status !== asked.status || now.name !== asked.named || now.place !== asked.place) return "changed";
            // All it doesn't propose stays, but for a model beside a new agent.
            putChanged(tx, row, { draft: { trigger: trigger ?? row.trigger, prompt: prompt ?? row.prompt, model: agent ? null : row.model, agent }, person });
          }
          asks.take(tx, proposal, schedule);
          return "done";
        }, ctx),
      change: ({ schedule, version, draft, person }, ctx) =>
        self.tx(async (tx) => {
          const row = await existing(tx, schedule);
          // Asked twice, as the first answer never came. Saved by another person, it is to act for them from then on.
          if (says(row, draft) && (row.person === person || row.revision !== version)) return null;
          if (row.revision !== version) throw invalid("args", `schedule: changed meanwhile (version ${row.revision})`, { message: messages.message("changedMeanwhile") });
          putChanged(tx, row, { draft, person });
          return null;
        }, ctx),
      setStatus: ({ schedule, status, person, place, toldOfMove }, ctx) =>
        self.tx(async (tx) => {
          const row = await existing(tx, schedule);
          if (row.status === status) return null;
          // Also in the moment before its move is marked.
          if (status === "active" && !toldOfMove && (row.moved || row.place !== place)) throw invalid("args", "schedule: it was moved to another project", { message: messages.message("movedAway") });
          if (status === "active" && row.waitsForOppi) throw invalid("args", "schedule: it may still be on in Oppi", { message: messages.message("fromOppi") });
          const now = time();
          // What came due while it was off is not missed.
          const changed = { ...row, status, since: status === "active" ? now : row.since, updatedAt: now, ...(status === "active" ? { person, place, moved: false } : {}) };
          tx.put(schedules, { ...changed, next: nextOf(changed) });
          return null;
        }, ctx),
      offInOppi: ({ schedule }, ctx) =>
        self.tx(async (tx) => {
          await existing(tx, schedule);
          tx.update(schedules, { schedule }, { waitsForOppi: false, updatedAt: time() });
          return null;
        }, ctx),
      moved: ({ schedule }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(schedules, { schedule });
          if (row !== undefined) tx.update(schedules, { schedule }, { status: row.status === "active" ? "paused" : row.status, moved: true, next: NO_TIME, updatedAt: time() });
          return null;
        }, ctx),
      forget: ({ schedule }, ctx) =>
        self.tx(async (tx) => {
          await asks.forget(tx, schedule);
          if ((await openOf(tx, schedule)) === undefined) remove(tx, schedule);
          else tx.update(schedules, { schedule }, { status: "archived", next: NO_TIME, gone: true });
          return null;
        }, ctx),
      all: (_args, ctx) =>
        self.tx(async (tx) => {
          const found: Kept[] = [];
          for await (const row of tx.rows(schedules, query(Schedules))) found.push(keptOf(row));
          return found;
        }, ctx),
      one: ({ schedule }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(schedules, { schedule });
          return row === undefined ? null : keptOf(row);
        }, ctx),
      claim: ({ schedule, run, at, late }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(schedules, { schedule });
          // Paused, or given other times, since it was read.
          if (row === undefined || row.status !== "active" || at <= row.since) return null;
          deal(tx, row, at);
          // Only a clock set back brings a time again.
          if ((await tx.get(runs, { run })) !== undefined) return null;
          const before = await openOf(tx, schedule);
          const skipped = late ? "late" : before === undefined ? "none" : before.state === "waiting" ? "asking" : "busy";
          const newest = (await tx.page(runs, ofSchedule(schedule), 1)).items[0];
          // Anything skipped since the open run began was skipped for it.
          if (before !== undefined && !late && newest?.state === "skipped" && newest.reason !== "late") {
            tx.update(runs, { run: newest.run }, { reason: skipped, count: newest.count + 1, endedAt: time() });
            return null;
          }
          await add(tx, newRun(schedule, run, "due", at, time(), skipped));
          if (late) alarm(tx, { run, kind: "due" }, row);
          return null;
        }, ctx),
      claimByHand: ({ schedule, run }, ctx) =>
        self.tx(async (tx) => {
          if ((await tx.get(runs, { run })) !== undefined) return run;
          const row = await existing(tx, schedule);
          // A one-time schedule is put away by its run, which may have failed.
          if (row.status === "archived" && row.trigger.type !== "at") throw invalid("args", "schedule: it is archived", { message: messages.message("runArchived") });
          const before = await openOf(tx, schedule);
          if (before !== undefined) return before.run;
          await add(tx, newRun(schedule, run, "manual", time(), time()));
          return run;
        }, ctx),
      pass: ({ schedule, at }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(schedules, { schedule });
          if (row !== undefined) deal(tx, row, at);
          return null;
        }, ctx),
      setBack: ({ schedule }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(schedules, { schedule });
          const now = time();
          if (row === undefined || row.since <= now) return null;
          const back = { since: now, anchor: Math.min(row.anchor, now) as EpochMs };
          tx.update(schedules, { schedule }, { ...back, next: nextOf({ ...row, ...back }) });
          return null;
        }, ctx),
      made: ({ run, session }, ctx) =>
        self.tx(async (tx) => {
          const has = (await tx.page(runs, query(Runs).where((row) => eq(row.session, session)), 1)).items[0];
          if (has === undefined && (await openRun(tx, run)) !== undefined) tx.update(runs, { run }, { session });
          return has === undefined || has.run === run;
        }, ctx),
      follow: ({ run, state }, ctx) =>
        self.tx(async (tx) => {
          const row = await openRun(tx, run);
          if (row === undefined || row.state === state) return null;
          const now = time();
          if (row.state === "starting") asks.begun(tx, run);
          tx.update(runs, { run }, {
            state,
            ...(row.state === "starting" ? { startedAt: now } : {}),
            ...(state === "waiting" ? { waitingSince: now } : row.state === "waiting" ? { waitingSince: NO_TIME, waited: waitedBy(row, now), countsFrom: (now < row.waitingSince ? now : row.countsFrom + now - row.waitingSince) as EpochMs } : {}),
          });
          return null;
        }, ctx),
      slept: ({ ms }, ctx) =>
        self.tx(async (tx) => {
          const now = time();
          // One that waits for a person counts from when they answer.
          for await (const row of tx.rows(runs, query(Runs).where((each) => inArray(each.state, ["starting", "working"])))) tx.update(runs, { run: row.run }, { countsFrom: Math.min(now, row.countsFrom + ms) as EpochMs });
          return null;
        }, ctx),
      again: ({ run }, ctx) =>
        self.tx(async (tx) => {
          const row = await openRun(tx, run);
          if (row !== undefined) tx.update(runs, { run }, { countsFrom: time(), ...(row.waitingSince === NO_TIME ? {} : { waitingSince: time() }) });
          return null;
        }, ctx),
      end: ({ run, set: { session, cost, ...set } }, ctx) =>
        self.tx(async (tx) => {
          const row = await openRun(tx, run);
          if (row === undefined) return null;
          asks.begun(tx, run);
          // Dated by a clock that was ahead, a run would hold a place among the newest until then.
          const now = time();
          let chats = session === null || row.at > now ? 0 : 1;
          for await (const old of tx.rows(runs, ofSchedule(row.schedule))) {
            if (old.run === run || old.session === "" || old.reason === "gone" || (old.chat !== "open" && old.chat !== "kept")) continue;
            if (old.at <= now && (!old.quiet || old.chat === "kept")) chats += 1;
            // One whose question is still open, or whose proposal waits, is looked at again when the next run has ended.
            if (old.chat === "open" && (old.quiet || chats > CHATS) && !(await asks.alarmed(tx, old.run)) && !(await asks.proposes(tx, old.session))) tx.update(runs, { run: old.run }, { chat: "leaving" });
          }
          tx.update(runs, { run }, { ...set, ...(cost === null ? {} : { cost }), session: session ?? "", endedAt: now, waited: waitedBy(row, now) });
          const of = await tx.get(schedules, { schedule: row.schedule });
          if (of?.gone) remove(tx, row.schedule);
          // The others are what a person did: stopped it, put its session away, moved the schedule.
          else if (of !== undefined && ["failed", "limit", "rights"].includes(set.reason)) alarm(tx, row, of);
          return null;
        }, ctx),
      open: (_args, ctx) =>
        self.tx(async (tx) => {
          const open: OpenRun[] = [];
          for await (const row of tx.rows(runs, query(Runs).where((each) => inArray(each.state, [...OPEN])))) open.push({ schedule: row.schedule, run: runOf(row), countsFrom: row.countsFrom });
          return open;
        }, ctx),
      leaving: (_args, ctx) =>
        self.tx(async (tx) => {
          const leaving = await tx.page(runs, query(Runs).where((row) => eq(row.chat, "leaving")), 100);
          return leaving.items.map((row) => ({ schedule: row.schedule, run: runOf(row) }));
        }, ctx),
      left: ({ run, chat }, ctx) =>
        self.tx(async (tx) => {
          tx.update(runs, { run }, { chat });
          return null;
        }, ctx),
      runIn: ({ session }, ctx) =>
        self.tx(async (tx) => {
          const [row] = (await tx.page(runs, query(Runs).where((row) => eq(row.session, session)), 1)).items;
          return row === undefined ? null : { schedule: row.schedule, run: runOf(row) };
        }, ctx),
      run: ({ run }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(runs, { run });
          return row === undefined ? null : { schedule: row.schedule, run: runOf(row) };
        }, ctx),
      newest: ({ schedule, limit }, ctx) => self.tx(async (tx) => (await tx.page(runs, ofSchedule(schedule), limit)).items.map(runOf), ctx),
      openAt: ({ at }, ctx) =>
        self.tx(async (tx) => {
          const found: RunOf[] = [];
          // `by_state`, and `by_at` from as long ago as a run may work.
          for (const where of [
            query(Runs).where((each) => and(inArray(each.state, [...OPEN]), lt(each.at, at))),
            query(Runs).where((each) => and(gte(each.at, (at - LONGEST_MS) as EpochMs), lt(each.at, at), gt(each.endedAt, at))),
          ])
            for await (const row of tx.rows(runs, where)) found.push({ schedule: row.schedule, run: runOf(row) });
          return found;
        }, ctx),
      between: ({ from, to, limit }, ctx) =>
        self.tx(async (tx) => {
          // `by_at`.
          const found = await tx.page(runs, query(Runs).where((row) => and(gte(row.at, from), lt(row.at, to))).orderBy((row) => row.at, "desc"), limit);
          return found.items.map((row) => ({ schedule: row.schedule, run: runOf(row) }));
        }, ctx),
    };
  });
}
