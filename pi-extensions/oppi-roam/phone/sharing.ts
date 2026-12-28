// Who gets what a phone sends, checked before anything of it is stored: as an Oppi server does
// (`server/src/shared/ai-sharing.ts`), with what the app says its person allowed (`sharing`), at the address Pi Roam would
// send to now. An app that says nothing of it is one from before 1.3.0: nothing of it goes anywhere (`sharingOf`).

import { awaitWithContext, type Api, type Ctx, type FacetHost, lit, method, type Model as Definition, obj, opt, PI_WORKSPACE, type PiRoamPrincipal, plugin, Server, str, type RequestView, ThingId, union, unknown, until, withAbortSignal, withTicks, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ModelId, ProviderId, type RequestAuth, SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { ThingKinds, Things } from "@earendil-works/pi-roam/v1/server";
import { type AiSharing, type JsonRecord, modelRecipient, readAiSharing, requireSharing } from "../core/oppi.js";
import { questionAnswer } from "../ask/phone.ts";
import { askedNow } from "../inbox/asks.ts";
import { askers, type Start } from "../inbox/askers.ts";
import { askedByPlugin, hidesSession, openInbox, readRequest } from "../inbox/requests.ts";
import { oppiMobile } from "../plugin.ts";
import { namedProviders } from "./provider-ids.ts";
import { agentOf, allowed, answeringModels, type AsServer, type Model, type ModelChoice, parseChatId, placeForNewSession } from "./session.ts";

/** Of a thing's model, defined as Pi Roam sends it: where that goes. Its sign-in, asked for only where it alone may say, stays in here. */
const Recipients = oppiMobile.local("recipients", {
  version: 1,
  params: {},
  members: { of: method(obj({ provider: ThingId, definition: unknown(), session: opt(WorkspaceId) }), obj({ name: str(), host: opt(str()), destination: unknown() })) },
});

/** Pi Roam's own kinds, by pi-ai's providers. */
const BUILT_IN = "pi.providers.";
/** The one of pi-ai's providers whose sign-in names an address of its own (`test/sharing.test.ts` asks them all). */
export const SIGN_IN_NAMES_ADDRESS = "github-copilot";
/** Where its models are defined to go, which a sign-in replaces: no address to name when that sign-in can't be read. */
export const REPLACED_HOST = "api.individual.githubcopilot.com";

/**
 * What a session's worker reads before each request (`plugins/providers/own.ts`): a model's definition with its revision,
 * for which alone a provider with settings gives its sign-in. Roam doesn't export its contract, so it is declared again, to
 * the letter: one that differs in anything is not served. It lists nothing where there is no session yet.
 */
const WorkerDefinitions = plugin("pi.providers").remote("worker-definitions", {
  version: 1,
  params: { workspace: WorkspaceId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: {},
  methods: {
    definition: method(obj({ provider: ProviderId, model: ModelId }), union([obj({ kind: lit("bound"), definition: unknown(), revision: str() }), obj({ kind: lit("plain"), definition: unknown() })])),
  },
  ticks: { worker: { gives: ["definition"] } },
});
const READY_MS = 1_000;

export function serveRecipients(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Recipients, (_params, self) => {
    const kinds = self.registry(ThingKinds);
    const things = self.get(Things, {});
    return {
      of: async ({ provider, definition, session }, ctx) => {
        const model = definition as Definition<Api>;
        const kind = await things.kindOf({ thing: provider }, ctx);
        const contract = kind === null ? undefined : kinds.value.get(kind)?.value.contract;
        const { name, host, destination } = await modelRecipient(
          {
            // Another plugin's kind may name one with any sign-in. The others aren't asked: that can run the owner's command.
            isUsingOAuth: (type) => !kind?.startsWith(BUILT_IN) || type === SIGN_IN_NAMES_ADDRESS,
            getAuth: async (_model, { signal }) => {
              const own = withAbortSignal(signal, ctx);
              const asking = async () => {
                const held = (await ctx.get(contract as never, { workspace: PI_WORKSPACE, thing: provider } as never)) as { authorize?(args: object, ctx: Ctx): Promise<RequestAuth> };
                if (held.authorize === undefined) throw new Error("It gives no sign-in.");
                try {
                  return await held.authorize({}, own as Ctx);
                } catch (error) {
                  // It has settings: asked as the session's worker asks, for this model as it is defined now.
                  if (session === undefined || (error as { code?: unknown } | null)?.code !== "pi.providers.needs-model") throw error;
                  const worker = withTicks(await ctx.get(WorkerDefinitions, { workspace: session }, { readyTimeout: READY_MS }), "worker");
                  const bound = await worker?.definition({ provider: provider as never, model: model.id as never }, own as Ctx);
                  if (bound?.kind !== "bound") throw error;
                  return held.authorize({ model: model.id, revision: bound.revision }, own as Ctx);
                }
              };
              try {
                return await awaitWithContext(asking(), own);
              } catch (error) {
                if (signal.aborted) throw error;
                // The worker may still get it, and sends to where the model is defined to go, unless the sign-in replaces that.
                return URL.parse(model.baseUrl)?.hostname === REPLACED_HOST ? undefined : { auth: {} };
              }
            },
          },
          model,
        );
        return { name, destination, ...(host === undefined ? {} : { host }) };
      },
    };
  });
}

/** How long `GET /models` waits for providers that still load, to name their hosts. */
const LOADING_MS = 2_500;
/** How long a whole check may take: the app waits 4 seconds for a sign that its message came. */
const CHECK_MS = 3_000;

/** When a check that begins now has to be over; `stopped`: the person stopped the chat meanwhile. */
export const checkLimit = (stopped?: AbortSignal): AbortSignal => AbortSignal.any([AbortSignal.timeout(CHECK_MS), ...(stopped ? [stopped] : [])]);
/** What `work` gives before `limit`, else words for the phone. It must store nothing: it may go on. */
export async function inTime<T>(limit: AbortSignal, work: Promise<T>, ctx: Ctx): Promise<T> {
  try {
    return await awaitWithContext(work, withAbortSignal(limit, ctx));
  } catch (error) {
    if (!limit.aborted || ctx.abortSignal?.aborted) throw error;
    const isLate = (limit.reason as { name?: unknown } | undefined)?.name === "TimeoutError";
    throw new Error(isLate ? "Pi Roam took too long to say where this goes. Nothing was sent. Try again." : "Stopped. Nothing was sent.");
  }
}

/** Which agents' models: a session's own, or those of new sessions in a place. */
type Agents = { readonly workspace: WorkspaceId; readonly agents: "own" | "new" };

/** The models offered `at`, as a session's worker is given them. While `root` holds them and they load, none may be. */
const offersAt = async (root: Ctx, at: Agents) => allowed(withTicks(await root.get(SessionModels, at), "worker"), "list models");
type Offers = Awaited<ReturnType<typeof offersAt>>;
/** `choice` as Pi Roam sends it, or refused: it isn't offered there. */
const definitionOf = async (offers: Offers, { provider, model }: Pick<ModelChoice, "provider" | "model">, root: Ctx) => (await offers.definition({ provider, model } as never, root)) as Definition<Api>;

/** The host each of `models` sends to, by its id (`endpointHost`). One that nobody says, or not in time, is left out. */
export async function endpointHosts(root: Ctx, at: Agents, models: readonly Model[]): Promise<ReadonlyMap<string, string>> {
  const [offers, recipients] = await Promise.all([offersAt(root, at), root.get(Recipients, {})]);
  const late = AbortSignal.timeout(LOADING_MS);
  await until(offers.complete, (done) => done, withAbortSignal(late, root)).catch((error: unknown) => {
    if (!late.aborted) throw error;
  });
  // One question per provider and address: a sign-in names the address of all of its models.
  const asked = new Map<string, Promise<string | undefined>>();
  const hosts = new Map<string, string>();
  await Promise.all(
    models.map(async ({ id, thing, model }) => {
      try {
        const definition = await definitionOf(offers, { provider: thing, model }, root);
        const key = `${thing} ${definition.api} ${definition.baseUrl}`;
        const asking = asked.get(key) ?? recipients.of({ provider: thing as ThingId, definition }, root).then(({ host }) => host);
        asked.set(key, asking);
        const host = await asking;
        if (host !== undefined) hosts.set(id, host);
      } catch {
        // The list stands without it, and a send is checked anew.
      }
    }),
  );
  return hosts;
}

type Choices = readonly Pick<ModelChoice, "provider" | "model">[];
/** What the app says its person allowed. Any that says so sends it with everything that goes to a model. */
export function sharingOf(sharing: unknown): AiSharing {
  const given = readAiSharing(sharing);
  if (given === undefined) throw new Error("Please update Oppi to use it with Pi Roam.");
  return given;
}

/** Refuses what `sharing` doesn't allow to go to any of `choices`, the models that may answer. */
export async function requireAllowed(asServer: AsServer, sharing: AiSharing, at: Agents, choices: (root: Ctx) => Choices | Promise<Choices>, ctx: Ctx, limit: AbortSignal = checkLimit()): Promise<void> {
  const check = async (root: Ctx) => {
    const [offers, recipients, asked] = await Promise.all([offersAt(root, at), root.get(Recipients, {}), choices(root)]);
    const rows = async () => namedProviders(await offers.list({}, root));
    let offered = await rows();
    const find = ({ provider, model }: Choices[number]) => offered.find((row) => row.provider === provider && row.models.some((each) => each.model === model));
    // Those that still load hold up no message to one that is listed.
    if (asked.some((choice) => !find(choice)) && !offers.complete.value) {
      await until(offers.complete, (done) => done, withAbortSignal(limit, root));
      offered = await rows();
    }
    // Nobody can say who would get it: a worker may still have a model that left the list.
    const gone = () => new Error("The model isn't offered here any more. Choose another. Nothing was sent.");
    if (asked.length === 0) throw gone();
    for (const choice of asked) {
      const row = find(choice);
      if (row === undefined) throw gone();
      const definition = await definitionOf(offers, choice, root);
      const recipient = await recipients.of({ provider: row.provider, definition, ...(at.agents === "own" ? { session: at.workspace } : {}) }, root);
      // Allowed by `provider` and `host`; asked about by the name the model list shows.
      const named = { ...recipient, name: row.name, providerName: row.name };
      const destination = recipient.destination as { readonly kind: string };
      requireSharing(sharing, { ...named, provider: row.id, destination: destination.kind === "cloud" ? { ...destination, name: row.name } : destination });
    }
  };
  await inTime(limit, asServer(check), ctx);
}

/** The same for an answer to a question, which goes to the model of the conversation that asked. A question ignored gives nobody words. */
export async function requireAnswerAllowed(asServer: AsServer, chat: string, { id, value, cancelled, sharing }: JsonRecord, ctx: Ctx, stopped?: AbortSignal): Promise<void> {
  if (cancelled === true || typeof value !== "string") return;
  const given = sharingOf(sharing);
  const limit = checkLimit(stopped);
  const target = parseChatId(chat);
  // First of all: only whom a question of this chat waits for learns where its answer would go.
  const open = (await inTime(limit, openInbox(ctx).then((inbox) => askedNow(inbox, ctx)), ctx)).find(({ card }) => card.id === String(id));
  if (open && !open.conversation && target.kind === "session" && open.session === target.session) {
    const view = await inTime(limit, readRequest(String(id), ctx), ctx);
    return view && requireReplyAllowed(asServer, view, questionAnswer(value) ?? "", sharing, ctx);
  }
  const asker = open?.conversation;
  if (asker === undefined || open?.session !== target.session || (target.kind === "subagent" && asker !== target.conversation)) throw new Error("This question no longer waits for you.");
  await requireAskerAllowed(asServer, given, { session: target.session, key: asker }, ctx, limit);
}

/** Refuses what `sharing` doesn't allow to go to the model of the conversation that asked. */
async function requireAskerAllowed(asServer: AsServer, sharing: AiSharing, { session: id, key }: { readonly session: string; readonly key: string }, ctx: Ctx, limit: AbortSignal): Promise<void> {
  const { session, agent } = await inTime(limit, agentOf(ctx, id), ctx);
  await requireAllowed(asServer, sharing, { workspace: session, agents: "own" }, (root) => answeringModels(root, { session, agent }, key as never), ctx, limit);
}

/** The same for a new session in `place` that would send to `model`. */
export async function requireStartAllowed(asServer: AsServer, sharing: AiSharing, { place, model }: Start, ctx: Ctx, limit?: AbortSignal): Promise<void> {
  // Only who may start one there learns where it would send.
  await placeForNewSession(ctx, place);
  await requireAllowed(asServer, sharing, { workspace: place as WorkspaceId, agents: "new" }, () => [model] as Choices, ctx, limit);
}

/**
 * The same for `answer` in the Inbox to request `view`, which the person may give. What a person or a plugin asked goes to no
 * model, but for what the plugin says it would start (`askers.ts`).
 */
export async function requireReplyAllowed(asServer: AsServer, view: RequestView, answer: string, sharing: unknown, ctx: Ctx): Promise<void> {
  // No word of whether it would be allowed: tried with one list after another, that would tell them the provider.
  if (hidesSession(view)) throw new Error("Pi Roam can't tell you now which AI service gets this answer. Nothing was sent. Try again, or answer it in Pi Roam on your computer.");
  if (view.conversation) await requireAskerAllowed(asServer, sharingOf(sharing), view.conversation, ctx, checkLimit());
  if (!askedByPlugin(view)) return;
  const limit = checkLimit();
  for (const start of await inTime(limit, askers.starts(view.request, answer, ctx), ctx)) await requireStartAllowed(asServer, sharingOf(sharing), start, ctx, limit);
}
