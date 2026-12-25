// The starts of sessions, each written before anything of it is made. It checks no caller. A row stays as long as its
// session: it says which agent works there, and who started it, for whoever is to hear of its end.

import { arr, bool, EpochMs, eq, type FacetHost, inArray, int, method, nul, obj, oneOf, type PiRoamPrincipal, queries, query, type Static, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { AgentId, Outcome } from "./contract.ts";
import { agentsPlugin } from "./plugin.ts";

/**
 * `begun`: nobody has written in its session yet, so a stop puts that away. `sending`: its first message is decided, and
 * goes out once, whatever stops. `started`: it is out, or left to the page of the person who starts it.
 */
export const State = oneOf("begun", "sending", "started");
export type State = Static<typeof State>;

const Starts = agentsPlugin.table("starts", {
  version: 1,
  columns: {
    /** Who asked, and their request: the same is one start. */
    key: str(),
    /** What was asked, digested: another start under the same request is refused. */
    asked: str(),
    /** Its own id, which names its session until this row knows it. */
    start: str(),
    agent: str<AgentId>(),
    name: str(),
    project: WorkspaceId,
    /** The session whose agent started it; "": a person did. */
    starter: str(),
    /** Its name and its Agent to agent at the start, for when it is put away before the first message is out. */
    starterName: str(),
    network: str(),
    state: str<State>(),
    /** "": not made, or a stop came before it was written here. */
    session: str(),
    /** Its first message until that is out; "": the person's page sends it. */
    task: str(),
    at: EpochMs,
  },
  key: ["key"],
  indexes: { by_session: ["session", "key"], by_state: ["state", "key"] },
});
export const StartRow = obj({ key: str(), asked: str(), start: str(), agent: AgentId, name: str(), project: WorkspaceId, starter: str(), starterName: str(), network: str(), state: State, session: str(), task: str(), at: EpochMs });
export type StartRow = Static<typeof StartRow>;
const COLUMNS = ["key", "asked", "start", "agent", "name", "project", "starter", "starterName", "network", "state", "session", "task", "at"] as const;

/**
 * `follows`: it works, or stands failed and may go on. The rest is over. `told`. `withheld`: the two aren't known to be on
 * one side of a closed project. `noRole`: the starter may not open it any more. `unheard`: the starter was put away.
 * `enough`: too many failures in a row. `lost`: it couldn't be told for hours.
 */
export const ReportState = oneOf("follows", "told", "withheld", "noRole", "unheard", "enough", "lost");
export type ReportState = Static<typeof ReportState>;

/** Which ends an agent that started sessions is to be told, and was. Never the words of one. A table of its own: a start by a person has none. */
const Reports = agentsPlugin.table("reports", {
  version: 1,
  columns: {
    session: WorkspaceId,
    /** The start's own id: what is told goes under it, so Roam takes it once. */
    start: str(),
    name: str(),
    starter: str(),
    /** When it was started. */
    at: EpochMs,
    state: str<ReportState>(),
    /** How many ends were told, the last one when, and how that was. */
    told: int(),
    toldAt: EpochMs,
    outcome: str<Outcome>(),
    /** How many failures in a row that one was for its starter (`reports.ts`); 0: it was none. */
    round: int(),
    /** The newest entry of its transcript that was told of; 0: none. */
    mark: int(),
    /** How Roam's row of it stood when it was last looked into, and nothing new was there. */
    seen: str(),
  },
  key: ["session"],
  indexes: { by_state: ["state", "session"], by_starter: ["starter", "session"] },
});
export const ReportRow = obj({ session: WorkspaceId, start: str(), name: str(), starter: str(), at: EpochMs, state: ReportState, told: int(), toldAt: EpochMs, outcome: Outcome, round: int(), mark: int(), seen: str() });
export type ReportRow = Static<typeof ReportRow>;
const OPEN = "follows";

export const Store = agentsPlugin.local("store", {
  version: 1,
  params: {},
  members: {
    starts: queries(StartRow, { of: obj({ session: str({ min: 1 }) }) }),
    one: method(obj({ key: str() }), union([StartRow, nul()])),
    of: method(obj({ session: str({ min: 1 }) }), union([StartRow, nul()])),
    /** The starts of `sessions`, as far as those are started ones. */
    among: method(obj({ sessions: arr(str()) }), arr(StartRow)),
    /** Those a stop may have cut off. */
    open: method(obj({}), arr(StartRow)),
    put: method(StartRow),
    /** Its first message is out: from now on its end is told to whoever started it, if an agent did. */
    started: method(StartRow),
    /** Which agent runs in each session. */
    agents: arr(obj({ session: WorkspaceId, agent: AgentId })),
    /** Every start whose session was made and handed over. */
    all: method(obj({}), arr(StartRow)),
    /** Those whose end is to be told yet. */
    follows: arr(ReportRow),
    reports: method(obj({}), arr(ReportRow)),
    /** Nothing new had happened when its row stood at `seen`. */
    saw: method(obj({ session: WorkspaceId, seen: str() })),
    /** Its starter was told an end. `last`: nothing more is told after it. */
    told: method(obj({ session: WorkspaceId, outcome: Outcome, round: int(), mark: int(), seen: str(), last: bool() })),
    /** What was told, or is to be, of the sessions `starter` started. */
    ofStarter: method(obj({ starter: str({ min: 1 }) }), arr(ReportRow)),
    close: method(obj({ session: WorkspaceId, state: ReportState })),
    drop: method(obj({ key: str() })),
    /** Forgets the closed reports of starts before `before`, and answers the sessions of those starts: which of them are gone, Roam says. */
    old: method(obj({ before: EpochMs }), arr(WorkspaceId)),
    forget: method(obj({ sessions: arr(WorkspaceId) })),
    /** The session is gone for good. */
    gone: method(obj({ session: str({ min: 1 }) })),
  },
});

export function serveStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Store, (_params, self) => {
    const starts = self.table(Starts);
    const reports = self.table(Reports);
    const following = self.query(reports, query(Reports).where((row) => eq(row.state, OPEN)), 2_000);
    const handedOver = self.query(starts, query(Starts).where((row) => eq(row.state, "started")), 10_000);
    const ofSession = ({ session }: { session: string }) => query(Starts).where((row) => eq(row.session, session));
    return {
      starts: self.queries(starts, { map: (row) => row as StartRow, reads: COLUMNS }, { of: ofSession }),
      one: ({ key }, ctx) => self.tx(async (tx) => ((await tx.get(starts, { key })) as StartRow | undefined) ?? null, ctx),
      of: (asked, ctx) => self.tx(async (tx) => ((await tx.page(starts, ofSession(asked), 1)).items[0] as StartRow | undefined) ?? null, ctx),
      among: ({ sessions }, ctx) => self.tx(async (tx) => {
        const rows: StartRow[] = [];
        for await (const row of tx.rows(starts, query(Starts).where((each) => inArray(each.session, sessions)))) rows.push(row as StartRow);
        return rows;
      }, ctx),
      open: (_args, ctx) => self.tx(async (tx) => {
        const rows: StartRow[] = [];
        for await (const row of tx.rows(starts, query(Starts).where((each) => inArray(each.state, ["begun", "sending"])))) rows.push(row as StartRow);
        return rows;
      }, ctx),
      put: (row, ctx) => self.tx(async (tx) => (tx.put(starts, row), null), ctx),
      started: (row, ctx) => self.tx(async (tx) => {
        const { session, start, name, starter, at } = row;
        tx.put(starts, { ...row, state: "started", task: "" });
        if (starter !== "" && (await tx.get(reports, { session: session as WorkspaceId })) === undefined)
          tx.put(reports, { session: session as WorkspaceId, start, name, starter, at, state: OPEN, told: 0, toldAt: 0 as EpochMs, outcome: "done", round: 0, mark: 0, seen: "" });
        return null;
      }, ctx),
      all: (_args, ctx) => self.tx(async (tx) => {
        const rows: StartRow[] = [];
        for await (const row of tx.rows(starts, query(Starts).where((each) => eq(each.state, "started")))) rows.push(row as StartRow);
        return rows;
      }, ctx),
      agents: self.derive([handedOver], ([rows]) => rows.map(({ session, agent }) => ({ session: session as WorkspaceId, agent }))),
      follows: self.derive([following], ([rows]) => rows as readonly ReportRow[] as ReportRow[]),
      reports: (_args, ctx) => self.tx(async (tx) => {
        const rows: ReportRow[] = [];
        for await (const row of tx.rows(reports, query(Reports))) rows.push(row as ReportRow);
        return rows;
      }, ctx),
      saw: ({ session, seen }, ctx) => self.tx(async (tx) => (tx.update(reports, { session }, { seen }), null), ctx),
      told: ({ session, last, ...set }, ctx) => self.tx(async (tx) => {
        const row = await tx.get(reports, { session });
        if (row !== undefined) tx.update(reports, { session }, { ...set, state: last ? "told" : OPEN, told: row.told + 1, toldAt: Date.now() as EpochMs });
        return null;
      }, ctx),
      ofStarter: ({ starter }, ctx) => self.tx(async (tx) => {
        const rows: ReportRow[] = [];
        for await (const row of tx.rows(reports, query(Reports).where((each) => eq(each.starter, starter)))) rows.push(row as ReportRow);
        return rows;
      }, ctx),
      close: ({ session, state }, ctx) => self.tx(async (tx) => (tx.update(reports, { session }, { state }), null), ctx),
      old: ({ before }, ctx) => self.tx(async (tx) => {
        for await (const { session, state, at } of tx.rows(reports, query(Reports))) if (state !== OPEN && at < before) tx.delete(reports, { session });
        const sessions: WorkspaceId[] = [];
        for await (const { session, at } of tx.rows(starts, query(Starts).where((each) => eq(each.state, "started")))) if (at < before) sessions.push(session as WorkspaceId);
        return sessions;
      }, ctx),
      forget: ({ sessions }, ctx) => self.tx(async (tx) => {
        for (const session of sessions) tx.deleteWhere(starts, (row) => eq(row.session, session));
        return null;
      }, ctx),
      drop: ({ key }, ctx) => self.tx(async (tx) => (tx.delete(starts, { key }), null), ctx),
      gone: ({ session }, ctx) => self.tx(async (tx) => {
        tx.deleteWhere(starts, (row) => eq(row.session, session));
        // One whose end is to be told yet stays until its starter knows that it is gone.
        const row = await tx.get(reports, { session: session as WorkspaceId });
        if (row !== undefined && row.state !== OPEN) tx.delete(reports, { session: session as WorkspaceId });
        return null;
      }, ctx),
    };
  });
}
