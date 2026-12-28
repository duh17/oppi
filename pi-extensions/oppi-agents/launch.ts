// How other plugins start a person's saved agents: the registry `oppi.agents.launch`, whose one provider is this plugin.
// It is public and described in docs/reference.md ("For other plugins"), so a change of its shape is a new version of it.

import { contribute, type Ctx, type FacetHost, type PersonId, type PiRoamPrincipal, type RegistryTable, type SessionId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { People, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { agentFor, startableFor } from "./list.ts";
import type { Offered } from "./places.ts";
import { agentsPlugin } from "./plugin.ts";
import { isRefusal, NOT_OFFERED, refusal, wordsOf } from "./refusal.ts";
import { Saved, type SavedAgents } from "./saved.ts";
import { Starter, type Starting } from "./start.ts";

/** A provider as an agent runs on it. `type`: what stands before the slash in the agent's model. */
export type Provider = { readonly id: ModelChoice["provider"]; readonly type: string; readonly name: string };
/** An agent a person may start in `project` now. */
export type Startable = {
  readonly project: WorkspaceId;
  readonly id: string;
  readonly name: string;
  /** As it is saved: "anthropic/claude-…". */
  readonly model: string;
  readonly provider: Provider;
  /** What it would run on there. */
  readonly runsOn: ModelChoice;
};
export type LaunchAsked = {
  readonly agent: string;
  readonly project: WorkspaceId;
  readonly person: PersonId;
  /** The same again, with all of this but `about` as it was, gives the same session. */
  readonly request: string;
  /** Names the session after the agent's name; "": nothing. */
  readonly about: string;
  readonly provider: Pick<Provider, "id" | "type">;
  readonly model?: ModelChoice["model"] | undefined;
};
/** `provider`: the one it runs on now, where that is why it was refused. */
export type Launched = { readonly session: SessionId } | { readonly refused: string; readonly provider?: Provider };
export type Launching = {
  readonly agents: (asked: { readonly person: PersonId; readonly projects?: readonly WorkspaceId[] | undefined }, ctx: Ctx) => Promise<readonly Startable[]>;
  readonly start: (asked: LaunchAsked, ctx: Ctx) => Promise<Launched>;
  /** Puts away the session of `request`, unless somebody has written in it. */
  readonly giveUp: (asked: { readonly request: string }, ctx: Ctx) => Promise<void>;
};
export const Launch = agentsPlugin.registry<Launching | undefined, Launching | undefined>("launch", { version: 1 });

const providerOf = ({ id, provider, from }: Offered): Provider => ({ id: provider, type: id.slice(0, id.indexOf("/")), name: from });
/** The agent runs on another provider than the caller allows; nothing was made. */
class OtherProvider extends Error {
  readonly provider: Provider;
  constructor(name: string, provider: Provider) {
    super(`${name} now runs on ${provider.name}, which isn't the provider it was to run on. Nothing was started.`);
    this.provider = provider;
  }
}

export function serveLaunch(host: FacetHost<PiRoamPrincipal>): void {
  const US = agentsPlugin.id("launching");
  // Ours alone: what another plugin puts there is nobody's.
  host.serve(Launch, { compose: (table: RegistryTable<Launching | undefined>) => table.find(({ type }) => type === US)?.value });
  contribute(host, US, (own) => {
    const runtime = own.registry(ServerRuntime);
    const saved = own.registry(Saved);
    const starter = own.registry(Starter);
    const people = own.get(People, {});
    /** The person as Roam knows them now; undefined: they are gone. */
    const principalOf = async (person: PersonId, ctx: Ctx): Promise<PiRoamPrincipal | undefined> => {
      const named = await people.named({ person }, ctx);
      return named === null ? undefined : ({ kind: "person", person, name: named.name } as PiRoamPrincipal);
    };
    const launchingWith = (files: SavedAgents, starting: Starting): Launching => ({
      agents: async ({ person, projects }, ctx) => {
        const by = await principalOf(person, ctx);
        if (by === undefined) return [];
        const found = await startableFor(runtime.value.host, await files.read(ctx), projects, by, ctx);
        return found.map(([project, { id, name, model }, on]) => ({ project, id, name, model: model.id, provider: providerOf(on), runsOn: { provider: on.provider, model: on.model, thinking: model.thinking } }));
      },
      start: async ({ agent, person, project, request, about, provider, model }, ctx) => {
        const by = await principalOf(person, ctx);
        if (by === undefined) return { refused: "Whoever it was to be started for is no longer on this Pi. Nothing was started." };
        const found = await agentFor(runtime.value.host, await files.read(ctx), agent, by, ctx);
        if (found === undefined) return { refused: NOT_OFFERED };
        const { name } = found;
        const mayGoTo = async (on: Offered) => {
          const runsOn = providerOf(on);
          if (runsOn.id !== provider.id || runsOn.type !== provider.type) throw new OtherProvider(name, runsOn);
          if (model !== undefined && on.model !== model) throw refusal(`${name} now runs on ${on.id}, which isn't the model it was to run on. Nothing was started.`);
        };
        try {
          return await starting.start(found, { project, request, about, task: "", mayGoTo, launch: [person, provider.id, provider.type, model ?? ""] }, by, ctx);
        } catch (error) {
          if (error instanceof OtherProvider) return { refused: error.message, provider: error.provider };
          if (!isRefusal(error)) throw error;
          return { refused: wordsOf(error)! };
        }
      },
      giveUp: ({ request }, ctx) => starting.giveUp(request, ctx),
    });
    // Only once both are there: before that whoever looks finds nothing yet, and can wait, instead of being refused.
    const launching = own.writable<Launching | undefined>(undefined);
    own.contribute(Launch, launching);
    const look = () => launching.set(saved.value && starter.value && launchingWith(saved.value, starter.value));
    own.on(saved, look);
    own.on(starter, look);
  });
}
