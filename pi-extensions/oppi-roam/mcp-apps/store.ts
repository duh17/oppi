// The calls that have a view, in Pi Roam's own database: what the tool was given and what it answered, which no transcript
// keeps for a script's call. A call goes with its session, after three months, past 200 of its chat, or when all together get too
// large, the oldest first. Checks no caller.

import { arr, bool, EpochMs, eq, type FacetHost, int, json, lit, map, method, nul, obj, PersonId, type PiRoamPrincipal, queries, query, SessionId, type Static, str, type Tx, union, unknown } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

const DAYS = 90;
const ALL_BYTES_MAX = 256 * 1024 * 1024;
const ROWS_MAX = 5_000;
const IN_SESSION_MAX = 200;

/** An MCP server: `id` stays the same for as long as the person's settings name the same server at the same address. */
export const ServerRow = obj({ id: str(), name: str(), url: str(), here: bool(), kind: union([lit("thing"), lit("file")]) });
/** What of a call its chat is told. `name`: the tool as agents call it. */
const BRIEF = { id: str(), session: SessionId, call: str(), name: str(), server: ServerRow, tool: str(), page: str() };
export const Brief = obj(BRIEF);
export type Brief = Static<typeof Brief>;
/** `definition`: the tool as its server listed it. */
export const Kept = obj({ ...BRIEF, definition: map(unknown()), arguments: map(unknown()), result: map(unknown()) });
export type Kept = Static<typeof Kept>;

const Calls = oppiMobile.table("mcp-app-calls", {
  version: 1,
  // `bytes`: of its body, and of what its view keeps for everybody.
  columns: { id: str(), session: SessionId, call: str(), name: str(), server: json(ServerRow, { version: 1 }), tool: str(), page: str(), bytes: int(), at: EpochMs },
  key: ["id"],
  indexes: { by_session: ["session", "at"], by_at: ["at"] },
});
/** Apart from the calls, which are read all at once to see what goes. */
const Bodies = oppiMobile.table("mcp-app-bodies", { version: 1, columns: { id: str(), definition: str(), arguments: str(), result: str() }, key: ["id"] });
/** What a view had kept, for one person and one call. */
const States = oppiMobile.table("mcp-app-states", { version: 1, columns: { id: str(), person: PersonId, session: SessionId, state: str(), at: EpochMs }, key: ["id", "person"], indexes: { by_session: ["session"] } });

export const McpAppStore = oppiMobile.local("mcp-app-store", {
  version: 1,
  params: {},
  members: {
    /** A session's, the newest first. */
    calls: queries(Brief, { ofSession: obj({ session: SessionId }) }),
    briefs: method(obj({ ids: arr(str(), { max: 500 }) }), arr(Brief)),
    read: method(obj({ id: str() }), union([Kept, nul()])),
    /** The oldest of its session past `IN_SESSION_MAX` go. */
    keep: method(obj({ kept: Kept, at: int() })),
    /** Takes away what is too old, or too much of all chats together, what views keep included. It looks at every call. */
    sweep: method(obj({ at: int() })),
    viewState: method(obj({ id: str(), person: PersonId }), union([map(unknown()), nul()])),
    /** `state` null: none any more. */
    setState: method(obj({ id: str(), person: PersonId, state: union([map(unknown()), nul()]) })),
    drop: method(obj({ session: SessionId })),
  },
});

const briefOf = ({ id, session, call, name, server, tool, page }: Brief): Brief => ({ id, session, call, name, server, tool, page });

export function serveMcpAppStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(McpAppStore, (_params, self) => {
    const calls = self.table(Calls);
    const bodies = self.table(Bodies);
    const states = self.table(States);
    const forget = (tx: Tx, id: string) => {
      tx.delete(calls, { id });
      tx.delete(bodies, { id });
      tx.deleteWhere(states, (each) => eq(each.id, id));
    };
    return {
      calls: self.queries(
        calls,
        { map: briefOf, reads: ["id", "session", "call", "name", "server", "tool", "page"] },
        { ofSession: ({ session }: { session: SessionId }) => query(Calls).where((row) => eq(row.session, session)).orderBy((row) => row.at, "desc") },
      ),
      briefs: ({ ids }, ctx) =>
        self.tx(async (tx) => {
          const rows = await Promise.all(ids.map((id) => tx.get(calls, { id })));
          return rows.flatMap((row) => (row ? [briefOf(row)] : []));
        }, ctx),
      read: ({ id }, ctx) =>
        self.tx(async (tx) => {
          const [row, body] = [await tx.get(calls, { id }), await tx.get(bodies, { id })];
          return row && body ? { ...briefOf(row), definition: JSON.parse(body.definition), arguments: JSON.parse(body.arguments), result: JSON.parse(body.result) } : null;
        }, ctx),
      keep: ({ kept: { definition, arguments: given, result, ...kept }, at }, ctx) =>
        self.tx(async (tx) => {
          const [d, a, r] = [definition, given, result].map((value) => JSON.stringify(value)) as [string, string, string];
          tx.put(calls, { ...kept, bytes: d.length + a.length + r.length, at: at as EpochMs });
          tx.put(bodies, { id: kept.id, definition: d, arguments: a, result: r });
          // What else there is, as it was before this one.
          let count = 1;
          const gone: string[] = [];
          for await (const { id } of tx.rows(calls, query(Calls).where((row) => eq(row.session, kept.session)).orderBy((row) => row.at, "desc"))) if (id !== kept.id && (count += 1) > IN_SESSION_MAX) gone.push(id);
          for (const id of gone) forget(tx, id);
          return null;
        }, ctx),
      sweep: ({ at }, ctx) =>
        self.tx(async (tx) => {
          let [all, count] = [0, 0];
          const since = at - DAYS * 86_400_000;
          const gone: string[] = [];
          for await (const row of tx.rows(calls, query(Calls).orderBy((each) => each.at, "desc"))) {
            all += row.bytes;
            count += 1;
            if (row.at < since || all > ALL_BYTES_MAX || count > ROWS_MAX) gone.push(row.id);
          }
          for (const id of gone) forget(tx, id);
          return null;
        }, ctx),
      viewState: ({ id, person }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(states, { id, person });
          return row ? JSON.parse(row.state) : null;
        }, ctx),
      setState: ({ id, person, state }, ctx) =>
        self.tx(async (tx) => {
          const [row, before] = [await tx.get(calls, { id }), await tx.get(states, { id, person })];
          const words = state === null || row === undefined ? "" : JSON.stringify(state);
          if (words === "" || row === undefined) tx.delete(states, { id, person });
          else tx.put(states, { id, person, session: row.session, state: words, at: Date.now() as EpochMs });
          if (row) tx.put(calls, { ...row, bytes: row.bytes + words.length - (before?.state.length ?? 0) });
          return null;
        }, ctx),
      drop: ({ session }, ctx) =>
        self.tx(async (tx) => {
          for await (const { id } of tx.rows(calls, query(Calls).where((row) => eq(row.session, session)))) tx.delete(bodies, { id });
          tx.deleteWhere(calls, (row) => eq(row.session, session));
          tx.deleteWhere(states, (row) => eq(row.session, session));
          return null;
        }, ctx),
    };
  });
}
