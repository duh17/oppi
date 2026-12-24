// The starts of sessions, each written before anything of it is made. It checks no caller. A row stays as long as its
// session: it says which agent works there, and who started it, for whoever is to hear of its end.

import { arr, EpochMs, eq, type FacetHost, inArray, method, nul, obj, oneOf, type PiRoamPrincipal, queries, query, type Static, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { AgentId } from "./contract.ts";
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

export const Store = agentsPlugin.local("store", {
  version: 1,
  params: {},
  members: {
    starts: queries(StartRow, { of: obj({ session: str({ min: 1 }) }) }),
    one: method(obj({ key: str() }), union([StartRow, nul()])),
    of: method(obj({ session: str({ min: 1 }) }), union([StartRow, nul()])),
    /** Those a stop may have cut off. */
    open: method(obj({}), arr(StartRow)),
    put: method(StartRow),
    drop: method(obj({ key: str() })),
    /** The session is gone for good. */
    gone: method(obj({ session: str({ min: 1 }) })),
  },
});

export function serveStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Store, (_params, self) => {
    const starts = self.table(Starts);
    const ofSession = ({ session }: { session: string }) => query(Starts).where((row) => eq(row.session, session));
    return {
      starts: self.queries(starts, { map: (row) => row as StartRow, reads: COLUMNS }, { of: ofSession }),
      one: ({ key }, ctx) => self.tx(async (tx) => ((await tx.get(starts, { key })) as StartRow | undefined) ?? null, ctx),
      of: (asked, ctx) => self.tx(async (tx) => ((await tx.page(starts, ofSession(asked), 1)).items[0] as StartRow | undefined) ?? null, ctx),
      open: (_args, ctx) => self.tx(async (tx) => {
        const rows: StartRow[] = [];
        for await (const row of tx.rows(starts, query(Starts).where((each) => inArray(each.state, ["begun", "sending"])))) rows.push(row as StartRow);
        return rows;
      }, ctx),
      put: (row, ctx) => self.tx(async (tx) => (tx.put(starts, row), null), ctx),
      drop: ({ key }, ctx) => self.tx(async (tx) => (tx.delete(starts, { key }), null), ctx),
      gone: ({ session }, ctx) => self.tx(async (tx) => (tx.deleteWhere(starts, (row) => eq(row.session, session)), null), ctx),
    };
  });
}
