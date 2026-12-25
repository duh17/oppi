// The saved agents that a schedule's runs may start as. They are the plugin Agents' (`oppi.agents`), held by its public
// registry `launch` alone, by name and at each use: where that plugin isn't there, or is one from before the registry,
// nobody is offered any, and the rest of this plugin goes on as without them.

import { awaitWithContext, type Ctx, type FacetHost, invalid, method, obj, PersonId, type PiRoamPrincipal, plugin, reportError, sleep, WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { People, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type AgentProvider, Chosen, type OfferedAgent, type RunId, ScheduleAgent } from "./contract.ts";
import { messages } from "./messages.ts";
import { schedulePlugin } from "./plugin.ts";
import { oneLine } from "./proposal-text.ts";
import { Refusal } from "./refusals.ts";
import { type Sessions, sessionsOf, within } from "./session.ts";

type Startable = OfferedAgent & { readonly project: WorkspaceId; readonly runsOn: ModelChoice };
type Launching = {
  readonly agents: (asked: { readonly person: PersonId; readonly projects?: readonly WorkspaceId[] }, ctx: Ctx) => Promise<readonly Startable[]>;
  readonly start: (
    asked: { readonly agent: string; readonly project: WorkspaceId; readonly person: PersonId; readonly request: string; readonly about: string; readonly provider: AgentProvider; readonly model?: ModelChoice["model"] | undefined },
    ctx: Ctx,
  ) => Promise<{ readonly session: WorkspaceId } | { readonly refused: string; readonly provider?: AgentProvider }>;
  readonly giveUp: (asked: { readonly request: string }, ctx: Ctx) => Promise<void>;
};
const Launch = plugin("oppi.agents").registry<never, Launching | undefined>("launch", { version: 1 });

/** How long a run waits for the plugin Agents: at Pi Roam's start, or when it is switched on again, it comes a moment after this one. */
const WAIT_MS = 30_000;
const LOOK_MS = 250;
/** How long a run's end waits for the plugin Agents to put away what it had begun. */
const AWAY_MS = 10_000;
/** The longest reason the plugin Agents may give. */
const WORDS_MAX = 500;

/** What the plugin Agents knows a run by. */
const requestOf = (run: RunId) => `oppi.schedule:${run}`;
const same = (one: AgentProvider, other: AgentProvider) => one.id === other.id && one.type === other.type;
/** Names from somebody's files, as every other name that isn't ours. */
const cleaned = ({ name, model, provider, ...rest }: Startable): Startable => ({ ...rest, name: oneLine(name), model: oneLine(model), provider: { ...provider, name: oneLine(provider.name) } });

export function agentsOf({ host, sessions }: { readonly host: () => ServerRuntime["host"]; readonly sessions: Sessions }) {
  const launching = () => host().usableRegistry(Launch)?.value;
  const t = messages.in(undefined);

  /** Those `person` may start now in `projects`, or in every project of theirs. */
  const startable = async (person: PersonId, projects: readonly WorkspaceId[] | undefined, ctx: Ctx): Promise<Startable[]> =>
    ((await launching()?.agents({ person, ...(projects ? { projects } : {}) }, ctx)) ?? []).map(cleaned);

  /** `agent` as `person` may start it in `workspace` now, or in words why its runs don't start: another provider is `now`. */
  const stands = async (agent: ScheduleAgent, person: PersonId, workspace: WorkspaceId, ctx: Ctx): Promise<{ readonly now?: Startable; readonly cant: string }> => {
    if (launching() === undefined) return { cant: t("agentOff", agent.name) };
    const now = (await startable(person, [workspace], ctx)).find(({ id }) => id === agent.id);
    if (now === undefined) return { cant: (await sessions.mayMake(person, workspace, SessionWorkspace.name, ctx)) ? t("agentGone", agent.name) : t("noRight", await sessions.called(person, ctx)) };
    return { now, cant: same(now.provider, agent.provider) ? "" : t("agentElsewhere", now.name, now.provider.name, agent.provider.name) };
  };

  /** `agent` as a schedule keeps it. Refused where it isn't what its person was shown: their yes is for that provider. */
  const chosen = async (agent: Chosen, person: PersonId, workspace: WorkspaceId, ctx: Ctx): Promise<ScheduleAgent> => {
    const now = (await startable(person, [workspace], ctx)).find(({ id }) => id === agent.id);
    if (now === undefined) throw invalid("args", "schedule: that agent can't start there", { message: messages.message("agentNotHere") });
    if (!same(now.provider, agent.provider)) throw invalid("args", "schedule: that agent runs on another provider", { message: messages.message("agentShownOther", now.name, now.provider.name) });
    return { id: now.id, name: now.name, provider: now.provider };
  };

  /** Waits until the plugin Agents is there, or long enough. */
  const there = async (ctx: Ctx): Promise<void> => {
    for (const end = Date.now() + WAIT_MS; launching() === undefined && Date.now() < end; ) await sleep(LOOK_MS, ctx);
  };

  return {
    there,
    startable,
    stands,
    /** What a page offers `person` in `workspace`. */
    offered: async (person: PersonId, workspace: WorkspaceId, ctx: Ctx): Promise<OfferedAgent[]> => (await startable(person, [workspace], ctx)).map(({ id, name, model, provider }) => ({ id, name, model, provider })),
    chosen,
    /**
     * Starts `agent` for a run, on the provider that was decided, and on `model` if one was allowed. The same run gets the
     * same session, so a start that a stop cut off is simply asked for again. A run that ends without one is given up with
     * `giveUp`, also when its start was broken off in the middle.
     */
    start: async (
      { agent, run, person, workspace, about, model }: { readonly agent: ScheduleAgent; readonly run: RunId; readonly person: PersonId; readonly workspace: WorkspaceId; readonly about: string; readonly model: ModelChoice | undefined },
      ctx: Ctx,
    ): Promise<WorkspaceId> => {
      // Allowed for the provider of then, and somebody chose the agent anew since.
      if (model !== undefined && model.provider !== agent.provider.id) throw new Refusal(t("agentAllowedOther", agent.name));
      const starting = launching()?.start({ agent: agent.id, project: workspace, person, request: requestOf(run), about, provider: agent.provider, model: model?.model }, ctx);
      if (starting === undefined) throw new Refusal(t("agentOff", agent.name));
      const answer = await awaitWithContext(starting, ctx).catch((error: unknown) => {
        // Switched off in the middle.
        throw !ctx.abortSignal?.aborted && launching() === undefined ? new Refusal(t("agentOff", agent.name)) : error;
      });
      if ("session" in answer) return answer.session;
      if (answer.provider !== undefined) throw new Refusal(t("agentElsewhere", agent.name, oneLine(answer.provider.name), agent.provider.name));
      const words = oneLine(answer.refused, WORDS_MAX);
      throw new Refusal(words.includes(agent.name) ? words : `${agent.name}: ${words}`);
    },
    /**
     * Has the plugin Agents put away the session it may have made for `run` without its getting here: a stop, or the end of
     * the wait for it, came between. One somebody has written in stays. Where that plugin isn't there yet, it is waited for
     * in the background.
     */
    giveUp: async (run: RunId, ctx: Ctx): Promise<void> => {
      const away = async (own: Ctx) => launching()?.giveUp({ request: requestOf(run) }, own);
      const failed = (error: unknown) => void (ctx.abortSignal?.aborted || reportError("schedule: what Agents had begun for a run", error, ctx));
      if (launching() === undefined) void there(ctx).then(() => away(ctx)).catch(failed);
      else await within(AWAY_MS, away, ctx).catch(failed);
    },
  };
}

/** `chosen` for the making of a schedule, which gets no more than its context. */
export const Agents = schedulePlugin.local("agents", { version: 1, params: {}, members: { chosen: method(obj({ agent: Chosen, person: PersonId, workspace: WorkspaceId }), ScheduleAgent) } });
export function serveAgents(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Agents, (_params, self) => {
    const runtime = self.registry(ServerRuntime);
    const roam = () => runtime.value.host;
    const { chosen } = agentsOf({ host: roam, sessions: sessionsOf({ host: roam, things: self.get(Things, {}), people: self.get(People, {}) }) });
    return { chosen: ({ agent, person, workspace }, ctx) => chosen(agent, person, workspace, ctx as Ctx) };
  });
}
