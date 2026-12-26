// The Oppi app's Agents screens, fed with these agents in the app's own protocol (`server/src/routes/agents.ts` of the Oppi
// repository, and `ReadOnlyAgentsCapability` and `AgentEditorCapability` in its `capabilities.ts`). Given to the Oppi plugin
// by name: where it isn't installed, Pi Roam ignores this. A change goes through `edit.ts`, as the page's does.

import { checkValue, type Ctx, contribute, type FacetHost, type PiRoamPrincipal, PI_WORKSPACE, plugin, reportError, sleep, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { type ModelChoice, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { type Agent, Change, PICTURE_MAX, type Saving } from "./contract.ts";
import { editing } from "./edit.ts";
import { agentFor, listFor, seenBy } from "./list.ts";
import { messages } from "./messages.ts";
import { inRoam, modelsAt, type Offered } from "./places.ts";
import { agentsPlugin } from "./plugin.ts";
import { AWAY, NOT_OFFERED, refusal, wordsOf } from "./refusal.ts";
import { everyOf, Saved, type SavedAgent, type SavedAgents, type Thinking } from "./saved.ts";
import { Starter } from "./start.ts";
import { Store } from "./store.ts";

type Json = Readonly<Record<string, any>>;
/** The Oppi plugin's check of where a session's first words would go; one from before it has none. */
type RequireAllowed = (sharing: unknown, to: { readonly place: string; readonly model: Pick<ModelChoice, "provider" | "model"> }) => Promise<void>;
type PhoneRequest = { readonly params: Readonly<Record<string, string>>; readonly query: URLSearchParams; readonly json: () => Promise<unknown>; readonly bytes: (max: number) => Promise<Uint8Array>; readonly requireAllowed?: RequireAllowed };
type Route = (request: PhoneRequest, ctx: Ctx) => Promise<Json | undefined>;
const oppi = plugin("oppi.mobile");
type RoutesOf = { readonly feature?: string; readonly routes: Readonly<Record<string, Route>> };
const PhoneRoutes = oppi.registry<RoutesOf, unknown>("routes", { version: 1 });
type Icon = { readonly kind: "image"; readonly assetId: string };
/** `SavedAgents` of its `phone/agents.ts`. */
type PhoneAgentsOf = {
  readonly sessions: (sessions: readonly string[], ctx: Ctx) => Promise<Readonly<Record<string, { readonly agent: string; readonly icon?: Icon }>>>;
  readonly picture: (picture: string, ctx: Ctx) => Promise<Uint8Array | undefined>;
};
const PhoneAgents = oppi.registry<PhoneAgentsOf, unknown>("agents", { version: 1 });

/** How often it is seen whether the Oppi plugin there still takes agents. */
const LOOK_MS = 5_000;

/** What the check refused with, as its `cause`: it goes back as it came, for the app to ask its person by. */
class CheckRefused extends Error {}
/** Somebody else changed it first: the Oppi plugin tells the app by the `code`. */
class Newer extends Error {
  readonly code = "AGENT_VERSION_CONFLICT";
}
/** The app shows what a route throws word for word: only what was written for a person leaves here. */
const worded = (route: Route): Route => async (request, ctx) => {
  try {
    return await route(request, ctx);
  } catch (error) {
    if (error instanceof CheckRefused) throw error.cause;
    if (error instanceof Newer) throw error;
    const words = wordsOf(error);
    // Once the phone has given up, what breaks off here is no fault.
    if (words === undefined && !ctx.abortSignal?.aborted) reportError("agents: a route of the phone", error, ctx);
    throw new Error(words ?? "Something went wrong in Pi Roam. Try again.");
  }
};

const t = messages.in(undefined);
/** The app names a picture by its bytes, and keeps it under that name. */
const iconOf = ({ picture }: Pick<Agent, "picture">): { readonly icon?: Icon } => (picture === null ? {} : { icon: { kind: "image", assetId: `ia_${picture}` } });
const list = (each: readonly string[]) => each.filter(Boolean).join(" · ");

/** What an agent's page says of it, in order, as Pi Roam's own page does (`Facts` in `agent-view.tsx`). */
function factsOf(agent: Agent, agents: readonly Agent[]): Json[] {
  const { worksIn, tools, limits, mayStart, model, thinking, chatStyle } = agent;
  const others = mayStart.map(({ id, name }) => ({ id, name, ...iconOf(agents.find((each) => each.id === id) ?? { picture: null }) }));
  return [
    ...(worksIn === "" ? [] : [{ title: t("worksIn"), text: worksIn }]),
    ...(tools.length === 0 ? [] : [{ title: t("canDo"), text: list(tools), ...(limits === null ? {} : { note: limits }) }]),
    ...(others.length === 0 ? [] : [{ title: t("canStart"), agents: others }]),
    ...(model === "" ? [] : [{ title: t("model"), text: list([model, thinking]) }]),
    { title: t("chatStyle"), text: t(chatStyle ?? "asSettings") },
  ];
}

export function servePhone(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, agentsPlugin.id("phone"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const saved = own.registry(Saved);
    const starter = own.registry(Starter);
    const store = own.get(Store, {});
    const roam = () => runtime.value.host;
    const personOf = ({ principal }: Ctx) => principal as Extract<PiRoamPrincipal, { kind: "person" }>;
    const read = async (ctx: Ctx) => {
      if (saved.value === undefined) throw refusal(AWAY);
      return saved.value.read(ctx);
    };
    const modelsIn = (project: WorkspaceId, ctx: Ctx): Promise<Offered[]> => inRoam(roam(), (root) => modelsAt(project, "new", root), ctx);

    /** The agents as the person may see them, each with its model by the name the app's own list of models has for it. */
    const agentsNow = async (ctx: Ctx) => {
      const files = await read(ctx);
      const [{ agents, mayMake }, models] = await Promise.all([listFor(roam(), files, personOf(ctx), ctx), modelsIn(PI_WORKSPACE, ctx)]);
      const savedOf = (agent: Agent) => files.agents.find(({ id }) => id === agent.id)!;
      const summary = (agent: Agent) => {
        const { model, changedAt } = savedOf(agent);
        return {
          id: agent.id, name: agent.name, ...iconOf(agent), status: "active",
          ...(agent.purpose === "" ? {} : { description: agent.purpose }),
          ...(agent.chatStyle === null ? {} : { chatStyle: agent.chatStyle }),
          ...(model.id === "" ? {} : { sessionDefaults: { model: models.find(({ id }) => id === model.id)?.shown ?? model.id, thinkingLevel: model.thinking } }),
          launchConstraints: { allowedWorkspaceIds: agent.projects.map(({ workspace }) => workspace) },
          ...(agent.cant === null ? {} : { cant: t("cant", agent.cant) }),
          ...(agent.mayEdit ? { mayEdit: true } : {}), ...(agent.mayPutAway ? { mayPutAway: true } : {}),
          version: agent.version, createdAt: 0, updatedAt: changedAt,
        };
      };
      return { agents, mayMake, summary, savedOf, models };
    };
    const pageOf = async (id: string | undefined, ctx: Ctx) => {
      const { agents, summary, savedOf } = await agentsNow(ctx);
      const agent = agents.find((each) => each.id === id);
      if (agent === undefined) return undefined;
      const { id: _id, status: _status, version: _version, createdAt: _made, updatedAt: _changed, cant: _cant, mayEdit: _edit, mayPutAway: _away, launchConstraints, ...definition } = summary(agent);
      const { starts, allowed, worksIn, mayStart, whenAgentStarts } = savedOf(agent);
      return {
        agent: {
          ...summary(agent),
          definition: {
            ...definition,
            ...(agent.instructions === null ? {} : { instructions: { mode: "append", text: agent.instructions } }),
            // What the editor begins with, for who may use it; anybody else is told where they may start it.
            ...(agent.mayEdit ? { capabilities: starts ? {} : { tools: [...allowed] }, ...(worksIn === "everywhere" ? {} : { launchConstraints: { allowedWorkspaceIds: [...worksIn] } }), mayStart: [...mayStart], startedAs: whenAgentStarts } : { launchConstraints }),
          },
          facts: [...factsOf(agent, agents), ...(agent.changed === null ? [] : [{ title: t("changedBy"), text: agent.changed.by }])],
        },
      };
    };

    const edit = editing(roam);
    const UNKNOWN = "The app asked for something this plugin doesn't know. Update both, then try again. Nothing was saved.";
    /** What `body` changes, in the words of `edit.ts`; `was`: the model it has, which may not be offered now. */
    const changeOf = async (body: Json, was: string | undefined, ctx: Ctx): Promise<Change> => {
      const { name, description, instructions, sessionDefaults = {}, capabilities = {}, launchConstraints, chatStyle, mayStart, startedAs } = body;
      const asked = sessionDefaults.model;
      const model = asked === undefined ? undefined : ((await modelsIn(PI_WORKSPACE, ctx)).find(({ shown }) => shown === asked)?.id ?? (asked === was ? was : null));
      if (model === null) throw refusal(`The model ${asked} isn't offered here. Choose another. Nothing was saved.`);
      const change = {
        name, purpose: description === null ? "" : description, role: instructions === null ? "" : instructions?.text, model, thinking: sessionDefaults.thinkingLevel, tools: capabilities.tools,
        projects: launchConstraints === null ? null : launchConstraints?.allowedWorkspaceIds, chatStyle, mayStart, whenAgentStarts: startedAs,
      };
      const given = Object.fromEntries(Object.entries(change).filter(([, value]) => value !== undefined));
      if (checkValue(Change, given) !== undefined) throw refusal(UNKNOWN);
      return given as Change;
    };
    const answered = ({ newer, agent }: Saving, ctx: Ctx) => {
      if (newer !== null) throw new Newer(`${newer.by} changed this agent after you opened it. Nothing was saved.`);
      return pageOf(agent, ctx);
    };

    const routes: Record<string, Route> = {
      "GET /agents": async (_request, ctx) => {
        const { agents, summary, mayMake } = await agentsNow(ctx);
        return { agents: agents.map(summary), ...(mayMake ? { mayMake } : {}) };
      },
      "GET /agents/:id": ({ params }, ctx) => pageOf(params.id, ctx),
      "GET /agents/options": async (_request, ctx) => ({ tools: (await edit.options(personOf(ctx), ctx)).tools }),
      "POST /agents": async ({ query, json }, ctx) => {
        const { idempotencyKey, ...body } = ((await json()) ?? {}) as Json;
        if (typeof idempotencyKey !== "string" || idempotencyKey === "" || idempotencyKey.length > 200) throw refusal(UNKNOWN);
        return answered(await edit.make(personOf(ctx), idempotencyKey, await changeOf(body, undefined, ctx), query.get("anyway") === "true", ctx), ctx);
      },
      "PATCH /agents/:id": async ({ params, query, json }, ctx) => {
        const [id, expected] = [params.id ?? "", query.get("expectedVersion")];
        const was = (await read(ctx)).agents.find((each) => each.id === id)?.model.id;
        return answered(await edit.change(personOf(ctx), id, expected === null ? undefined : Number(expected), await changeOf(((await json()) ?? {}) as Json, was, ctx), ctx), ctx);
      },
      "DELETE /agents/:id": async ({ params }, ctx) => {
        const page = await pageOf(params.id, ctx);
        if (page === undefined) return undefined;
        await edit.putAway(personOf(ctx), page.agent.id, true, ctx);
        return { agent: { ...page.agent, status: "archived" } };
      },
      "PUT /agents/:id/icon": async ({ params, bytes }, ctx) => {
        await edit.setPicture(personOf(ctx), params.id ?? "", await bytes(PICTURE_MAX), ctx);
        return { icon: (await pageOf(params.id, ctx))?.agent.icon ?? { kind: "default" } };
      },
      "DELETE /agents/:id/icon": async ({ params }, ctx) => (await edit.setPicture(personOf(ctx), params.id ?? "", null, ctx), { icon: { kind: "default" } }),
      "POST /agents/:id/sessions": async ({ params, json, requireAllowed }, ctx) => {
        const { target, overrides, prompt, about, idempotencyKey, sharing } = ((await json()) ?? {}) as Json;
        const [project, request, thinking] = [target?.workspaceId as WorkspaceId, idempotencyKey, overrides?.thinkingLevel];
        if (typeof project !== "string" || typeof request !== "string" || request === "" || request.length > 100 || (thinking !== undefined && checkValue(ThinkingLevel, thinking) !== undefined)) throw refusal("The app asked for something this plugin doesn't know. Update both, then try again. Nothing was started.");
        if (prompt !== undefined && prompt !== null) throw refusal("Pi Roam takes an agent's first message in its chat. Update the app, then try again. Nothing was started.");
        if (requireAllowed === undefined) throw refusal("Update the Oppi plugin in Pi Roam: this one can't check where your words would go. Nothing was started.");
        const { agents, summary } = await agentsNow(ctx);
        const agent = agents.find(({ id }) => id === params.id);
        const file = await agentFor(roam(), await read(ctx), params.id ?? "", personOf(ctx), ctx);
        if (agent === undefined || file === undefined) throw refusal(NOT_OFFERED);
        // Its models are told only to somebody who may start sessions there.
        if (!agent.projects.some(({ workspace }) => workspace === project)) throw refusal(agent.cant === null ? `${agent.name} can't start in that project. Nothing was started.` : t("cant", agent.cant));
        if (starter.value === undefined) throw refusal(AWAY);
        const { sessionDefaults } = summary(agent);
        const asked = typeof overrides?.model === "string" && overrides.model !== "" && overrides.model !== sessionDefaults?.model ? overrides.model : undefined;
        const model = asked === undefined ? undefined : (await modelsIn(project, ctx)).find(({ shown }) => shown === asked);
        if (asked !== undefined && model === undefined) throw refusal(`The model ${asked} isn't offered there. Choose another. Nothing was started.`);
        const { session } = await starter.value.start(file, {
          project, request, about: typeof about === "string" ? about.slice(0, 2_000) : "", task: "",
          ...(model ? { model: { provider: model.provider, model: model.model } } : {}), ...(thinking ? { thinking: thinking as Thinking } : {}),
          mayGoTo: ({ provider, model: name }) => requireAllowed(sharing, { place: project, model: { provider, model: name } }).catch((cause: unknown) => {
            throw new CheckRefused("", { cause });
          }),
        }, personOf(ctx), ctx);
        const row = await store.of({ session }, ctx);
        const now = Date.now();
        return {
          receipt: { accepted: true, agentId: agent.id, sessionId: session, idempotencyKey: request, promptDispatch: "none" },
          session: {
            id: session, workspaceId: project, name: row?.name ?? agent.name, status: "ready", createdAt: row?.at ?? now, lastActivity: now, messageCount: 0,
            tokens: { input: 0, output: 0 }, cost: 0, runtime: "oppi", engine: "durable",
            model: asked ?? sessionDefaults?.model, thinkingLevel: thinking ?? sessionDefaults?.thinkingLevel,
            agentId: agent.id, ...(agent.picture === null ? {} : { agentIcon: iconOf(agent).icon! }),
          },
        };
      },
    };
    const all: RoutesOf = { feature: "agents", routes: Object.fromEntries(Object.entries(routes).map(([name, route]) => [name, worded(route)])) };
    const none: RoutesOf = { routes: {} };
    // An Oppi plugin from before it took agents would give this list to the app's schedule editor, where nothing can run them.
    const given = own.writable(none);
    own.contribute(PhoneRoutes, given);
    own.onLive(async (ctx) => {
      while (!ctx.abortSignal?.aborted) {
        const now = await roam().registry(PhoneAgents, ctx, { readyTimeout: LOOK_MS }).then(() => all, () => none);
        if (now !== given.value) given.set(now);
        if (now === all) await sleep(LOOK_MS, ctx);
      }
    });

    /** Those of `agents` the person may see. */
    const seenOf = async (agents: readonly SavedAgent[], ctx: Ctx) => (agents.length === 0 ? [] : (await seenBy(roam(), agents, personOf(ctx), ctx)).seen);
    const inLists = (now: SavedAgents | undefined): PhoneAgentsOf => ({
      sessions: async (sessions, ctx) => {
        const rows = await store.among({ sessions: [...sessions] }, ctx);
        const working = new Set(rows.map(({ agent }) => agent));
        const seen = new Map((await seenOf((now?.last === undefined ? [] : everyOf(now.last)).filter(({ id }) => working.has(id)), ctx)).map((agent) => [agent.id, agent]));
        return Object.fromEntries(rows.flatMap(({ session, agent }) => (seen.has(agent) ? [[session, { agent, ...iconOf(seen.get(agent)!) }]] : [])));
      },
      picture: async (picture, ctx) => {
        const [agent] = await seenOf((now?.last === undefined ? [] : everyOf(now.last)).filter((each) => each.picture !== null && `ia_${each.picture}` === picture), ctx);
        return (await now?.picture(agent, ctx))?.bytes;
      },
    });
    // Another one with each change of the files: the Oppi plugin then asks again for the rows it shows.
    const agents = own.writable(inLists(saved.value));
    own.on(saved, ({ value }) => agents.set(inLists(value)));
    own.contribute(PhoneAgents, agents);
  });
}
