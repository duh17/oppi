// The plugin in a session's worker: the tool that starts an agent in a session of its own, Roam's own spawn with the
// name of an agent, and the role text, kept where Roam keeps a conversation's instructions, so that it stays without us.

import { agentTool, allow, constant, contribute, defineFacet, deny, described, obj, opt, str, until, Workspace, WorkspaceId, type Context, type Ctx, type Reference, type Static } from "@earendil-works/pi-roam/v1";
import { conversationId, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { chord, configure, defineExtension, WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { againWhen, answered, defineTool, HarnessPlugins, SessionHarness, SessionSettings, thingHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { AgentsKind } from "./contract.ts";
import { Crew, type Mate, Now, Role } from "./crew.ts";
import { agentsPlugin } from "./plugin.ts";
import { refusal } from "./refusal.ts";

type Now = Static<typeof Now>;
const SPAWN = "pi__subagents__tools__spawn";
const START = agentTool(AgentsKind.name, "start");

const crewIn = <T>(context: Context, work: (crew: Reference<typeof Crew>, ctx: Ctx) => Promise<T>): Promise<T> =>
  chord(async (ctx) => {
    const { principal } = ctx;
    if (principal?.kind !== "worker") throw new Error("agents: a session's worker only");
    return work(await ctx.get(Crew, { session: principal.session }), ctx as Ctx);
  }, context);
const listed = (mates: readonly Mate[]) => mates.map(({ name, purpose }) => `${name} (${purpose.replace(/\.$/, "")})`).join("; ");

/** `target` with some of its own replaced. */
const withOwn = (target: any, own: Record<string, unknown>): any =>
  new Proxy(target, { get: (from, key) => (typeof key === "string" && Object.hasOwn(own, key) ? own[key] : typeof from[key] === "function" ? from[key].bind(from) : from[key]) });
/**
 * A tool's `api` whose commits give each conversation they make `role` as its instructions, in the same commit; null: none,
 * where Roam would copy those of the agent that starts it. That Roam's spawn makes its conversation through this `api` is
 * nothing it promises: `test/subagent.test.ts` tells when it no longer does.
 */
const giving = (api: any, role: string | null): any =>
  withOwn(api, {
    commit: (change: (tx: any) => unknown, ...rest: unknown[]) =>
      api.commit((tx: any) => {
        const made = (make: string) => async (...args: unknown[]) => {
          const child = await tx[make](...args);
          await configure(tx, child.id, { instructions: role });
          return child;
        };
        return change(withOwn(tx, { createConversation: made("createConversation"), forkConversation: made("forkConversation") }));
      }, ...rest),
  });

export default defineFacet((host) => {
  contribute(host, agentsPlugin.id("agents"), (own) => {
    const crew = own.get(Crew, { session: own.registry(WorkerRuntime).value.session });
    /** Undefined until our server said it; kept while it is out of reach. */
    const known = own.writable<Now | undefined>(undefined);
    own.on(crew.now, ({ value }) => known.set(value));
    const mates = (when: Mate["whenAgentStarts"]) => known.value?.mates.filter(({ whenAgentStarts }) => whenAgentStarts === when) ?? [];

    own.contribute(HarnessPlugins, [defineExtension({
      name: agentsPlugin.id("spawn"),
      // Called for each request, so it says who may be started then.
      wraps: [{ kind: "tool", tool: SPAWN, wrap: (tool: any) => {
        const some = mates("subagent");
        const { properties } = tool.parameters;
        return {
          ...tool,
          // Neither is in its list of what it needs.
          parameters: some.length === 0 ? tool.parameters : { ...tool.parameters, properties: {
            ...properties,
            agent: described(str({ min: 1 }), `A saved agent by its name, with its own role, model and tools: ${listed(some)}. Name another \`model\` only of its provider or yours, or one the owner allowed for it; leave \`tools\` out`),
            thinking: described(ThinkingLevel, "With `agent`: another thinking level than its own"),
          } },
          execute: async ({ agent, thinking, ...args }: any, api: any, context: Context) => {
            const { agent: ours } = (await until(known, (now) => now !== undefined, context))!;
            // Without a role of ours its instructions are none of our business.
            if (agent === undefined) {
              if (thinking !== undefined) throw refusal("`thinking` goes with `agent`; without one give `model`.");
              return tool.execute(args, ours === null ? api : giving(api, null), context);
            }
            if (args.tools !== undefined) throw refusal(`${agent} has its own tools: leave \`tools\` out. Nothing was started.`);
            if (args.location?.machine !== undefined) throw refusal("With `agent` only the folder may be another: leave `machine` out. Nothing was started.");
            const { role, tools, model } = await crewIn(context, (at, ctx) => at.subagent({ agent, ...(args.model ? { model: args.model } : {}), ...(thinking === undefined ? {} : { thinking }) }, ctx));
            return tool.execute({ ...args, tools, model }, giving(api, role), context);
          },
        };
      } }],
    } as never)]);

    thingHarness(own, AgentsKind, (things) => {
      const some = mates("session");
      const again = againWhen([known], (now) => JSON.stringify(now?.mates));
      const ready = async (ctx: Context) => void (await until(known, (now) => now !== undefined, ctx));
      // Where it isn't offered, and for whoever may start nobody, nothing of it is in the prompt.
      if (some.length === 0 || things.length === 0) return { ready, again };
      return {
        ready, again,
        description: "The owner's saved agents: start one in a session of its own.",
        tools: [defineTool({
          name: START,
          description:
            `Starts a saved agent in a new session of a project, with its own role, model and tools: ${listed(some)}. ` +
            `\`project\` from ${agentTool(Workspace.name, "workspaces")}({ kind: "pi__coding__project" }); it needs your Editor there.`,
          scope: "main",
          parameters: obj({
            agent: described(str({ min: 1 }), "Its name"),
            project: WorkspaceId,
            title: described(str({ min: 1, max: 100 }), "A few words that name the session after the agent's name"),
            task: described(str({ min: 1, max: 1_000_000 }), "Its first message, with everything it needs to know"),
            request: opt(described(str({ min: 1, max: 100 }), "The same again gives the same session: for a call you may have to repeat")),
          }),
          structuredOutputSchema: obj({ session: str() }),
          execute: async ({ request, ...asked }, api, context) => answered(await crewIn(context, (at, ctx) => at.start({ ...asked, request: request ?? `call:${api.taskId}` }, ctx))),
        })],
      } as never;
    });
  });

  host.serve(Role, (_params, _principal, _admitted, own) => {
    const harness = own.registry(SessionHarness);
    const settings = own.registry(SessionSettings);
    return {
      give: async ({ text }, ctx) => {
        const open = await until(harness, (now) => now !== undefined, ctx);
        const known = await until(settings, (now) => now !== undefined && now !== null, ctx);
        if (!known?.known) throw new Error("agents: this session has ended");
        await open!.durable.commit((tx) => configure(tx, conversationId(known.main), { instructions: text }), ctx);
        return null;
      },
    };
  }, { admit: (_params, principal) => constant(principal.kind === "server" ? allow({}) : deny("agents: the server only")) });
});
