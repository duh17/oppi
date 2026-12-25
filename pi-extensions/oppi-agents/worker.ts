// The plugin in a session's worker: the tool that starts an agent in a session of its own, Roam's own spawn with the
// name of an agent, and the role text, kept where Roam keeps a conversation's instructions, so that it stays without us.

import { agentTool, allow, AssistantEntry, constant, contribute, defineFacet, deny, described, obj, opt, reportError, str, until, Workspace, WorkspaceId, type Context, type Ctx, type JsonObject, type Reference, type Static } from "@earendil-works/pi-roam/v1";
import { conversationId, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { chord, CompactionEntry, configure, defineExtension, GenerationTask, hook, InboxDoc, LiveDoc, ResetEntry, WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { againWhen, answered, defineTool, HarnessPlugins, SessionHarness, SessionSettings, thingHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { AgentsKind } from "./contract.ts";
import { Crew, type Mate, Now, Role } from "./crew.ts";
import { agentsPlugin } from "./plugin.ts";
import { refusal } from "./refusal.ts";

type Now = Static<typeof Now>;
/** Roam's task that carries a subagent's report to its main agent, and how it stands while that is under way. */
const SUBAGENT_REPORT = "pi.subagents.reporter";
const UNDER_WAY = ["running", "waiting", "sleeping", "completing"] as const;
/** So many of the newest entries are read of each conversation. */
const RECENT = 100;
const SPAWN = "pi__subagents__tools__spawn";
/** Roam's tool with which an agent archives its own session. Roam does so once the run has ended with an answer. */
const ARCHIVE = "pi__sessions__session__archive";
const START = agentTool(AgentsKind.name, "start");

const crewIn = <T>(context: Context, work: (crew: Reference<typeof Crew>, ctx: Ctx) => Promise<T>): Promise<T> =>
  chord(async (ctx) => {
    const { principal } = ctx;
    if (principal?.kind !== "worker") throw new Error("agents: a session's worker only");
    return work(await ctx.get(Crew, { session: principal.session }), ctx as Ctx);
  }, context);
const listed = (mates: readonly Mate[]) => mates.map(({ name, purpose }) => `${name} (${purpose.replace(/\.$/, "")})`).join("; ");

/** What a subagent is called, "Reviewer: footer", so that every list and report of Roam's says whose work it is; "reviewer-footer" is that too. */
const nameWith = (agent: string, name: string) => {
  const rest = name.slice(agent.length);
  const own = name.toLowerCase().startsWith(agent.toLowerCase()) && /^($|[\s:._-])/.test(rest) ? rest.replace(/^[\s:._-]+/, "") : name;
  return own === "" ? agent : `${agent}: ${own}`;
};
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

    /** The run after which the session is archived, by its first entry. */
    let leaving: number | undefined;
    own.contribute(HarnessPlugins, [defineExtension({
      name: agentsPlugin.id("leaving"),
      wraps: [{ kind: "tool", tool: ARCHIVE, wrap: (tool: any) => ({
        ...tool,
        execute: async (args: unknown, api: any, context: Context) => {
          const answer = await tool.execute(args, api, context);
          leaving = (await api.snapshot(LiveDoc, api.conversationId, context))?.run?.first;
          return answer;
        },
      }) }],
      hooks: [hook(GenerationTask, {
        // Roam archives after this has returned, and then nobody can read its answer any more.
        afterRun: async ({ first }, _api, context) => {
          if (first === leaving) await crewIn(context, (at, ctx) => at.leaving({}, ctx)).catch((error: unknown) => reportError("agents: the end of a session that is put away", error, context));
          return undefined;
        },
      })],
    } as never), defineExtension({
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
            agent: described(str({ min: 1 }), `A saved agent by its name, with its own role, model and tools: ${listed(some)}. Name another \`model\` only of its provider or yours, or one the owner allowed for it; leave \`tools\` out. Its name becomes “${some[0]!.name}: footer” for \`name\` “footer”: use the one in the answer`),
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
            return tool.execute({ ...args, name: nameWith(agent, args.name), tools, model }, giving(api, role), context);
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
            "Its last answer, or why it failed, comes to you by itself once: go on, or end your turn, and never poll for it. " +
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
          // Kept with the call, for its card: a script that has ended keeps no answers of its calls.
          subject: (_args, outcome): JsonObject => {
            const { session } = (outcome?.details ?? {}) as { session?: string };
            return session === undefined ? {} : { session };
          },
          execute: async ({ request, ...asked }, api, context) => {
            const started = await crewIn(context, (at, ctx) => at.start({ ...asked, request: request ?? `call:${api.taskId}` }, ctx));
            return { ...answered(started), details: { session: started.session } };
          },
        })],
      } as never;
    });
  });

  host.serve(Role, (_params, _principal, _admitted, own) => {
    const harness = own.registry(SessionHarness);
    const settings = own.registry(SessionSettings);
    /** The session's harness and its conversations: the main one, and the subagents'. */
    const opened = async (ctx: Context) => {
      const open = await until(harness, (now) => now !== undefined, ctx);
      const known = await until(settings, (now) => now !== undefined && now !== null, ctx);
      if (!known?.known) throw new Error("agents: this session has ended");
      return { durable: open!.durable, known, main: conversationId(known.main) };
    };
    return {
      give: async ({ text }, ctx) => {
        const { durable, main } = await opened(ctx);
        await durable.commit((tx) => configure(tx, main, { instructions: text }), ctx);
        return null;
      },
      look: async (_args, ctx) => {
        const { durable, known, main } = await opened(ctx);
        const all = [main, ...[...known.conversations].flatMap(([key, each]) => (each.name === undefined ? [] : [conversationId(key)]))];
        return durable.commit(async (tx) => {
          const told: string[] = [];
          let rests = true;
          for (const conversation of all) {
            if ((await tx.doc(LiveDoc, conversation)).run !== undefined || (await tx.doc(InboxDoc, conversation)).items.some(({ mode }) => mode !== "write")) rests = false;
            for (const { data } of (await tx.scanEntries({ conversationId: conversation, order: "descending" }, RECENT)).items) {
              const { request, status } = (data ?? {}) as { request?: unknown; status?: unknown };
              if (typeof request === "string" && status !== undefined) told.push(request);
            }
          }
          for (const status of UNDER_WAY) if ((await tx.scanTasks({ kind: SUBAGENT_REPORT, status }, 1)).items.length > 0) rests = false;
          const { runFailure } = await tx.doc(LiveDoc, main);
          const newest = (await tx.scanEntries({ conversationId: main, order: "descending" }, RECENT)).items.find((entry) => (entry.model ?? []).length > 0 && !CompactionEntry.is(entry) && !ResetEntry.is(entry));
          const said = newest !== undefined && AssistantEntry.is(newest) ? newest.model?.[0] : undefined;
          return {
            // A message nobody has answered yet, without a failure: its run is about to begin.
            rests: rests && (runFailure !== undefined || said !== undefined),
            mark: newest?.id ?? 0,
            failure: runFailure === undefined ? null : { reason: String(runFailure.reason), detail: typeof runFailure.detail === "string" ? runFailure.detail : "" },
            answer: said?.role === "assistant" ? said.content.map((part) => (part.type === "text" ? part.text : "")).join("") : "",
            told,
          };
        }, ctx);
      },
    };
  }, { admit: (_params, principal) => constant(principal.kind === "server" ? allow({}) : deny("agents: the server only")) });
});
