// Reads the providers' usage. Who may see one is asked of Pi Roam at every request, before anything kept here is looked at.

import {
  arr,
  awaitWithContext,
  BACKGROUND_CONTEXT,
  type Contract,
  type Ctx,
  callerKeyOf,
  type FacetHost,
  type InterfaceRef,
  method,
  type NativeWatchable,
  obj,
  PersonId,
  PI_WORKSPACE,
  type PiRoamPrincipal,
  PluginError,
  SelectionList,
  type ThingId,
  until,
  withAbortSignal,
} from "@earendil-works/pi-roam/v1";
import { ModelProvider, type ProviderConfigView, type SignInMethod } from "@earendil-works/pi-roam/v1/providers";
import { ServerRuntime, serveSelections, ThingKinds, Things } from "@earendil-works/pi-roam/v1/server";
import { placeOf } from "./address.ts";
import { type Reporter, Reporters } from "./contract.server.ts";
import { ProviderUsage, type Reading, type Usage } from "./contract.ts";
import { messages } from "./messages.ts";
import { usagePlugin } from "./plugin.ts";
import { plain, readingOf, refusalOf } from "./report.ts";
import { allAnswer, type Auth, digestOf, type Refused, requestsTo, within } from "./request.ts";

/** How long one provider may take, its sign-in included. */
const LIMIT_MS = 8_000;
/** How long the list of the providers may take. */
const LIST_MS = 5_000;
const CACHE_MS = 60_000;
/** An earlier reading older than this says nothing any more. */
const OLD_MS = 86_400_000;
/**
 * When a sign-in Pi Roam holds for ended is tried again: it may have been the network. After a try that fails Pi Roam
 * refuses everybody for two minutes, so this leaves chats time for tries of their own. Each failure doubles it.
 */
const RETRY_MS = 5 * 60_000;
const RETRY_MAX_MS = 4 * 3_600_000;
/** Pi Roam's own kinds that may take their address from the server's environment, which it doesn't say. */
const UNSAID_ADDRESS = new Set(["radius", "azure"]);

const EveryProvider = usagePlugin.selection("every-provider", { kinds: { implementing: ModelProvider }, depth: "everything", sort: [] });

export const Readings = usagePlugin.local("readings", { version: 1, params: {}, members: { read: method(obj({ person: PersonId }), arr(ProviderUsage)) } });

type Row = Omit<ProviderUsage, "usage">;
/** A provider as server code holds it. `config` only where its kind can be configured. */
type Held = InterfaceRef<typeof ModelProvider> & { readonly config?: NativeWatchable<ProviderConfigView> };

type Without = Extract<Usage, { reading: null }>["state"];
const without = (state: Without): Usage => ({ state, reading: null });

/** What Pi Roam says of a provider before its sign-in is asked for. */
type Found = {
  readonly type: string;
  readonly method: SignInMethod;
  /** Pi Roam holds its sign-in for ended. */
  readonly again: boolean;
  readonly address: Address;
};
/** What a provider is set to; `undefined`: nothing, so it goes to its own; `null`: nobody says. */
type Address = string | null | undefined;

const addressOf = async ({ config }: Held, ctx: Ctx): Promise<Address> => {
  if (config === undefined) return null;
  const { connection, models, modelOverrides } = await until(config, () => true, ctx);
  if (connection.baseUrl !== undefined) return connection.baseUrl;
  // Single models may go elsewhere.
  return [...models, ...Object.values(modelOverrides)].some(({ baseUrl }) => baseUrl !== undefined) ? null : undefined;
};

type Read = Exclude<Reporter["read"], string>;
/** What is kept of one provider, for one reporter: never its sign-in. */
type Slot = {
  readonly read: Read;
  /** The read under way, for all who ask meanwhile. */
  running?: Promise<Usage>;
  /** The reporter's call, until it ends: it may go on past its limit, and then no other is begun. */
  call?: Promise<unknown>;
  /** What the newest read came to, for a provider that was as `found` says. */
  last?: { readonly at: number; readonly found: string; readonly usage: Usage };
  /** The newest reading, and the digest of the sign-in it was read with. */
  good?: { readonly reading: Reading; readonly from: string };
  /** When a sign-in was last asked for and Pi Roam held it for ended, and how often in a row. */
  ended?: { readonly at: number; readonly times: number };
  /** Since when, for how long and for which sign-in the provider isn't asked, as it refused. */
  wait?: { readonly at: number; readonly ms: number; readonly from: string; readonly state: "refused" | "failed" };
  /** The single addresses that refused a sign-in, while others still answer it. */
  parts?: { readonly from: string; readonly refused: Refused };
};

export function serveReadings(host: FacetHost<PiRoamPrincipal>): void {
  serveSelections(host, [EveryProvider]);
  host.serve(Readings, (_params, self) => {
    const runtime = self.registry(ServerRuntime);
    const kinds = self.registry(ThingKinds);
    const reporters = self.registry(Reporters);
    const things = self.get(Things, {});
    const list = self.get(SelectionList, { screen: usagePlugin.id("readings"), selection: EveryProvider.name, workspace: PI_WORKSPACE });
    const providers = self.writable<readonly Row[] | undefined>(undefined);
    const slots = new Map<ThingId, Slot>();
    const life = self.open(async () => new AbortController(), (each) => each.abort());

    self.on(list.list, async ({ value }, ctx) => {
      // Roam gives a page of rows at a time.
      if (value.moreAfter) return void (await list.more(ctx));
      const rows = value.rows.map(({ row, name, parent, kind }) => ({ provider: row as ThingId, workspace: parent, kind, name }));
      for (const provider of slots.keys()) if (!rows.some((each) => each.provider === provider)) slots.delete(provider);
      providers.set(rows);
    });

    const mayManage = async ({ provider, workspace }: Row, person: PersonId, ctx: Ctx) =>
      (await things.answerOf({ workspace, thing: provider, callerKey: callerKeyOf({ kind: "person", person }) }, ctx))?.ticks.includes("manage") ?? false;

    /** Runs `work` as the server with provider `row` held by its kind's own contract, until `signal`. */
    const holding = async <T>({ provider, workspace, kind }: Row, signal: AbortSignal, work: (held: Held, ctx: Ctx) => Promise<T>): Promise<T> => {
      const context = withAbortSignal(AbortSignal.any([signal, life.value.signal]), BACKGROUND_CONTEXT);
      const contract = kinds.value.get(kind)?.value.contract as Contract | undefined;
      if (contract === undefined) throw new Error("usage: the provider's plugin is away");
      return awaitWithContext(runtime.value.host.root(async (ctx) => work((await ctx.get(contract, { workspace, thing: provider } as never)) as unknown as Held, ctx), context), context);
    };

    const read = async (row: Row, { method, again }: Found, reporter: Reporter, slot: Slot, signal: AbortSignal): Promise<Usage> => {
      /** The earlier reading, once it is known to be of the sign-in there is now. */
      let earlier: Reading | undefined;
      const failed = (state: "refused" | "failed" = "failed"): Usage => (within(earlier?.at, OLD_MS) ? { state: "old", reading: earlier! } : without(state));
      try {
        // Asking may renew a plan sign-in, and Pi Roam takes a renewal that finds no network for one that is refused.
        if (method === "oauth" && !(await allAnswer(reporter.signInHosts ?? [], signal))) return without(again ? "signInAgain" : "failed");
        // Asked for anew each time, as asking may renew it.
        const { auth: given, env, address } = await holding(row, signal, async (held, ctx) => {
          if (held.authorize === undefined) throw new Error("usage: Pi Roam gives no sign-in for it");
          const { auth, env } = await held.authorize({}, ctx);
          return { auth, env, address: auth.baseUrl ?? (await addressOf(held, ctx)) };
        });
        slot.ended = undefined;
        if (reporter.planOnly && method === "api_key") return without("payAsYouGo");
        if (address === null) return without("unknownAddress");
        const place = address === undefined ? "own" : placeOf(address, reporter.hosts);
        if (place !== "own") return without(place === "local" ? "local" : "otherAddress");
        // Settings that come with a sign-in may name another address, each provider's in a way of its own.
        if (Object.keys(env ?? {}).length > 0) return without("unknownAddress");
        const host = address === undefined ? reporter.hosts[0]! : new URL(address).hostname;
        const headers = Object.fromEntries(Object.entries(given.headers ?? {}).filter((each): each is [string, string] => each[1] !== null));
        const auth: Auth = { ...(given.apiKey === undefined ? {} : { apiKey: given.apiKey }), headers };
        if (!auth.apiKey && Object.keys(headers).length === 0) return without("needsSignIn");
        const from = digestOf(host, auth);
        if (slot.good?.from !== from) slot.good = undefined;
        earlier = slot.good?.reading;
        if (slot.call !== undefined) return failed();
        if (slot.wait?.from === from && within(slot.wait.at, slot.wait.ms)) return failed(slot.wait.state);
        if (slot.parts?.from !== from) slot.parts = { from, refused: new Map() };
        const { refused } = slot.parts;
        for (const [url, { at, ms }] of refused) if (!within(at, ms)) refused.delete(url);
        const ended = new AbortController();
        const context = withAbortSignal(AbortSignal.any([signal, life.value.signal]), BACKGROUND_CONTEXT);
        const request = requestsTo([host, ...(reporter.usageHosts?.[host] ?? [])], auth, AbortSignal.any([context.abortSignal!, ended.signal]), refused);
        const call = Promise.resolve().then(() => slot.read.call(reporter, { host, method, request, signal: context.abortSignal! }));
        slot.call = call;
        const over = () => {
          slot.call = undefined;
          ended.abort();
        };
        call.then(over, over);
        const answer = plain(await awaitWithContext(call, context));
        const at = Date.now() as Reading["at"];
        const refusal = refusalOf(answer, at);
        slot.wait = refusal && { at, from, ...refusal };
        if (refusal !== undefined) return failed(refusal.state);
        const reading = readingOf(answer, auth, at);
        slot.good = { reading, from };
        return { state: "ok", reading };
      } catch (error) {
        // Its text may hold the key: only Roam's own code for one case is looked at.
        if ((error as { code?: unknown } | null)?.code === "pi.providers.needs-model") {
          const kept = await things.keptOf({ thing: row.provider }, withAbortSignal(AbortSignal.timeout(1_000), BACKGROUND_CONTEXT)).catch(() => null);
          return without(kept === null ? "ownSettings" : "needsSignIn");
        }
        const ended = await holding(row, AbortSignal.timeout(1_000), async ({ info }, ctx) => (await until(info, () => true, ctx)).status === "signInAgain").catch(() => false);
        if (!ended) return failed();
        slot.ended = { at: Date.now(), times: (slot.ended?.times ?? 0) + 1 };
        return without("signInAgain");
      }
    };

    /** Its usage from the last minute, or from the read under way, or from a new one. */
    const recent = async (row: Row, is: Found, reporter: Reporter, slot: Slot, signal: AbortSignal, ctx: Ctx): Promise<Usage> => {
      const found = JSON.stringify(is);
      const { last } = slot;
      if (slot.running === undefined && last?.found === found && within(last.at, CACHE_MS)) return last.usage;
      slot.running ??= read(row, is, reporter, slot, signal).then((usage) => {
        slot.running = undefined;
        slot.last = { at: Date.now(), found, usage };
        return usage;
      });
      return awaitWithContext(slot.running, ctx);
    };

    const usageOf = async (row: Row, ctx: Ctx): Promise<Usage> => {
      const signal = AbortSignal.timeout(LIMIT_MS);
      let found: Found;
      try {
        found = await holding(row, signal, async (held, own) => {
          const { providerType, method, status } = await until(held.info, () => true, own);
          return { type: providerType, method, again: status === "signInAgain", address: await addressOf(held, own) };
        });
      } catch {
        return without("failed");
      }
      const reporter = reporters.value.get(found.type)?.value;
      // One nobody names yet may come with the sign-in.
      const place = typeof found.address === "string" ? placeOf(found.address, reporter?.hosts ?? []) : undefined;
      let slot = slots.get(row.provider);
      const { ended } = slot ?? {};
      const endedStill = found.again && ended !== undefined && within(ended.at, Math.min(RETRY_MAX_MS, RETRY_MS * 2 ** (ended.times - 1)));
      const unread = place === "local" ? "local" : reporter === undefined || (found.method === "oauth" && !reporter.signInHosts?.length) ? "noReporter" : place === "other" ? "otherAddress" : UNSAID_ADDRESS.has(found.type) ? "unknownAddress" : endedStill ? "signInAgain" : undefined;
      if (unread !== undefined || reporter === undefined) {
        if (slot !== undefined) slot.good = slot.last = undefined;
        return without(unread ?? "noReporter");
      }
      const { read } = reporter;
      if (typeof read === "string") return reporter.planOnly && found.method === "api_key" ? without("payAsYouGo") : { state: "ok", reading: { at: Date.now() as Reading["at"], windows: [], balance: null, note: read } };
      if (slot?.read !== read) slots.set(row.provider, (slot = { read }));
      const usage = await recent(row, found, reporter, slot, signal, ctx);
      // Its plugin may have gone meanwhile.
      return reporters.value.has(found.type) ? usage : without("noReporter");
    };

    /** The providers there are, which Pi Roam may take a moment to list after a start. */
    const listed = async (ctx: Ctx): Promise<readonly Row[]> => {
      const late = AbortSignal.timeout(LIST_MS);
      try {
        return (await until(providers, (rows) => rows !== undefined, withAbortSignal(AbortSignal.any([late, ...(ctx.abortSignal ? [ctx.abortSignal] : [])]), ctx)))!;
      } catch (error) {
        if (!late.aborted) throw error;
        throw new PluginError(usagePlugin.id("no-list"), "usage: Pi Roam didn't list the providers in time", { message: messages.message("noList") });
      }
    };

    return {
      read: async ({ person }, ctx) => {
        const all = await listed(ctx);
        const mine = async (rows: readonly Row[]) => {
          const may = await Promise.all(rows.map((row) => mayManage(row, person, ctx)));
          return rows.filter((_row, at) => may[at]);
        };
        const rows = await mine(all);
        const found = await Promise.all(rows.map(async (row): Promise<ProviderUsage> => ({ ...row, usage: await usageOf(row, ctx) })));
        // A read takes a while, and the right to it may have gone meanwhile.
        const still = new Set((await mine(rows)).map(({ provider }) => provider));
        return found.filter(({ provider }) => still.has(provider)).sort((a, b) => a.name.localeCompare(b.name) || (a.provider < b.provider ? -1 : 1));
      },
    };
  });
}
