// The saved agents as the rest of the server reads them. A start asks for them anew; `last` is for those who wait for a
// change: an open page, and a session that is told whom it may start.

import { createHash } from "node:crypto";
import { checkValue, contribute, type Ctx, type FacetHost, type PersonId, type PiRoamPrincipal, type RegistryTable, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { type ModelChoice, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { type AgentRow, AgentStore } from "./agents-store.ts";
import type { Agent, Picture } from "./contract.ts";
import { agentsPlugin } from "./plugin.ts";
import { takenOver } from "./take-over.ts";

export type Thinking = ModelChoice["thinking"];
export type SavedAgent = Pick<Agent, "id" | "name" | "purpose" | "whenAgentStarts" | "picture" | "chatStyle"> & {
  readonly person: PersonId;
  readonly role: string;
  /** `provider/model`, and with what thinking level. */
  readonly model: { readonly id: string; readonly thinking: Thinking };
  /** Its tools by Roam's names; empty when it `starts` others. */
  readonly allowed: readonly string[];
  /** It has every tool of its project: Roam takes those that start others from every agent with a list. */
  readonly starts: boolean;
  readonly worksIn: "everywhere" | readonly WorkspaceId[];
  readonly mayStart: readonly string[];
  readonly otherModels: readonly string[];
  /** A person keeps one session with it, named after it alone. */
  readonly lasting: boolean;
  readonly version: number;
  readonly changedBy: PersonId;
  readonly changedAt: number;
};
/** `away`: those put away, whose sessions may still be at work. */
export type Read = { readonly agents: readonly SavedAgent[]; readonly away: readonly SavedAgent[]; readonly revision: string };

/** One at work still shows whose it is. */
export const everyOf = ({ agents, away }: Pick<Read, "agents" | "away">): readonly SavedAgent[] => [...agents, ...away];

/** What a later version may have written and this one doesn't know reads as not set. */
export const savedOf = (row: AgentRow): SavedAgent => ({
  id: row.agent, person: row.person, name: row.name, purpose: row.purpose, role: row.role, picture: row.picture || null,
  model: { id: row.model, thinking: checkValue(ThinkingLevel, row.thinking) === undefined ? (row.thinking as Thinking) : "medium" },
  allowed: row.tools ?? [], starts: row.tools === null, worksIn: row.projects === null ? "everywhere" : (row.projects as WorkspaceId[]),
  mayStart: row.tools === null ? row.mayStart : [], otherModels: row.otherModels, lasting: row.lasting,
  whenAgentStarts: row.whenAgentStarts === "subagent" ? "subagent" : "session", chatStyle: row.chatStyle === "chat" || row.chatStyle === "full" ? row.chatStyle : null,
  version: row.version, changedBy: row.changedBy, changedAt: row.changedAt,
});
const readOf = (rows: readonly AgentRow[]): Read => ({
  agents: rows.filter(({ away }) => !away).map(savedOf), away: rows.filter(({ away }) => away).map(savedOf),
  revision: createHash("sha256").update(JSON.stringify(rows.map(({ agent, version }) => [agent, version]))).digest("base64url"),
});

export type SavedAgents = {
  /** Undefined until they were read once. */
  readonly last: Read | undefined;
  readonly read: (ctx: Ctx) => Promise<Read>;
  readonly picture: (agent: Pick<SavedAgent, "picture"> | undefined, ctx: Ctx) => Promise<Picture | undefined>;
};
export const Saved = agentsPlugin.registry<SavedAgents, SavedAgents | undefined>("saved", { version: 1 });

export function serveSaved(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Saved, { compose: (table: RegistryTable<SavedAgents>) => table[0]?.value });
  contribute(host, agentsPlugin.id("saved-agents"), (own) => {
    const store = own.get(AgentStore, {});
    const read = async (ctx: Ctx) => {
      await takenOver(ctx);
      return readOf(await store.all({}, ctx));
    };
    const picture = async (agent: Pick<SavedAgent, "picture"> | undefined, ctx: Ctx) => (agent?.picture ? ((await store.picture({ picture: agent.picture }, ctx)) ?? undefined) : undefined);
    const saved = own.writable<SavedAgents>({ last: undefined, read, picture });
    own.on(store.agents, ({ value }) => saved.set({ last: readOf(value), read, picture }));
    own.onLive(async () => saved.set({ last: readOf(store.agents.value), read, picture }));
    own.contribute(Saved, saved);
  });
}
