// Routes another plugin gives the phone, so the app's own screens show its things (`docs/plugins.md`, "Give the app's screens
// your plugin's data"). They are asked only where this plugin has no route, as the person whose phone it is.

import { type ComposeContext, type Ctx, type Host, type PiRoamPrincipal, type RegistryTable, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { type HttpRequest, isJsonValue } from "@earendil-works/pi-roam/v1/server";
import { oppiMobile } from "../plugin.ts";
import { type AsServer, type ModelChoice } from "./session.ts";
import { requireStartAllowed, sharingOf } from "./sharing.ts";

/** What a handler learns of a request: never its headers, which carry the phone's access. */
export type PhoneRequest = {
  readonly method: string;
  readonly path: string;
  readonly params: Readonly<Record<string, string>>;
  readonly query: URLSearchParams;
  readonly json: () => Promise<unknown>;
  /** The body as it came, such as a picture; refused past `max` bytes, and past `BODY_MAX` whatever that says. */
  readonly bytes: (max: number) => Promise<Uint8Array>;
  /**
   * For a request that has a new session in `place` send its person's words to `model`: refuses it unless `sharing`, as the
   * app put it in the body, allows the provider and the address of now. Let what it throws through as it is: by that the
   * app asks its person, and sends the same request again. Without `sharing`, from an app before 1.3.0, it says to update.
   */
  readonly requireAllowed: (sharing: unknown, to: { readonly place: string; readonly model: Pick<ModelChoice, "provider" | "model"> }) => Promise<void>;
};
/** Answers JSON; undefined: not found. What it throws is a refusal in its words. `ctx` acts as the person. */
export type PhoneRoute = (request: PhoneRequest, ctx: Ctx) => Promise<unknown>;
/**
 * The parts of the app a plugin may show, as `/server/info` names them, which is also the first step of their paths. Not
 * those that change who may do what.
 */
const FEATURES = ["agents", "schedules"] as const;
export type RoutesOf = {
  /** The part of the app these routes serve, shown while they are here. */
  readonly feature?: (typeof FEATURES)[number];
  /** By method and path: `"GET /schedules/:id"`. */
  readonly routes: Readonly<Record<string, PhoneRoute>>;
};
/** A route by its steps (`["", "schedules", ":id"]`). */
type Served = { readonly plugin: string; readonly method: string; readonly steps: readonly string[]; readonly answer: PhoneRoute; /** Its plugin declares the feature it is under. */ readonly own: boolean };
/** `features`: also `agentEditor`, where the plugin with the agents makes and changes them. `served`: those with fewer parameters first. */
export type Routes = { readonly features: ReadonlySet<string>; readonly served: readonly Served[] };

/** The first steps of this plugin's own paths, served today or not: nobody else's, so no later path of ours changes theirs. */
const OURS = new Set(["app", "auth", "files", "health", "host", "icon-assets", "items", "links", "me", "models", "pair", "provider-auth", "requests", "screens", "server", "sessions", "skills", "telemetry", "things", "web-pages", "workspaces"]);
const ROUTE = /^(GET|POST|PUT|PATCH|DELETE) ((?:\/(?::[a-zA-Z]+|[a-z0-9][a-z0-9-]*))+)$/;
const LONGEST_MS = 15_000;
/** The largest body a plugin's route gets. */
const BODY_MAX = 2 * 1024 * 1024;
/** With all of these the app offers New Agent and Edit. */
const EDITS_AGENTS = ["POST /agents", "PATCH /agents/:", "DELETE /agents/:", "GET /agents/options"];
/** What a path answers while no plugin serves it: the app's schedule editor lists saved agents. */
const NOBODY: Readonly<Record<string, unknown>> = { "GET /agents": { agents: [] } };
/** What an app says in `GET /agents?draws=` when it knows `readOnlyAgents`. Any other is told of none: it would offer them in Shortcuts, and then start plain Pi. */
const DRAWS_AGENTS = "readOnlyAgents";

export const PhoneRoutes = oppiMobile.registry<RoutesOf, Routes>("routes", { version: 1 });

/** Composes `PhoneRoutes`: values come unchecked from other plugins, and a wrong route takes only itself away. */
export function composeRoutes(table: RegistryTable<RoutesOf>, { report }: ComposeContext): Routes {
  const features = new Set<string>();
  /** By what they answer to: two that only name a parameter differently are one. */
  const served = new Map<string, Served>();
  for (const { plugin, value } of table) {
    const refuse = (message: string) => report({ message, plugins: [plugin] });
    /** What `read` gives; undefined, and reported, when it throws. */
    const reading = <T>(what: string, read: () => T): T | undefined => {
      try {
        return read();
      } catch {
        refuse(`${what} can't be read`);
        return undefined;
      }
    };
    const given = reading("its phone routes", () => {
      const { routes } = value;
      return { routes, names: Object.keys(routes) };
    });
    if (given === undefined) continue;
    const part = reading("the part of the app its phone routes serve", () => ({ feature: value.feature }));
    /** The first steps of the routes it keeps. */
    const serves = new Set<string>();
    for (const name of given.names) {
      const called = `its phone route ${JSON.stringify(name)}`;
      const read = reading(called, () => ({ answer: given.routes[name] }));
      if (read === undefined) continue;
      const { answer } = read;
      const [, method, path] = ROUTE.exec(name) ?? [];
      if (method === undefined || path === undefined || typeof answer !== "function") {
        refuse(`${called} is no route`);
        continue;
      }
      const steps = path.split("/");
      const first = steps[1]!;
      if (first.startsWith(":") || OURS.has(first)) {
        refuse(`${called} is a path of the Oppi plugin's own`);
        continue;
      }
      const shape = name.replace(/:[a-zA-Z]+/g, ":");
      const own = first === part?.feature;
      const taken = served.get(shape);
      // The plugin whose part of the app it is has it, whichever comes first.
      if (taken !== undefined && (taken.own || !own)) {
        if (taken.own === own) report({ message: `phone route ${JSON.stringify(name)} is given twice`, plugins: [taken.plugin, plugin] });
        continue;
      }
      served.set(shape, { plugin, method, steps, answer, own });
      serves.add(first);
    }
    const feature = part?.feature;
    if (feature === undefined) continue;
    if (!FEATURES.includes(feature)) refuse(`there is no part ${JSON.stringify(feature)} of the app to show`);
    else if (serves.has(feature)) features.add(feature);
  }
  if (features.has("agents") && EDITS_AGENTS.every((shape) => served.get(shape)?.own)) features.add("agentEditor");
  const open = ({ steps }: Served) => steps.filter((step) => step.startsWith(":")).length;
  return { features, served: [...served.values()].sort((a, b) => open(a) - open(b)) };
}

/** The parameters of a path's `steps` as `names` names them; undefined when it is another path. */
function match(names: readonly string[], steps: readonly string[]): Record<string, string> | undefined {
  if (names.length !== steps.length) return undefined;
  const params: Record<string, string> = {};
  for (const [index, name] of names.entries()) {
    const step = steps[index]!;
    if (!name.startsWith(":")) {
      if (name !== step) return undefined;
    } else {
      if (step === "") return undefined;
      // Pi Roam answered a path that doesn't decode, or decodes to a separator, before it came here.
      params[name.slice(1)] = decodeURIComponent(step);
    }
  }
  return params;
}

/** Asks the plugin that serves `path`; undefined, or what `NOBODY` has, when none does. A path with words wins over one with a parameter. */
export async function answerRoute({ served }: Routes, request: HttpRequest, path: string, host: Pick<Host<PiRoamPrincipal>, "root">, ctx: Ctx): Promise<unknown> {
  const { method } = request;
  const steps = path.split("/");
  let params: Record<string, string> | undefined;
  const route = served.find((each) => each.method === method && (params = match(each.steps, steps)) !== undefined)?.answer;
  const query = new URLSearchParams(request.query);
  const isOlder = method === "GET" && path === "/agents" && !query.get("draws")?.split(",").includes(DRAWS_AGENTS);
  if (route === undefined || params === undefined || isOlder) return NOBODY[`${method} ${path}`];
  const limit = AbortSignal.timeout(LONGEST_MS);
  const late = new Promise<never>((_, reject) => limit.addEventListener("abort", () => reject(new Error(method === "GET" ? "This took too long. Try again." : "This took too long. Look whether it was done before you try again.")), { once: true }));
  const bytes = async (max: number) => {
    const parts: Uint8Array[] = [];
    for await (const part of request.body(Math.min(max, BODY_MAX))) parts.push(part);
    return new Uint8Array(Buffer.concat(parts));
  };
  const asked = { method, path, params, query, json: () => request.json(), bytes };
  const checks = (own: Ctx): PhoneRequest["requireAllowed"] => async (sharing, to) => {
    const given = sharingOf(sharing);
    const asServer: AsServer = (work) => host.root((root) => work(root as Ctx), own) as never;
    await requireStartAllowed(asServer, given, to, own);
  };
  // A root of its own, as the same person: what the plugin holds goes when the time is up or the phone hangs up.
  const answering = host.root((own) => route({ ...asked, requireAllowed: checks(own as Ctx) }, own as Ctx), withAbortSignal(limit, ctx), { principal: ctx.principal as PiRoamPrincipal });
  const answer = await Promise.race([answering, late]);
  if (answer !== undefined && !isJsonValue(answer)) throw new Error("The plugin's answer isn't plain JSON (a field left undefined, or a date?).");
  return answer;
}
