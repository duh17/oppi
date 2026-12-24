// What people are asked about schedules, kept beside them so that each step is written in one go with what it is about: an
// agent's proposal from its call until the agent knows the answer, and a run that went wrong until somebody has decided.

import {
  and, arr, bool, EpochMs, eq, forbidden, gte, inArray, int, invalid, json, lt, method, ne, nul, obj, oneOf, opt, PersonId, query, type RowOf, SessionId, type Static, type StoreSelf, str, type TableDefinition,
  type PiRoamPrincipal, ThingId, type Tx, union, WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import type { Now } from "./clock.ts";
import { Name, ProposalId, Prompt, RunId, Trigger } from "./contract.ts";
import { schedulePlugin } from "./plugin.ts";

/** How long a question waits, and how long its answer stands for the same proposal made again. */
export const WEEK_MS = 7 * 86_400_000;
/** How many proposals of one session may wait for an answer. */
export const OPEN_MAX = 3;
/** And of all sessions together for one project: an agent may start more sessions. */
export const PLACE_MAX = 5;
/** The schedule of a proposal for a new one, until it is made. */
const NONE = "";

/** What a proposal would set; the rest stays as it is, or is the usual. */
export const Proposed = obj({ name: opt(Name), trigger: opt(Trigger), prompt: opt(Prompt) });
export type Proposed = Static<typeof Proposed>;

/** What the question about a proposal says, and the schedule's version, name and status it says it of: a yes is for that only. */
const Shown = { text: str(), version: int(), named: str(), status: str() };
type Shown = { readonly text: string; readonly version: number; readonly named: string; readonly status: string };

const Proposals = schedulePlugin.table("proposals", {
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
    proposed: json(Proposed, { version: 1 }),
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

export const askMembers = {
  /** Changes with everything still to be asked, done or told. */
  asks: str(),
  /** Keeps a proposal to be asked about, or answers the same one, or one about the same that a person said no to, of the last week. */
  propose: method(obj({ proposal: ProposalId, same: str(), subject: str(), session: SessionId, place: WorkspaceId, schedule: str(), proposed: Proposed, ...Shown }), Kept),
  proposal: method(obj({ proposal: ProposalId }), union([Kept, nul()])),
  /** Those whose agent doesn't know the answer yet. */
  untold: method(obj({}), arr(ProposalId)),
  /** Asks anew, with other words. */
  askAnew: method(obj({ proposal: ProposalId, ...Shown })),
  settle: method(obj({ proposal: ProposalId, answer: oneOf("yes", "no", "never", "undone"), words: str() })),
  told: method(obj({ proposal: ProposalId })),
  alarms: method(obj({}), arr(Alarm)),
  alarmAsks: method(obj({ run: RunId, person: PersonId })),
  alarmOver: method(obj({ run: RunId })),
};

const keptOf = ({ same: _same, subject: _subject, at: _at, ...row }: ProposalRow): KeptProposal => row;

/** The tables' methods, and what the schedules' own writes do to them in the same transaction. */
export function serveAsks(self: StoreSelf<PiRoamPrincipal>, now: Now) {
  const proposals = self.table(Proposals);
  const alarms = self.table(Alarms);
  const untold = self.query(proposals, query(Proposals).where((row) => ne(row.state, "told")), 1_000);
  const open = self.query(alarms, query(Alarms), 1_000);
  const update = (proposal: ProposalId, state: ProposalRow["state"], set: Partial<ProposalRow>, ctx: Parameters<typeof self.tx>[1]) =>
    self.tx(async (tx) => {
      if ((await tx.get(proposals, { proposal }))?.state === state) tx.update(proposals, { proposal }, set);
      return null;
    }, ctx);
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
      propose: ({ proposal, same, subject, session, ...asked }: { proposal: ProposalId; same: string; subject: string; session: SessionId; place: WorkspaceId; schedule: string; proposed: Proposed } & Shown, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const at = now() as EpochMs;
          tx.deleteWhere(proposals, (row) => and(eq(row.state, "told"), ne(row.answer, "never"), lt(row.at, (at - WEEK_MS) as EpochMs)));
          const before = (await tx.page(proposals, query(Proposals).where((row) => eq(row.same, same)), 1)).items[0];
          if (before !== undefined) return keptOf(before);
          const never = await tx.page(proposals, query(Proposals).where((row) => and(eq(row.session, session), eq(row.answer, "never"))), 1);
          if (never.items.length > 0) throw forbidden("A person asked that this session propose nothing more.");
          const refused = await tx.page(proposals, query(Proposals).where((row) => and(eq(row.subject, subject), inArray(row.answer, ["no", "never"]), gte(row.at, (at - WEEK_MS) as EpochMs))), 1);
          if (refused.items[0] !== undefined) return keptOf(refused.items[0]);
          let [ofSession, ofPlace] = [0, 0];
          for await (const row of tx.rows(proposals, query(Proposals).where((each) => eq(each.state, "asking")))) {
            if (row.session === session) ofSession += 1;
            if (row.place === asked.place) ofPlace += 1;
          }
          if (ofSession >= OPEN_MAX) throw invalid("args", `${OPEN_MAX} proposals of this session wait for an answer already. Wait for those.`);
          if (ofPlace >= PLACE_MAX) throw invalid("args", `${PLACE_MAX} proposals for this project wait for an answer already. Wait for those.`);
          const row: ProposalRow = { proposal, same, subject, session, ...asked, fresh: asked.schedule === NONE, round: 0, state: "asking", answer: "", words: "", at };
          tx.put(proposals, row);
          return keptOf(row);
        }, ctx),
      proposal: ({ proposal }: { proposal: ProposalId }, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await tx.get(proposals, { proposal });
          return row === undefined ? null : keptOf(row);
        }, ctx),
      untold: (_args: object, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const found: ProposalId[] = [];
          for await (const { proposal } of tx.rows(proposals, query(Proposals).where((row) => inArray(row.state, ["asking", "taken", "settled"])))) found.push(proposal);
          return found;
        }, ctx),
      askAnew: ({ proposal, ...shown }: { proposal: ProposalId } & Shown, ctx: Parameters<typeof self.tx>[1]) =>
        self.tx(async (tx) => {
          const row = await tx.get(proposals, { proposal });
          if (row?.state === "asking") tx.update(proposals, { proposal }, { ...shown, round: row.round + 1 });
          return null;
        }, ctx),
      settle: ({ proposal, answer, words }: { proposal: ProposalId; answer: "yes" | "no" | "never" | "undone"; words: string }, ctx: Parameters<typeof self.tx>[1]) =>
        update(proposal, answer === "yes" ? "taken" : "asking", { state: "settled", answer, words, ...(answer === "no" || answer === "never" ? { at: now() as EpochMs } : {}) }, ctx),
      told: ({ proposal }: { proposal: ProposalId }, ctx: Parameters<typeof self.tx>[1]) => update(proposal, "settled", { state: "told" }, ctx),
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
    },
  };
}
