// What people are asked about schedules, kept beside them so that each step is written in one go with what it is about: an
// agent's proposal from its call until the agent knows the answer, and a run that went wrong until somebody has decided.
// Beside them, which of Roam's requests are ours, and the model a run keeps to because its person allowed it.

import {
  and, arr, bool, EpochMs, eq, evolveTable, forbidden, gte, inArray, int, invalid, json, lt, method, ne, NO_TIME, nul, obj, oneOf, opt, PersonId, query, type RequestId, type RowOf, SessionId, type Static, type StoreSelf, str, type TableDefinition,
  type PiRoamPrincipal, ThingId, type Tx, union, WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import type { Now } from "./clock.ts";
import { Model, Name, ProposalId, Prompt, RunId, ScheduleAgent, Trigger } from "./contract.ts";
import { schedulePlugin } from "./plugin.ts";

/** How long a question waits, and how long its answer stands for the same proposal made again. */
export const WEEK_MS = 7 * 86_400_000;
/** How many proposals of one session may wait for an answer. */
export const OPEN_MAX = 3;
/** And of all sessions together for one project: an agent may start more sessions. */
export const PLACE_MAX = 5;
/**
 * How long a request is known as ours, as none is open for longer than a week and the phone's history shows the newest
 * few; and how long the model of a run that was allowed and never asked for is kept.
 */
const KNOWN_MS = 30 * 86_400_000;
/** The schedule of a proposal for a new one, until it is made. */
const NONE = "";

/** What a proposal would set; the rest stays as it is, or is the usual. */
const PROPOSED = { name: opt(Name), trigger: opt(Trigger), prompt: opt(Prompt) };
/** `agentModel`: the model of `agent` when it was shown. */
export const Proposed = obj({ ...PROPOSED, agent: opt(ScheduleAgent), agentModel: opt(str()) });
export type Proposed = Static<typeof Proposed>;

/** What the question about a proposal says, and the schedule's version, name and status it says it of: a yes is for that only. */
const Shown = { text: str(), version: int(), named: str(), status: str() };
type Shown = { readonly text: string; readonly version: number; readonly named: string; readonly status: string };

/** One thing a person decides by. `was`: what it is now, where that is something else. `same`: it stays as it is. */
const Fact = obj({ label: str(), value: str(), was: opt(str()), same: opt(bool()) });
/** Words that are told to an agent, whole. `from`: the first line that changes, from 1. */
const Verbatim = obj({ label: str(), lines: arr(str()), from: opt(int()) });
/** A question in its parts, as the Oppi plugin's Inbox takes them (`askers`). Only names and `verbatim` are words somebody else gave. */
export const Parts = obj({ headline: str(), notes: arr(str()), facts: arr(Fact), verbatim: arr(Verbatim) });
export type Parts = Static<typeof Parts>;
export type Fact = Static<typeof Fact>;
export type Verbatim = Static<typeof Verbatim>;

const ProposalsV1 = schedulePlugin.table("proposals", {
  version: 1,
  columns: {
    proposal: ProposalId,
    /** The same for the same proposal, whoever makes it. */
    same: str(),
    /** The same for every proposal about the same schedule, or for a new one of the same name there: a no is about that. */
    subject: str(),
    session: str<SessionId>(),
    /** The project it is for, or where its schedule was when it was shown. */
    place: WorkspaceId,
    schedule: str(),
    fresh: bool(),
    proposed: json(obj(PROPOSED), { version: 1 }),
    ...Shown,
    /** Rises when it has to be asked anew. */
    round: int(),
    /** asking: its question is open, or about to be. taken: a yes is written into the schedule. settled: the agent is still to be told. */
    state: str<"asking" | "taken" | "settled" | "told">(),
    /** undone: it came to nothing, but no person said no. */
    answer: str<"" | "yes" | "no" | "never" | "undone">(),
    words: str(),
    /** When it was made, or a person said no. */
    at: EpochMs,
  },
  key: ["proposal"],
  indexes: { by_same: ["same", "proposal"], by_subject: ["subject", "proposal"], by_state: ["state", "proposal"], by_session: ["session", "proposal"], by_schedule: ["schedule", "proposal"] },
});
/** Version 2: a proposal may name an agent. */
const Proposals = evolveTable(ProposalsV1, (t) => t.json("proposed", json(Proposed, { version: 2, migrate: (old) => old as Proposed })));

/** The parts of the text of each that is asked about; a table of its own, so that a version from before it still reads the others. */
const Asked = schedulePlugin.table("asked", { version: 1, columns: { proposal: ProposalId, parts: json(Parts, { version: 1 }) }, key: ["proposal"] });

const Alarms = schedulePlugin.table("alarms", {
  version: 1,
  columns: {
    run: RunId,
    schedule: ThingId,
    place: WorkspaceId,
    /** Whom it asks; "" until that is known. */
    person: str(),
  },
  key: ["run"],
});

/** What a request of ours asks about; "other": a proposal, or that something was not done. */
const About = oneOf("failed", "skipped", "other");
/** Those we raised, by the id Roam gave them. */
const Requests = schedulePlugin.table("requests", {
  version: 1,
  columns: {
    request: str<RequestId>(),
    about: str<Static<typeof About>>(),
    /** The run that went wrong; "": it is about none. */
    run: str(),
    at: EpochMs,
    /** What running it again would have used when the phone last asked, and when that was, by this computer's own clock. */
    model: json(Model, { version: 1 }),
    checkedAt: EpochMs,
  },
  key: ["request"],
});
/** The model a person allowed for a run they are about to ask for, until it has started. */
const Allowed = schedulePlugin.table("allowed", { version: 1, columns: { run: RunId, model: json(ModelChoice, { version: 1 }), at: EpochMs }, key: ["run"] });

type RowIn<T> = T extends TableDefinition<infer C, infer _K> ? RowOf<C> : never;
export type ProposalRow = RowIn<typeof Proposals>;
export type AlarmRow = RowIn<typeof Alarms>;

export const Kept = obj({
  proposal: ProposalId, session: SessionId, place: WorkspaceId, schedule: str(), fresh: bool(), proposed: Proposed, ...Shown, round: int(),
  state: oneOf("asking", "taken", "settled", "told"), answer: oneOf("", "yes", "no", "never", "undone"), words: str(),
});
export type KeptProposal = Static<typeof Kept>;
const Alarm = obj({ run: RunId, schedule: ThingId, place: WorkspaceId, person: str() });
export type Alarm = Static<typeof Alarm>;
const Ours = obj({ request: str<RequestId>(), about: About, run: str() });
export type Ours = Static<typeof Ours>;

export const askMembers = {
  /** Changes with everything still to be asked, done or told. */
  asks: str(),
  /** Keeps a proposal to be asked about, or answers the same one, or one about the same that a person said no to, of the last week. */
  propose: method(obj({ proposal: ProposalId, same: str(), subject: str(), session: SessionId, place: WorkspaceId, schedule: str(), proposed: Proposed, ...Shown, parts: Parts }), Kept),
  /** What stands in the way of any new proposal about `subject`: a person's no of the last week, answered as it was, or else refused as `propose` does; null: nothing. */
  standing: method(obj({ subject: str(), session: SessionId, place: WorkspaceId }), union([Kept, nul()])),
  proposal: method(obj({ proposal: ProposalId }), union([Kept, nul()])),
  /** The parts of its question; null: a version from before them asked. */
  partsOf: method(obj({ proposal: ProposalId }), union([Parts, nul()])),
  /** Those whose agent doesn't know the answer yet. */
  untold: method(obj({}), arr(ProposalId)),
  /** Asks anew, with other words. */
  askAnew: method(obj({ proposal: ProposalId, ...Shown, parts: Parts })),
  settle: method(obj({ proposal: ProposalId, answer: oneOf("yes", "no", "never", "undone"), words: str() })),
  told: method(obj({ proposal: ProposalId })),
  alarms: method(obj({}), arr(Alarm)),
  alarmAsks: method(obj({ run: RunId, person: PersonId })),
  alarmOver: method(obj({ run: RunId })),
  /** Notes a request as ours; one that is noted stays as it is. */
  raised: method(Ours),
  ours: method(obj({}), arr(Ours)),
  /** The phone is told that saying "Run again" to `request` uses `model`. */
  checks: method(obj({ request: str<RequestId>(), model: ModelChoice })),
  /** What it was told last. */
  checked: method(obj({ request: str<RequestId>() }), union([obj({ model: ModelChoice, at: EpochMs }), nul()])),
  /** A run about to be asked for uses `model`, which its person allowed, whatever its schedule or project says by its start. */
  keepTo: method(obj({ run: RunId, model: ModelChoice })),
  keepsTo: method(obj({ run: RunId }), Model),
};

const keptOf = ({ same: _same, subject: _subject, at: _at, ...row }: ProposalRow): KeptProposal => row;

/** The tables' methods, and what the schedules' own writes do to them in the same transaction. */
export function serveAsks(self: StoreSelf<PiRoamPrincipal>, now: Now) {
  const proposals = self.table(Proposals);
  const shownParts = self.table(Asked);
  const alarms = self.table(Alarms);
  const requests = self.table(Requests);
  const allowed = self.table(Allowed);
  const untold = self.query(proposals, query(Proposals).where((row) => ne(row.state, "told")), 1_000);
  const open = self.query(alarms, query(Alarms), 1_000);
  const update = (proposal: ProposalId, state: ProposalRow["state"], set: Partial<ProposalRow>, ctx: Parameters<typeof self.tx>[1]) =>
    self.tx(async (tx) => {
      if ((await tx.get(proposals, { proposal }))?.state === state) tx.update(proposals, { proposal }, set);
      return null;
    }, ctx);
  const standing = async (tx: Tx, { subject, session, place }: { subject: string; session: SessionId; place: WorkspaceId }): Promise<ProposalRow | undefined> => {
    const never = await tx.page(proposals, query(Proposals).where((row) => and(eq(row.session, session), eq(row.answer, "never"))), 1);
    if (never.items.length > 0) throw forbidden("A person asked that this session propose nothing more.");
    const refused = await tx.page(proposals, query(Proposals).where((row) => and(eq(row.subject, subject), inArray(row.answer, ["no", "never"]), gte(row.at, (now() - WEEK_MS) as EpochMs))), 1);
    if (refused.items[0] !== undefined) return refused.items[0];
    let [ofSession, ofPlace] = [0, 0];
    for await (const row of tx.rows(proposals, query(Proposals).where((each) => eq(each.state, "asking")))) {
      if (row.session === session) ofSession += 1;
      if (row.place === place) ofPlace += 1;
    }
    if (ofSession >= OPEN_MAX) throw invalid("args", `${OPEN_MAX} proposals of this session wait for an answer already. Wait for those.`);
    if (ofPlace >= PLACE_MAX) throw invalid("args", `${PLACE_MAX} proposals for this project wait for an answer already. Wait for those.`);
    return undefined;
  };
  return {
    inTx: {
      /** The proposal while its yes may still be taken. */
      asking: async (tx: Tx, proposal: ProposalId) => {
        const row = await tx.get(proposals, { proposal });
        return row?.state === "asking" ? row : undefined;
      },
      take: (tx: Tx, proposal: ProposalId, schedule: ThingId) => void tx.update(proposals, { proposal }, { state: "taken", schedule }),
      alarm: (tx: Tx, alarm: { readonly run: RunId; readonly schedule: ThingId; readonly place: WorkspaceId }) => void tx.put(alarms, { ...alarm, person: "" }),
      /** Whether the question about `run` is still open. */
      alarmed: async (tx: Tx, run: RunId) => (await tx.get(alarms, { run })) !== undefined,
      /** `run` has started, or won't. */
      begun: (tx: Tx, run: RunId) => void tx.delete(allowed, { run }),
      /** Whether a proposal of `session` waits: its agent doesn't know the answer yet. */
      proposes: async (tx: Tx, session: string) => (await tx.page(proposals, query(Proposals).where((row) => and(eq(row.session, session as SessionId), ne(row.state, "told"))), 1)).items.length > 0,
      forget: async (tx: Tx, schedule: ThingId) => {
        for await (const { proposal, fresh, state } of tx.rows(proposals, query(Proposals).where((row) => eq(row.schedule, schedule)))) {
          // Its make didn't stand: the yes is still to be done.
          if (fresh && state === "taken") tx.update(proposals, { proposal }, { state: "asking", schedule: NONE });
          // Made and removed since: it may be proposed again.
          else if (state === "told") tx.delete(proposals, { proposal });
        }
      },
    },
    methods: {
      asks: self.derive([untold, open], ([asked, alarmed]) => JSON.stringify([asked.map(({ proposal, state, round }) => [proposal, state, round]), alarmed.map(({ run }) => run)])),
      propose: ({ proposal, same, subject, session, parts, ...asked }: { proposal: ProposalId; same: string; subject: string; session: SessionId; place: WorkspaceId; schedule: string; proposed: Proposed; parts: Parts } & Shown, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const at = now() as EpochMs;
          tx.deleteWhere(proposals, (row) => and(eq(row.state, "told"), ne(row.answer, "never"), lt(row.at, (at - WEEK_MS) as EpochMs)));
          const before = (await tx.page(proposals, query(Proposals).where((row) => eq(row.same, same)), 1)).items[0];
          if (before !== undefined) return keptOf(before);
          const stands = await standing(tx, { subject, session, place: asked.place });
          if (stands !== undefined) return keptOf(stands);
          const row: ProposalRow = { proposal, same, subject, session, ...asked, fresh: asked.schedule === NONE, round: 0, state: "asking", answer: "", words: "", at };
          tx.put(proposals, row);
          tx.put(shownParts, { proposal, parts });
          return keptOf(row);
        }, ctx),
      standing: (asked: { subject: string; session: SessionId; place: WorkspaceId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await standing(tx, asked);
          return row === undefined ? null : keptOf(row);
        }, ctx),
      proposal: ({ proposal }: { proposal: ProposalId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await tx.get(proposals, { proposal });
          return row === undefined ? null : keptOf(row);
        }, ctx),
      partsOf: ({ proposal }: { proposal: ProposalId }, ctx: Parameters<typeof self.tx>[1]) => self.tx(async (tx) => (await tx.get(shownParts, { proposal }))?.parts ?? null, ctx),
      untold: (_args: object, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const found: ProposalId[] = [];
          for await (const { proposal } of tx.rows(proposals, query(Proposals).where((row) => inArray(row.state, ["asking", "taken", "settled"])))) found.push(proposal);
          return found;
        }, ctx),
      askAnew: ({ proposal, parts, ...shown }: { proposal: ProposalId; parts: Parts } & Shown, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await tx.get(proposals, { proposal });
          if (row?.state !== "asking") return null;
          tx.update(proposals, { proposal }, { ...shown, round: row.round + 1 });
          tx.put(shownParts, { proposal, parts });
          return null;
        }, ctx),
      settle: ({ proposal, answer, words }: { proposal: ProposalId; answer: "yes" | "no" | "never" | "undone"; words: string }, ctx: Parameters<typeof self.tx>[1]) =>
        update(proposal, answer === "yes" ? "taken" : "asking", { state: "settled", answer, words, ...(answer === "no" || answer === "never" ? { at: now() as EpochMs } : {}) }, ctx),
      told: ({ proposal }: { proposal: ProposalId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          if ((await tx.get(proposals, { proposal }))?.state !== "settled") return null;
          tx.update(proposals, { proposal }, { state: "told" });
          tx.delete(shownParts, { proposal });
          return null;
        }, ctx),
      alarms: (_args: object, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const found: Alarm[] = [];
          for await (const row of tx.rows(alarms, query(Alarms))) found.push(row);
          return found;
        }, ctx),
      alarmAsks: ({ run, person }: { run: RunId; person: PersonId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          if ((await tx.get(alarms, { run })) !== undefined) tx.update(alarms, { run }, { person });
          return null;
        }, ctx),
      alarmOver: ({ run }: { run: RunId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          tx.delete(alarms, { run });
          return null;
        }, ctx),
      raised: ({ request, about, run }: Ours, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          if ((await tx.get(requests, { request })) !== undefined) return null;
          const at = now() as EpochMs;
          tx.deleteWhere(requests, (row) => lt(row.at, (at - KNOWN_MS) as EpochMs));
          tx.put(requests, { request, about, run, at, model: null, checkedAt: NO_TIME });
          return null;
        }, ctx),
      ours: (_args: object, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const found: Ours[] = [];
          for await (const { request, about, run } of tx.rows(requests, query(Requests))) found.push({ request, about, run });
          return found;
        }, ctx),
      checks: ({ request, model }: { request: RequestId; model: ModelChoice }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          tx.update(requests, { request }, { model, checkedAt: Date.now() as EpochMs });
          return null;
        }, ctx),
      checked: ({ request }: { request: RequestId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await tx.get(requests, { request });
          return row === undefined || row.model === null ? null : { model: row.model, at: row.checkedAt };
        }, ctx),
      keepTo: ({ run, model }: { run: RunId; model: ModelChoice }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const at = now() as EpochMs;
          tx.deleteWhere(allowed, (row) => lt(row.at, (at - KNOWN_MS) as EpochMs));
          tx.put(allowed, { run, model, at });
          return null;
        }, ctx),
      keepsTo: ({ run }: { run: RunId }, ctx: Parameters<typeof self.tx>[1]) => self.tx(async (tx) => (await tx.get(allowed, { run }))?.model ?? null, ctx),
    },
  };
}
