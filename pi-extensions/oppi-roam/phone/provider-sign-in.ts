// Adding a model provider from the phone, and signing in again to one: the app's own sign-in screens over Pi Roam's own
// sign-in (`CredentialSignIns`) and its own make, as the person whose phone it is. What they type goes from the request
// straight into the question Pi Roam's sign-in asks: it is in no variable that outlives the call, in no answer, no log and
// no error. Pi Roam keeps the credential; nothing here ever has it.
//
// An access token isn't enough to start one: a provider somebody else added would get what this person writes from then on.
// So the phone signs, by the key it is paired by, for one place, kind, provider and address (`capabilities.providerSignIn`
// in `server/src/shared/types/capabilities.ts`). The id of the sign-in it gets for that is told to nobody else, and every
// answer needs it.

import {
  awaitWithContext,
  BACKGROUND_CONTEXT,
  checkValue,
  type Ctx,
  type Host,
  type KindName,
  type NativeWatchable,
  obj,
  opt,
  type PersonId,
  PI_WORKSPACE,
  type PiRoamPrincipal,
  reportError,
  type Static,
  str,
  type TableItem,
  type ThingId,
  type ThingListRow,
  ThingsList,
  until,
  withAbortSignal,
  withTicks,
  Workspace,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { type Attempt, type AttemptId, flowOf, type FlowName, messages, type Said } from "@earendil-works/pi-roam/v1/auth";
import { BUILT_IN_PROVIDERS, CompatibleKind, type ConfigRevision, ModelProvider, NO_CONFIG, SessionModels } from "@earendil-works/pi-roam/v1/providers";
import type { HttpRequest, HttpResponse, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { type CredentialFlow, CredentialFlows, CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { type DevicePublicKey, isSafeAuthorizationUrl, isSuggestedProvider, type JsonRecord, signInPresentationForProvider } from "../core/oppi.js";
import { Challenges, signed } from "./challenges.ts";
import type { Devices } from "./devices.ts";
import { Gone } from "./follow.ts";
import { placesNow } from "./places.ts";
import { type AsServer, providersIn } from "./session.ts";
import { cut } from "./text.ts";

/** How long a challenge waits for its signature: nobody is asked in between. */
const CHALLENGE_MS = 60_000;
/** Pi Roam ends a sign-in itself after 10 minutes; this ends what it left. */
const LONGEST_MS = 11 * 60_000;
const EXPIRES_MS = 10 * 60_000;
/** How long what became of a sign-in can be asked for: a phone comes back from its browser late. */
const KEPT_MS = 60 * 60_000;
const KEPT_MOST = 50;
/** How long an answer waits for what comes next, so that the phone shows it at once. */
const NEXT_MS = 3_000;
/** How long the app waits to hear that it is done for the new provider's models to be there. */
const LISTED_MS = 5_000;
/** Pi Roam takes no longer answer. */
const ANSWER_MAX = 100_000;
/** Marks our sign-ins, so that no form on Pi Roam's own page takes one up as its own. */
const TARGET = { key: "oppi.mobile", value: null };
/** The ways to sign in the app has a screen for. */
const METHODS = ["oauth", "api_key"];

const ID = str({ min: 1, max: 200 });
/** What the phone names, as it was told (`signIn` of a provider). */
const Named = obj({ place: obj({ id: ID, title: opt(str({ max: 1000 })) }), kind: ID, thing: opt(ID), address: opt(str({ min: 1, max: 2000 })) });
type Named = Static<typeof Named>;

type Place = { readonly id: string; readonly title: string };
/** One sign-in, as this Pi has it at the moment. */
type Target = {
  readonly place: Place;
  readonly kind: KindName;
  readonly method: string;
  readonly name: string;
  /** Pi's id of the provider, by which the app knows its icon and its words. */
  readonly brand: string;
  /** The provider to sign in to again; none for a new one. */
  readonly thing?: ThingId;
  readonly address?: string;
  /** Of its settings, which name the address; undefined where it has none that this person may change. */
  readonly revision?: string;
};

type KindTable = ReturnType<NonNullable<(typeof ThingKinds)["~types"]>>;
type Flows = ReadonlyMap<FlowName, TableItem<CredentialFlow>>;
type Needs = {
  readonly host: Pick<Host<PiRoamPrincipal>, "root" | "usableRegistry">;
  readonly kinds: NativeWatchable<KindTable>;
  readonly devices: () => Devices;
  /** The paired phone whose access `request` carries. */
  readonly device: (request: HttpRequest) => string;
  /** Whether phone `device` is still signed in to Pi Roam. */
  readonly alive: (device: string, ctx: Ctx) => Promise<boolean>;
  readonly asServer: (ctx: Ctx) => AsServer;
};
type Answer = (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord>;
type SignIns = Awaited<ReturnType<typeof signInsOf>>;

const signInsOf = (ctx: Ctx, person: PersonId) => ctx.get(CredentialSignIns, { person });
const refuse = (status: number, error: string): HttpResponse => ({ kind: "json", status, value: { error } });
const UNSIGNED = () => refuse(403, "Pi Roam didn't accept this device's signature. Try again.");
const NOT_OFFERED = () => refuse(409, "This changed in Pi Roam, or your role there doesn't let you do it. Look again.");
const UNKNOWN = () => refuse(404, "This sign-in is over.");
const MALFORMED = () => refuse(400, "The app sent something Pi Roam can't read.");

/** Text of Auth's own, in its words, or a flow's. */
const wordsOf = (said: Said, name: string): string =>
  cut(said.kind === "known" ? messages.in(undefined).render((messages.message as (key: string, name: string) => never)(said.key, name)) : said.text, 1000);

const bodyOf = async (request: HttpRequest) => ((await request.json()) ?? {}) as JsonRecord;

const builtIn = new Map<string, (typeof BUILT_IN_PROVIDERS)[number]>(BUILT_IN_PROVIDERS.map((each) => [`pi.providers.${each.providerType}`, each]));
/** What people call providers of `kind`, and Pi's id of them. */
function known(kind: string): { readonly name: string; readonly brand: string } {
  const own = builtIn.get(kind);
  if (own) return { name: own.name, brand: own.providerType };
  const word = kind.slice(kind.lastIndexOf(".") + 1);
  const name = word.replaceAll(/[-_]/g, " ");
  return { name: name.charAt(0).toUpperCase() + name.slice(1), brand: word };
}

/** How `flow` signs in, as the app has it: in this phone's browser alone, for this Pi's own is out of the person's reach. */
const waysOf = (flow: CredentialFlow, brand: string): JsonRecord => {
  const has = (way: string) => flow.methods.some(({ method }) => method === way);
  const presentation = signInPresentationForProvider(brand);
  return {
    supportsApiKey: has("api_key"),
    ...(has("oauth")
      ? { oauth: { flowType: "oauth", supportsServerBrowserLaunch: false, supportsPhoneBrowserLaunch: true, supportsManualCodeInput: true, mayPromptForInput: true, ...(presentation ? { presentation } : {}) } }
      : {}),
  };
};

/** `CompatibleKind`'s and the built-in kinds' alike: what a provider with settings says of itself. */
type Configurable = typeof CompatibleKind.contract;
/**
 * How the person can sign in again to provider `row` at `place`, where it lives, as its Settings on Pi Roam's page do it: at
 * the address its settings name, which they must be let in to. `target` is undefined where they can't.
 */
async function reach({ thing, kind, kept }: ThingListRow, table: KindTable, place: string, ctx: Ctx) {
  const info = table.get(kind)?.value;
  if (info === undefined) return undefined;
  const ref = await ctx.get(info.contract as Configurable, { workspace: place as WorkspaceId, thing: thing as never });
  const now = await until(ref.info, () => true, ctx);
  const source = "source" in ref && ref.source ? await until(ref.source, () => true, ctx) : undefined;
  const has = (tick: string) => tick in info.atLeast;
  const manage = has("manage") ? withTicks(ref, "manage") : undefined;
  const signIn = has("signIn") ? withTicks(ref, "signIn") : undefined;
  const configure = has("configure") ? withTicks(ref, "configure") : undefined;
  const config = configure && (await until(configure.config as unknown as NativeWatchable<Config>, () => true, ctx));
  const inFile = source?.kind === "config-value" && source.where === "file";
  // A model can name an address of its own, and the key goes there too: one signature is for one address.
  const spread = config?.models.some(({ baseUrl }) => baseUrl !== undefined && baseUrl !== config.connection.baseUrl) ?? false;
  // One from a file whose entry isn't in force has no address to sign in at.
  const may = !inFile && signIn !== undefined && config !== undefined && !(kept !== null && config.revision === NO_CONFIG);
  const at: Reached | undefined = may && !spread ? { revision: config.revision, ...(config.connection.baseUrl ? { address: config.connection.baseUrl } : {}) } : undefined;
  return {
    info: now,
    source,
    /** The person may sign in to it, but only where all its addresses show. */
    spread: may && spread,
    target: at ?? (!inFile && !signIn && manage ? ({} as Reached) : undefined),
    again: async (attempt: AttemptId, revision: string | undefined) => {
      if (revision !== undefined) await signIn!.signInAt({ attempt, revision: revision as ConfigRevision }, ctx);
      else await manage!.signInAgain({ attempt }, ctx);
    },
  };
}
type Reached = Pick<Target, "address" | "revision">;
type Config = { readonly revision: string; readonly connection: { readonly baseUrl?: string }; readonly models: readonly { readonly baseUrl?: unknown }[] };

/** Where the key of a provider comes from that no sign-in gave, as an Oppi server says it. */
const configured = ({ where, variables, command }: { where: "file" | "app"; variables: readonly string[]; command: boolean }): JsonRecord =>
  where === "file"
    ? { source: command ? "models_json_command" : "models_json" }
    : variables.length > 0
      ? { source: "environment", label: variables.join(", ") }
      : { source: "value", label: command ? "Key command" : "Key value" };

/** One sign-in a phone started, from its start until a while after its end. */
type Running = {
  readonly id: string;
  readonly device: string;
  readonly person: PersonId;
  readonly target: Target;
  readonly startedAt: number;
  readonly stop: AbortController;
  signIns?: SignIns;
  attempt?: AttemptId;
  /** Signed in, and Pi Roam adds the provider: too late to cancel. */
  adding?: true;
  result?: { readonly status: "completed" | "failed" | "cancelled" | "expired"; readonly error?: string };
  /** Settles once `result` is there. */
  readonly over: Promise<void>;
  readonly end: (result: NonNullable<Running["result"]>) => void;
};

/** The sign-ins phones started, in memory only. */
export class ProviderSignIns {
  readonly #needs: Needs;
  readonly #running = new Map<string, Running>();
  readonly #challenges = new Challenges<Target>(CHALLENGE_MS);

  constructor(needs: Needs) {
    this.#needs = needs;
  }

  #flows(): Flows | undefined {
    return this.#needs.host.usableRegistry(CredentialFlows)?.value;
  }

  /** Whether Pi Roam's sign-in is there: the app is told to offer this by it. */
  offered(): boolean {
    return this.#flows() !== undefined;
  }

  /** Ends what phone `device` has running, or every phone. */
  end(device?: string): void {
    for (const each of this.#running.values())
      if (device === undefined || each.device === device) void this.#cancel(each, "This device isn't paired any more.").catch(() => {});
  }

  /** The routes, by method and path. Each is asked only with a paired phone's access, as its person. */
  routes(): Readonly<Record<string, Answer>> {
    const running = (request: HttpRequest) => {
      const found = this.#running.get(request.params.flow ?? "");
      return found?.device === this.#needs.device(request) ? found : undefined;
    };
    return {
      "GET /provider-auth/status": (request, ctx) => this.#status(request, ctx),
      "POST /provider-auth/challenge": async (request, ctx) => {
        const target = await this.#named(await bodyOf(request), ctx);
        if (target === "malformed") return MALFORMED();
        const device = this.#needs.device(request);
        const phone = this.#needs.devices().phone(device);
        if (target === undefined || phone === undefined) return NOT_OFFERED();
        return { ...this.#challenges.give(device, target), person: phone.person };
      },
      "POST /provider-auth/flows": async (request, ctx) => {
        const body = await bodyOf(request);
        const device = this.#needs.device(request);
        const phone = this.#needs.devices().paired().find((each) => each.device === device);
        const asked = this.#challenges.redeem(device, body.nonce);
        // The same words whatever was wrong.
        if (phone === undefined || asked === undefined) return UNSIGNED();
        const { place, kind, thing, method, address } = asked;
        const lines = ["oppi-provider-sign-in-v1", thing ? "again" : "add", phone.person, device, this.#needs.devices().identity.fingerprint, place.id, kind, thing ?? "none", method, address ?? "none", body.nonce];
        if (!signed(phone.key as DevicePublicKey, lines, body.signature)) return UNSIGNED();
        // As it is now: what was signed for, or nothing.
        const target = await this.#named(body, ctx);
        if (target === "malformed" || target === undefined || !same(target, asked)) return NOT_OFFERED();
        const started = await this.#start(target, device, ctx);
        return started ? { kind: "json", status: 201, value: { flow: this.#view(started) as never } } : refuse(502, "Pi Roam couldn't start this sign-in. Try again.");
      },
      "GET /provider-auth/flows/:flow": async (request) => {
        const found = running(request);
        return found ? { flow: this.#view(found) } : UNKNOWN();
      },
      "POST /provider-auth/flows/:flow/prompt-response": async (request, ctx) => {
        const body = await bodyOf(request);
        const found = running(request);
        return found ? this.#answer(found, body.prompt, body.value, ctx) : UNKNOWN();
      },
      "POST /provider-auth/flows/:flow/manual-code": async (request, ctx) => {
        const body = await bodyOf(request);
        const found = running(request);
        return found ? this.#answer(found, body.prompt, body.input, ctx) : UNKNOWN();
      },
      "POST /provider-auth/flows/:flow/cancel": async (request) => {
        const found = running(request);
        if (found === undefined) return UNKNOWN();
        await this.#cancel(found, "You canceled this sign-in. Nothing was added or changed.");
        return { flow: this.#view(found) };
      },
    };
  }

  // What there is, and what can be added.

  /** `GET /provider-auth/status`. Without `signIn=1`, as an app from before this asks, it names the providers in use alone. */
  async #status({ query }: HttpRequest, ctx: Ctx): Promise<JsonRecord> {
    const asked = query.get("place");
    // Without a place, Global's: for whoever has a phone here, also one who isn't let in to Global itself.
    const place = asked === null ? undefined : await placeAt(asked, ctx);
    const workspace = place ? (place.id as WorkspaceId) : PI_WORKSPACE;
    const listed = await this.#needs.asServer(ctx)((root) => providersIn(root, workspace, "new"));
    const plain = listed.map(({ id, name }) => ({ id, name, supportsApiKey: false, authenticated: true }));
    const flows = this.#flows();
    if (query.get("signIn") !== "1" || flows === undefined) return { providers: plain };
    const places = await placesNow(ctx);
    const global = places.values().next().value;
    const here = place ?? (global?.here ? { id: global.id, title: global.title } : undefined);
    if (here === undefined) return { providers: plain };
    const rows = await providersAt(workspace, ctx);
    const providers = await Promise.all(
      plain.map(async (provider, index) => {
        const row = rows.find(({ thing }) => thing === (listed[index]?.provider as string));
        const at = row && places.get(row.from ?? here.id);
        if (row === undefined || at === undefined || !at.here) return provider;
        try {
          return { ...provider, ...(await this.#described(row, { id: at.id, title: at.title }, flows, ctx)) };
        } catch {
          // Its kind catches up with a change, or it is gone since: it stands there without a sign-in.
          return provider;
        }
      }),
    );
    const adding = query.get("endpoints") === "1" ? await this.#addable(workspace, flows, ctx) : [];
    return {
      providers,
      ...(adding.length > 0
        ? {
            adding: {
              place: here,
              providers: adding.map(({ kind, flow }) => {
                const { name, brand } = known(kind);
                return { id: brand, name, authenticated: false, ...waysOf(flow, brand), ...(isSuggestedProvider(brand) ? { suggested: true } : {}), signIn: { place: here, kind } };
              }),
            },
          }
        : {}),
    };
  }

  async #described(row: ThingListRow, place: Place, flows: Flows, ctx: Ctx): Promise<JsonRecord> {
    const found = await reach(row, this.#needs.kinds.value, place.id, ctx);
    if (found === undefined) return {};
    const { info, source, target, spread } = found;
    const flow = flows.get(flowOf({ name: row.kind }))?.value;
    return {
      ...(source?.kind === "config-value" ? { configuredAuth: configured(source) } : source?.kind === "none" ? {} : { credentialType: info.method }),
      ...(info.status === "signInAgain" ? { needsSignIn: true } : {}),
      ...(spread ? { signInNote: "Sign in to it in Pi Roam on your computer: one of its models has another address." } : {}),
      ...(target && flow ? { ...waysOf(flow, known(row.kind).brand), signIn: { place, kind: row.kind, thing: row.thing, ...(target.address ? { address: target.address } : {}) } } : {}),
    };
  }

  /** The kinds of provider the person may make at `workspace` from a sign-in alone. */
  async #addable(workspace: WorkspaceId, flows: Flows, ctx: Ctx): Promise<readonly { readonly kind: KindName; readonly flow: CredentialFlow }[]> {
    const makes = withTicks(await ctx.get(Workspace, { workspace }), "present")?.makes;
    const may = makes ? await until(makes, () => true, ctx) : [];
    return may.flatMap((kind) => {
      const info = this.#needs.kinds.value.get(kind)?.value;
      const flow = flows.get(flowOf({ name: kind }))?.value;
      // A compatible endpoint wants its address and API too, and has no model before somebody writes one in its Settings.
      if (info?.interface?.name !== ModelProvider.name || flow === undefined || kind === CompatibleKind.name) return [];
      const usable = flow.methods.some(({ method }) => METHODS.includes(method)) && checkValue(info.input, { attempt: "a" }) === undefined;
      return usable ? [{ kind, flow }] : [];
    });
  }

  /** What `body` names, as it is now for the person; undefined for what isn't there, isn't theirs to do, or is another one by now. */
  async #named(body: JsonRecord, ctx: Ctx): Promise<Target | "malformed" | undefined> {
    if (typeof body.method !== "string" || checkValue(Named, body.signIn) !== undefined) return "malformed";
    const { place: asked, kind, thing, address } = body.signIn as Named;
    const { method } = body;
    const flows = this.#flows();
    const flow = flows?.get(flowOf({ name: kind as KindName }))?.value;
    if (flows === undefined || !METHODS.includes(method) || !flow?.methods.some((each) => each.method === method)) return undefined;
    let place: Place;
    try {
      place = await placeAt(asked.id, ctx);
    } catch {
      return undefined;
    }
    const target = { place, kind: kind as KindName, method, ...known(kind) };
    const workspace = place.id as WorkspaceId;
    if (thing === undefined) return address === undefined && (await this.#addable(workspace, flows, ctx)).some((each) => each.kind === kind) ? target : undefined;
    const row = (await providersAt(workspace, ctx)).find((each) => each.thing === thing && each.kind === kind && each.from === null);
    const again = row && (await reach(row, this.#needs.kinds.value, place.id, ctx))?.target;
    if (row === undefined || again === undefined || again.address !== address) return undefined;
    return { ...target, name: row.name || target.name, thing: row.thing, ...again };
  }

  // One sign-in.

  /** Starts Pi Roam's sign-in for `target`; undefined when that fails. It goes on by itself, also while the app is away. */
  async #start(target: Target, device: string, ctx: Ctx): Promise<Running | undefined> {
    const principal = ctx.principal as Extract<PiRoamPrincipal, { kind: "person" }>;
    const over = Promise.withResolvers<void>();
    const running: Running = {
      id: `pa_${crypto.getRandomValues(Buffer.alloc(32)).toString("base64url")}`,
      device,
      person: principal.person,
      target,
      startedAt: Date.now(),
      stop: new AbortController(),
      over: over.promise,
      end: (result) => {
        running.result ??= result;
        over.resolve();
      },
    };
    const started = Promise.withResolvers<boolean>();
    const signal = AbortSignal.any([running.stop.signal, AbortSignal.timeout(LONGEST_MS)]);
    void this.#needs.host
      .root((own) => this.#follow(running, () => started.resolve(true), own as Ctx), withAbortSignal(signal, BACKGROUND_CONTEXT), { principal })
      .catch((error: unknown) => {
        // Only that it failed: what a provider or a sign-in says can hold a key.
        if (!signal.aborted) reportError("oppi.mobile: a provider's sign-in", new Error(error instanceof Error ? error.name : "failed"), ctx);
      })
      .finally(() => {
        running.end({ status: "failed", error: `Pi Roam couldn't finish this. ${nothing(target)}` });
        started.resolve(false);
      });
    if (!(await started.promise)) return undefined;
    this.#keep(running);
    await this.#next(running, undefined, ctx);
    return running;
  }

  #keep(running: Running): void {
    const now = Date.now();
    for (const [id, each] of this.#running) if (each.result && now - each.startedAt > KEPT_MS) this.#running.delete(id);
    if (this.#running.size >= KEPT_MOST) for (const [id, each] of this.#running) if (each.result) this.#running.delete(id);
    this.#running.set(running.id, running);
  }

  /** Runs the sign-in to its end, and then adds the provider, or gives the one there its new sign-in. */
  async #follow(running: Running, started: () => void, ctx: Ctx): Promise<void> {
    const { target, device, person } = running;
    const signIns = await signInsOf(ctx, person);
    // Any way the provider has: its question which one shows on the phone like any other.
    const attempt = await signIns.start({ flow: flowOf({ name: target.kind }), method: target.method, way: { kind: "ask" }, target: TARGET }, ctx);
    running.signIns = signIns;
    running.attempt = attempt;
    let seen = false;
    let unsafe = false;
    const last = until(
      signIns.attempt,
      (now) => {
        if (now?.attempt !== attempt) return seen || (now !== null && now.attempt > attempt);
        seen = true;
        unsafe = now.notices.some((notice) => (notice.type === "auth_url" && !isSafeAuthorizationUrl(notice.url)) || (notice.type === "device_code" && !isSafeAuthorizationUrl(notice.verificationUri)));
        return unsafe || now.status !== "working";
      },
      ctx,
    );
    last.catch(() => {});
    started();
    const now = await last;
    const drop = () => signIns.cancel({ attempt }, ctx).catch(() => {});
    if (running.result) return void (await drop());
    if (now?.attempt !== attempt) return running.end({ status: "cancelled", error: `Another sign-in was started in Pi Roam, so this one ended. ${nothing(target)}` });
    if (unsafe) {
      running.end({ status: "failed", error: `${target.name} named a sign-in page that isn't safe to open. ${nothing(target)}` });
      return void (await drop());
    }
    if (now.status === "ended") {
      const { said, detail } = now.failure;
      const isLate = said.kind === "known" && said.key === "expired";
      return running.end({ status: isLate ? "expired" : "failed", error: `${wordsOf(said, target.name)} ${nothing(target)}${detail ? `\n${cut(detail, 500)}` : ""}` });
    }
    // From here on it can't be canceled.
    running.adding = true;
    if (!(await this.#needs.alive(device, ctx))) {
      running.end({ status: "cancelled", error: `This device isn't paired any more. ${nothing(target)}` });
      return void (await drop());
    }
    try {
      const thing = target.thing === undefined ? await this.#add(target, attempt, ctx) : await this.#again(target, target.thing, attempt, ctx);
      if (thing === undefined) return running.end({ status: "failed", error: `Your role in ${target.place.title} doesn't let you do this any more. ${nothing(target)}` });
      await this.#listed(target.place.id as WorkspaceId, thing, ctx);
      running.end({ status: "completed" });
    } catch {
      running.end({ status: "failed", error: `Pi Roam didn't take this sign-in: something about it changed meanwhile, or your role in ${target.place.title} did. Look at the providers before you try again.` });
    } finally {
      // Spent by now, or of no use to anybody.
      await drop();
    }
  }

  async #add({ place, kind, name }: Target, attempt: AttemptId, ctx: Ctx): Promise<string | undefined> {
    const make = withTicks(await ctx.get(Workspace, { workspace: place.id as WorkspaceId }), "make");
    return make && (await make.makeThing({ kind, name, input: { attempt } }, ctx)).thing;
  }

  async #again({ place, kind, revision }: Target, thing: ThingId, attempt: AttemptId, ctx: Ctx): Promise<string | undefined> {
    const row = (await providersAt(place.id as WorkspaceId, ctx)).find((each) => each.thing === thing && each.kind === kind);
    const found = row && (await reach(row, this.#needs.kinds.value, place.id, ctx));
    if (found?.spread) throw new Error("one of its models has another address now");
    if (found?.target === undefined) return undefined;
    // Pi Roam takes it only while the settings are as they were: never for an address nobody saw.
    await found.again(attempt, revision);
    return thing;
  }

  /** Waits a moment for `thing` to be among the providers of new sessions: the app reads its models when it hears of the end. */
  async #listed(workspace: WorkspaceId, thing: string, ctx: Ctx): Promise<void> {
    const late = AbortSignal.timeout(LISTED_MS);
    await this.#needs
      .asServer(ctx)(async (root) => {
        const { providers } = await root.get(SessionModels, { workspace, agents: "new" });
        await until(providers, (now) => (now as readonly string[]).includes(thing), withAbortSignal(late, root));
      })
      .catch(() => {});
  }

  /** Hands `value` to the question `prompt`, and to that one alone. */
  async #answer(running: Running, prompt: unknown, value: unknown, ctx: Ctx): Promise<HttpResponse | JsonRecord> {
    const asked = running.result || running.adding ? null : this.#attemptOf(running)?.prompt;
    if (!asked || asked.prompt !== prompt) return refuse(409, "This question isn't asked any more. Look at the sign-in again.");
    if (typeof value !== "string" || value.length > ANSWER_MAX) return refuse(400, "This is too long, or no text. Nothing was sent on.");
    if (value.trim() === "" && asked.type !== "text") return refuse(400, "This needs an answer.");
    const sent = asked.type === "manual_code" && asked.returnTo ? asAddress(value, asked.returnTo) : asked.type === "text" ? value : value.trim();
    try {
      await running.signIns!.answer({ prompt: asked.prompt, value: sent }, ctx);
    } catch {
      // Whatever it says stays here: it was given what they typed.
      return refuse(409, "Pi Roam didn't take this answer. Look at the sign-in again.");
    }
    await this.#next(running, asked.prompt, ctx);
    return { flow: this.#view(running) };
  }

  async #cancel(running: Running, why: string): Promise<void> {
    if (running.adding) await running.over;
    if (running.result) return;
    running.end({ status: "cancelled", error: why });
    const { signIns, attempt, person } = running;
    if (signIns && attempt) await this.#needs.host.root(async (own) => (await signInsOf(own as Ctx, person)).cancel({ attempt }, own as Ctx), BACKGROUND_CONTEXT);
    running.stop.abort();
  }

  /** The attempt `running` is about, while Pi Roam has it working. */
  #attemptOf({ signIns, attempt }: Running): Extract<Attempt, { status: "working" }> | undefined {
    const now = signIns?.attempt.value;
    return now?.attempt === attempt && now?.status === "working" ? now : undefined;
  }

  /** Waits a moment for what comes after question `answered`, or for the end. */
  async #next(running: Running, answered: string | undefined, ctx: Ctx): Promise<void> {
    const own = withAbortSignal(AbortSignal.timeout(NEXT_MS), ctx) as Ctx;
    const comes = (now: Attempt | null) => {
      if (now?.attempt !== running.attempt || now?.status !== "working") return false;
      return now.prompt !== null ? now.prompt.prompt !== answered : now.notices.some(({ type }) => type === "device_code");
    };
    await Promise.race([awaitWithContext(running.over, own), until(running.signIns!.attempt, comes, own)]).catch(() => {});
  }

  /** The sign-in as the app's screen reads it: what to open, what is asked, how it ended. Never what was answered. */
  #view(running: Running): JsonRecord {
    const { id, target, startedAt, result, adding } = running;
    const base = {
      flowId: id, providerId: target.brand, flowType: "oauth", launchMode: "phone_browser",
      createdAt: startedAt, updatedAt: Math.max(Date.now(), startedAt + 1), expiresAt: startedAt + EXPIRES_MS,
    };
    if (result) return { ...base, ...result };
    if (adding) return { ...base, status: "awaiting_external", lastProgress: target.thing ? "Saving the new sign-in…" : `Adding ${target.name} to ${target.place.title}…` };
    const now = this.#attemptOf(running);
    if (now === undefined) return { ...base, status: "pending" };
    const code = now.notices.findLast((notice) => notice.type === "device_code");
    const page = now.notices.findLast((notice) => notice.type === "auth_url");
    const word = now.notices.findLast((notice) => notice.type === "progress" || notice.type === "info");
    const auth = code ? { url: code.verificationUri, instructions: `Enter code ${code.userCode}` } : page ? { url: page.url } : undefined;
    const safe = auth && isSafeAuthorizationUrl(auth.url) ? auth : undefined;
    const said = word && [wordsOf(word.said, target.name), ...(word.type === "info" ? (word.links ?? []).map(({ url, label }) => (label ? `${label}: ${url}` : url)) : [])].join("\n");
    const { prompt } = now;
    return {
      ...base,
      status: prompt === null ? (safe ? "awaiting_external" : "pending") : prompt.type === "manual_code" ? "awaiting_manual_code" : "awaiting_prompt",
      ...(safe ? { auth: safe } : {}),
      ...(said ? { lastProgress: said } : {}),
      ...(prompt
        ? {
            prompt: {
              id: prompt.prompt,
              // This Pi can't be where the phone's browser comes back to: the page it ends on can't load.
              message:
                prompt.type === "manual_code" && prompt.returnTo
                  ? messages.in(undefined).render(messages.message("pasteReturn", new URL(prompt.returnTo).host))
                  : wordsOf(prompt.said, target.name),
              ...(prompt.type !== "select" && prompt.placeholder ? { placeholder: prompt.placeholder } : {}),
              ...(prompt.type === "text" ? { allowEmpty: true } : {}),
              ...(prompt.type === "secret" ? { secret: true } : {}),
              ...(prompt.type === "select"
                ? { options: prompt.options.map(({ option, label, description }) => ({ id: option, label: [wordsOf(label, target.name), description].filter(Boolean).join(" · ") })) }
                : {}),
            },
          }
        : {}),
    };
  }
}

const nothing = ({ thing }: Pick<Target, "thing">) => (thing ? "Nothing was changed." : "Nothing was added.");

const same = (one: Target, other: Target) =>
  one.place.id === other.place.id && one.kind === other.kind && one.method === other.method && one.thing === other.thing && one.address === other.address;

/** Place `id` for whom is let in to it. */
async function placeAt(id: string, ctx: Ctx): Promise<Place> {
  const place = (await placesNow(ctx)).get(id);
  if (place === undefined || !place.here) throw new Gone();
  return { id: place.id, title: place.title };
}

/** The model providers at `workspace` and above it, as the person sees them. */
async function providersAt(workspace: WorkspaceId, ctx: Ctx): Promise<readonly ThingListRow[]> {
  const { list } = await ctx.get(ThingsList, { workspace, kind: ModelProvider.name, from: "" });
  return (await until(list, () => true, ctx)).rows;
}

/**
 * What the person pasted, as the address the flow waits for: people copy the whole address of the page that can't load, or
 * only the part with the code. As Pi Roam's own form reads it.
 */
function asAddress(pasted: string, returnTo: string): string {
  const value = pasted.trim();
  if (URL.canParse(value)) return value;
  const address = new URL(returnTo);
  if (value.includes("=")) {
    address.search = value.slice(value.indexOf("?") + 1);
    return address.href;
  }
  const [code = "", state] = value.split("#", 2);
  address.searchParams.set("code", code);
  if (state !== undefined) address.searchParams.set("state", state);
  return address.href;
}
