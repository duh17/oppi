// The plugin's kinds: a schedule (`oppi.schedule.schedule`), which lives in the place its runs start in, and the one book
// of them in Global (`oppi.schedule.schedules`), the page that lists every schedule its reader may see. Data only.

import {
  admin,
  arr,
  bool,
  type Brand,
  editor,
  described,
  EpochMs,
  int,
  lit,
  method,
  nul,
  num,
  obj,
  oneOf,
  opt,
  Server,
  SessionId,
  type Static,
  str,
  ThingId,
  union,
  viewer,
  WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { messages } from "./messages.ts";
import { schedulePlugin } from "./plugin.ts";

const TimeZone = str({ min: 1, max: 100 });

/** When a schedule is due: once, every so often, or by a cron expression (`cron.ts`) in its time zone. */
export const Trigger = union([
  obj({ type: lit("at"), at: EpochMs, timeZone: TimeZone }),
  obj({ type: lit("every"), intervalMs: int({ min: 60_000, max: 366 * 86_400_000 }), timeZone: TimeZone }),
  obj({ type: lit("cron"), expression: str({ min: 1, max: 400 }), timeZone: TimeZone }),
]);
export type Trigger = Static<typeof Trigger>;

export const Prompt = str({ min: 1, max: 100_000 });
/** Null: the place's own default. */
export const Model = union([ModelChoice, nul()]);
export type Model = Static<typeof Model>;

/** The AI provider an agent runs on: Roam's thing, what stands before the slash in the agent's model, and what people call it. */
const AgentProvider = obj({ id: str<ModelChoice["provider"]>(), type: str(), name: str() });
export type AgentProvider = Static<typeof AgentProvider>;
/** The saved agent of the plugin Agents (`agents.ts`) that runs start as, with its name and provider when a person decided on it: on another provider it starts none. */
export const ScheduleAgent = obj({ id: str(), name: str(), provider: AgentProvider });
export type ScheduleAgent = Static<typeof ScheduleAgent>;
/** An agent as a person picks it: `provider`, the one they were shown. */
export const Chosen = obj({ id: str({ min: 1, max: 100 }), provider: AgentProvider });
export type Chosen = Static<typeof Chosen>;
/** An agent its reader may start in a project now. `model`: as its file has it, `anthropic/claude-…`. */
export const OfferedAgent = obj({ id: str(), name: str(), model: str(), provider: AgentProvider });
export type OfferedAgent = Static<typeof OfferedAgent>;
/** How a schedule's agent stands now. `cant`: why none of its runs start, in words for a person; "": they do. */
export const AgentNow = obj({ name: str(), model: str(), provider: str(), cant: str() });
export type AgentNow = Static<typeof AgentNow>;

const MINUTE = 60_000;
const DAY = 86_400_000;
/** How late a missed run may still start; 0: never late. */
export const LateMs = int({ min: 0, max: 30 * DAY });
export const LATE_MS = 12 * 60 * MINUTE;
export const LONGEST_MS = 7 * DAY;
/** How long a run may work before it is stopped. */
export const LimitMs = int({ min: MINUTE, max: LONGEST_MS });
export const LIMIT_MS = 2 * 60 * MINUTE;

/** Archived: put away, as a one-time schedule is after its run. */
export const Status = oneOf("active", "paused", "archived");
export type Status = Static<typeof Status>;

export type RunId = Brand<string, "oppi.schedule.run">;
export const RunId = str<RunId>();

export const RunState = oneOf("starting", "working", "waiting", "done", "failed", "skipped");
export type RunState = Static<typeof RunState>;

/** Why a run failed or was skipped. The detail, where there is one, is in `said`. */
export const Reason = oneOf("none", "late", "busy", "asking", "limit", "rights", "stopped", "failed", "gone", "moved");
export type Reason = Static<typeof Reason>;

/**
 * Where a run's session is. `open`: there. `leaving`: about to be put away, as enough newer runs have ended. `away`: put
 * away, and can't be opened until somebody restores it. `kept`: there for good, as somebody wrote in it or restored it.
 */
export const Chat = oneOf("open", "leaving", "away", "kept");
export type Chat = Static<typeof Chat>;

export const Run = obj({
  run: RunId,
  kind: oneOf("due", "manual"),
  /** The time it was due, or asked for by hand. */
  at: EpochMs,
  state: RunState,
  reason: Reason,
  /** Of a skipped one, how many times in a row the same run before stood in the way; else 1. */
  count: int({ min: 1 }),
  /** `NO_TIME` until then. */
  startedAt: EpochMs,
  endedAt: EpochMs,
  /** What its work counts from: its start, moved on by the time it waited for somebody, as far as that is over and known. The page's; `NO_TIME` until it started. */
  workFrom: EpochMs,
  /** Null until it is made. */
  session: union([WorkspaceId, nul()]),
  chat: Chat,
  /** It had nothing to report. */
  quiet: bool(),
  /** What its session and its subagents used, in dollars; null: not known. */
  cost: union([num(), nul()]),
  /** The start of its last answer, or what went wrong. */
  said: str(),
});
export type Run = Static<typeof Run>;

export const Definition = obj({
  status: Status,
  /** It was moved to another project, and paused if it was active: nobody decided yet that it runs there. */
  moved: bool(),
  /** The Oppi schedule it was brought over from (`scripts/from-oppi.ts`); "": none. */
  oppi: str(),
  /** That one may still be on, so this one can't be. */
  waitsForOppi: bool(),
  trigger: Trigger,
  prompt: Prompt,
  /** Null with an agent, which brings its own. */
  model: Model,
  /** Null: a run is a plain session. */
  agent: union([ScheduleAgent, nul()]),
  lateMs: LateMs,
  limitMs: LimitMs,
  /** Rises with each change of what it does, not with a pause. */
  version: int({ min: 0 }),
  /** `NO_TIME` while nothing is to come. */
  next: EpochMs,
  createdAt: EpochMs,
  updatedAt: EpochMs,
});
export type Definition = Static<typeof Definition>;

const WHAT = { trigger: Trigger, prompt: Prompt, model: opt(Model), lateMs: opt(LateMs), limitMs: opt(LimitMs) };
/**
 * What a person decides of a schedule. `agent`: with the provider they were shown, and refused where it runs on another
 * by now; null: none; left out of a change: the one it has, as it was decided.
 */
const DRAFT = { ...WHAT, agent: opt(union([Chosen, nul()])) };
export const Draft = obj(DRAFT);
export type Draft = Static<typeof Draft>;
/** The same, once its agent was looked up. */
export const Decided = obj({ ...WHAT, agent: opt(union([ScheduleAgent, nul()])) });
export type Decided = Static<typeof Decided>;

/** What an agent proposes, as the server keeps it from the proposal to the yes. */
export type ProposalId = Brand<string, "oppi.schedule.proposal">;
export const ProposalId = str<ProposalId>();
export const Name = str({ min: 1, max: 200 });
/** How much of a name a question shows: an agent proposes none that is longer. */
export const SHOWN_NAME = 80;
export const Proposal = obj({
  workspace: opt(described(WorkspaceId, "Where a new schedule's runs start. Left out: the project your session is in.")),
  schedule: opt(described(ThingId, "The schedule to change. Left out: a new one.")),
  name: opt(str({ min: 1, max: SHOWN_NAME })),
  trigger: opt(described(Trigger, "When it runs: `at` once (ms since 1970), `every` so many ms, or a five-field `cron` expression; `timeZone`: a place's, as in Europe/Berlin, or UTC.")),
  prompt: opt(described(str({ min: 1, max: 4_000 }), "Everything a run's agent is told, plain text. The person sees all of it.")),
  agent: opt(described(str({ min: 1, max: 100 }), "A saved agent of the person's, by its name, that the runs start as, with its own role, model and tools. Only if you were told to use it.")),
});
export type Proposal = Static<typeof Proposal>;
export const ProposalAnswer = obj({ proposal: ProposalId, state: oneOf("waiting", "yes", "no"), words: str() });
export type ProposalAnswer = Static<typeof ProposalAnswer>;

/** What became of a yes: done, the schedule changed since it was asked, or its one time is past. */
export const Taken = oneOf("done", "changed", "past");
export type Taken = Static<typeof Taken>;

/** Where a session's own agents propose schedules. It decides nothing: a person does, in Roam's Inbox. */
export const Proposals = schedulePlugin.remote("proposals", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: {},
  methods: { propose: method(Proposal, ProposalAnswer) },
});

/**
 * What the kinds here have in common: nothing. Roam 1.11.0 lists a kind without an interface with a field left undefined,
 * and then fails to tell open pages and working sessions of it when the plugin comes while Roam runs (`switched.test.ts`).
 */
export const Part = schedulePlugin.interface("part", { version: 1, ticks: {} });

export const ScheduleView = schedulePlugin.view("schedule");

export const ScheduleKind = schedulePlugin.thing("schedule", {
  implements: Part,
  version: 1,
  // An agent may only propose one: nothing runs unattended that no person decided.
  make: { atLeast: editor, for: "people" },
  /** An Editor's agents don't move or remove one either. */
  placeAtLeast: { people: editor, agents: admin },
  /**
   * A draft, or a proposal somebody said yes to: the stored one is made, whatever else is said. `asked`: refused while
   * the same person's schedule made with the same is new and unchanged. `oppi`: the Oppi schedule it is brought over from;
   * it is made paused, and once.
   */
  input: union([obj({ ...DRAFT, asked: opt(str({ min: 1, max: 100 })), oppi: opt(str({ min: 1, max: 100 })) }), obj({ proposal: ProposalId })]),
  state: { definition: Definition, runs: arr(Run) },
  methods: {
    /** Refused when `version` is no longer the current one. Whoever changes it is who its runs act for. */
    change: method(obj({ version: int({ min: 0 }), draft: Draft })),
    /** Makes the change a proposal shows, unless the schedule is no longer the one it was shown with. */
    accept: method(obj({ proposal: ProposalId }), Taken),
    /** `movedTo`: the project that whoever sets it active was told it was moved to. After a move it is refused without that. */
    setStatus: method(obj({ status: Status, movedTo: opt(WorkspaceId) })),
    /** Somebody has seen that it is off in Oppi: it may be resumed. */
    offInOppi: method(obj({})),
    /** Starts a run now; the same `request` again answers the same run. */
    runNow: method(obj({ request: str({ min: 1, max: 100 }) }), RunId),
    /** Brings back the session of a run that was put away, for good, as Roam lets whoever asks; answers the session. */
    restoreChat: method(obj({ run: RunId }), WorkspaceId),
    /** How its agent stands now, for the person its runs act for; null: it has none. */
    agentNow: method(obj({}), union([AgentNow, nul()])),
    /** The agents the caller may start in its project now; none without the plugin Agents. */
    agents: method(obj({}), arr(OfferedAgent)),
    /** Of `runs`, those whose session is there, and those whose session is put away and `restoreChat` would bring back, whoever put it away. */
    chats: method(obj({ runs: arr(RunId, { max: 100 }) }), obj({ open: arr(RunId), away: arr(RunId) })),
  },
  // Running it now starts a session in its person's name, which takes an Editor.
  ticks: {
    read: { label: messages.message("tickRead"), gives: ["definition", "runs", "agentNow"], atLeast: viewer },
    edit: { label: messages.message("tickEdit"), for: "people", gives: ["read", "change", "accept", "setStatus", "offInOppi", "runNow", "restoreChat", "chats", "agents"], atLeast: editor },
  },
});

/** A schedule in the book. */
export const Entry = obj({
  schedule: ThingId,
  workspace: WorkspaceId,
  name: str(),
  place: str(),
  definition: Definition,
  /** The newest run, and the newest that was not skipped. */
  last: union([Run, nul()]),
  ran: union([Run, nul()]),
});
export type Entry = Static<typeof Entry>;

/** A schedule on the calendar, with what a run's card says of it. */
export const CalendarSchedule = obj({ schedule: ThingId, workspace: WorkspaceId, name: str(), place: str(), status: Status, moved: bool(), trigger: Trigger });
export type CalendarSchedule = Static<typeof CalendarSchedule>;
export const CalendarRun = obj({ schedule: ThingId, run: Run });
export type CalendarRun = Static<typeof CalendarRun>;
/** A time to come. */
export const CalendarTime = obj({ schedule: ThingId, at: EpochMs });
export type CalendarTime = Static<typeof CalendarTime>;
/**
 * A day of a schedule that runs too often to list: how many runs it had, how many of them failed, and how many come.
 * `state`: how it stands; failed only while no later run went well. `cut`: the history no longer has all of its runs.
 */
export const Fold = obj({ schedule: ThingId, day: int({ min: 0 }), ran: int({ min: 0 }), failed: int({ min: 0 }), coming: int({ min: 0 }), state: union([RunState, nul()]), cut: bool() });
export type Fold = Static<typeof Fold>;
/** `now`: the server's time. */
export const Calendar = obj({ now: EpochMs, schedules: arr(CalendarSchedule), runs: arr(CalendarRun), coming: arr(CalendarTime), folds: arr(Fold) });
export type Calendar = Static<typeof Calendar>;

export const SchedulesView = schedulePlugin.view("schedules");

export const SchedulesKind = schedulePlugin.thing("schedules", {
  implements: Part,
  version: 1,
  /** Changes with anything the methods answer. */
  state: { revision: str() },
  methods: {
    entries: method(obj({}), arr(Entry)),
    /**
     * What ran and what comes on the days that begin at `days`, whose last is their end, at most 62: the reader's own
     * days, as only their browser knows, and what began before and went on into them. `of`: all of one schedule on those
     * days, nothing folded.
     */
    calendar: method(obj({ days: arr(EpochMs, { min: 2, max: 63 }), of: opt(ThingId) }), Calendar),
    /** The agents the reader may start in `workspace` now; none without the plugin Agents. */
    agents: method(obj({ workspace: WorkspaceId }), arr(OfferedAgent)),
  },
  ticks: { read: { label: messages.message("tickRead"), for: "people", gives: ["revision", "entries", "calendar", "agents"], atLeast: viewer } },
  seed: { name: "Schedules", input: {} },
});
