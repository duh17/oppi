// The saved agents and their pictures. It checks no caller and no rule: `edit.ts` does, and `saved.ts` reads them for the rest.

import { arr, bool, bytes, EpochMs, type FacetHost, int, json, method, nul, obj, opt, PersonId, type PiRoamPrincipal, query, type Static, str, union } from "@earendil-works/pi-roam/v1";
import { AgentId, Picture } from "./contract.ts";
import { agentsPlugin } from "./plugin.ts";

/** More than anybody keeps, put away ones among them. */
export const AGENTS_MAX = 200;
const Ids = json(arr(str()), { version: 1 });
const Some = json(union([arr(str()), nul()]), { version: 1 });

const AgentsTable = agentsPlugin.table("agents", {
  version: 1,
  columns: {
    agent: str<AgentId>(),
    /** Whose it is: nobody else changes it. */
    person: str<PersonId>(),
    name: str(),
    purpose: str(),
    role: str(),
    /** `provider/model`. */
    model: str(),
    thinking: str(),
    /** By Pi Roam's names; null: every tool of its project. */
    tools: Some,
    /** Null: everywhere outside a closed project. */
    projects: Some,
    mayStart: Ids,
    otherModels: Ids,
    whenAgentStarts: str(),
    lasting: bool(),
    /** "": as the app's settings say. */
    chatStyle: str(),
    /** The SHA-256 of its picture, in base64url; "": none. */
    picture: str(),
    /** Put away: nobody starts it, and what knows it by its id still finds it. */
    away: bool(),
    /** Rises with each change. */
    version: int(),
    changedBy: str<PersonId>(),
    changedAt: EpochMs,
    createdAt: EpochMs,
  },
  key: ["agent"],
});
const Pictures = agentsPlugin.table("pictures", { version: 1, columns: { picture: str(), type: str(), /** In base64. */ bytes: str() }, key: ["picture"] });

const Row = obj({
  agent: AgentId, person: PersonId, name: str(), purpose: str(), role: str(), model: str(), thinking: str(), tools: union([arr(str()), nul()]), projects: union([arr(str()), nul()]), mayStart: arr(str()), otherModels: arr(str()),
  whenAgentStarts: str(), lasting: bool(), chatStyle: str(), picture: str(), away: bool(), version: int(), changedBy: PersonId, changedAt: EpochMs, createdAt: EpochMs,
});
export type AgentRow = Static<typeof Row>;
/** With the name as people tell names apart. */
export const plain = (name: string) => name.normalize("NFKC").trim().toLowerCase();
const inOrder = (rows: readonly AgentRow[]) => rows.toSorted((a, b) => a.createdAt - b.createdAt || a.name.localeCompare(b.name));

export const AgentStore = agentsPlugin.local("agent-store", {
  version: 1,
  params: {},
  members: {
    /** Live, in the order they were made. */
    agents: arr(Row),
    /** The same at this moment. */
    all: method(obj({}), arr(Row)),
    /**
     * Writes `row` if the agent still stands at version `was`; 0: it is new. `taken`: another that isn't put away has its
     * name. A picture no agent has any more goes.
     */
    put: method(obj({ row: Row, was: int(), picture: opt(Picture) }), str<"done" | "changed" | "taken" | "full">()),
    picture: method(obj({ picture: str() }), union([Picture, nul()])),
    /** For `take-over.ts`: writes all of them at once, unless there is any already. */
    fill: method(obj({ rows: arr(Row), pictures: arr(obj({ picture: str(), type: str(), bytes: bytes() })) }), bool()),
  },
});

export function serveAgentStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(AgentStore, (_params, self) => {
    const agents = self.table(AgentsTable);
    const pictures = self.table(Pictures);
    const every = self.query(agents, query(AgentsTable), AGENTS_MAX * 2);
    const rowsIn = async (tx: { rows: typeof Object } | any): Promise<AgentRow[]> => {
      const rows: AgentRow[] = [];
      for await (const row of tx.rows(agents, query(AgentsTable))) rows.push(row as AgentRow);
      return inOrder(rows);
    };
    return {
      agents: self.derive([every], ([rows]) => inOrder(rows as readonly AgentRow[])),
      all: (_args, ctx) => self.tx((tx) => rowsIn(tx), ctx),
      put: ({ row, was, picture }, ctx) => self.tx(async (tx) => {
        const rows = await rowsIn(tx);
        const now = rows.find(({ agent }) => agent === row.agent);
        if ((now?.version ?? 0) !== was) return "changed";
        if (!row.away && rows.some((each) => each.agent !== row.agent && !each.away && plain(each.name) === plain(row.name))) return "taken";
        if (now === undefined && rows.length >= AGENTS_MAX) return "full";
        if (picture !== undefined) tx.put(pictures, { picture: row.picture, type: picture.type, bytes: Buffer.from(picture.bytes).toString("base64") });
        tx.put(agents, row);
        if (now !== undefined && now.picture !== "" && now.picture !== row.picture && !rows.some((each) => each.agent !== row.agent && each.picture === now.picture)) tx.delete(pictures, { picture: now.picture });
        return "done";
      }, ctx),
      picture: ({ picture }, ctx) => self.tx(async (tx) => {
        const row = await tx.get(pictures, { picture });
        return row === undefined ? null : { type: row.type as Picture["type"], bytes: new Uint8Array(Buffer.from(row.bytes, "base64")) };
      }, ctx),
      fill: ({ rows, pictures: theirs }, ctx) => self.tx(async (tx) => {
        if ((await rowsIn(tx)).length > 0) return false;
        for (const { bytes, ...each } of theirs) tx.put(pictures, { ...each, bytes: Buffer.from(bytes).toString("base64") });
        for (const row of rows) tx.put(agents, row);
        return true;
      }, ctx),
    };
  });
}
