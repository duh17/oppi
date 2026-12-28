// The Inbox part on Roam's server: the phone's Inbox page, alerts for a phone that is away, and sessions read on the
// phone read in Pi Roam. Each in an object of its own, so that one that fails takes nothing else down.

import { join } from "node:path";
import { type Ctx, contribute, type FacetHost, type PiRoamPrincipal, type SignInId } from "@earendil-works/pi-roam/v1";
import { Http, type HttpRequest, type HttpRoute, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { ensureIdentityMaterial, identityConfigForDataDir, type JsonRecord } from "../core/oppi.js";
import { Settings, type Trouble, Troubles } from "../pairing/settings.ts";
import { serverOf } from "../phone/defaults.ts";
import { Fingerprint } from "../phone/links.ts";
import { PairedPhones, PairingNews, PhoneCapabilities, PhoneSide } from "../phone/phones.ts";
import { BASE, oppiMobile } from "../plugin.ts";
import { Views } from "../contract.ts";
import { Chosen } from "../icons/chosen.ts";
import { Alerts, PACE } from "./alerts.ts";
import { notices } from "./notice-server.ts";
import { askers, AskersOf, composeAskers } from "./askers.ts";
import { inboxView } from "./pages.ts";
import { markReading } from "./reading.ts";
import { inboxOpen } from "./requests.ts";
import { AlertStore } from "./store.ts";

const REPORTER = oppiMobile.id("alerts");

/** Longer than a push waits for its relay (`relay-client.ts`). */
const RELAY_MS = 12_000;
/** How often to retry opening state while the Mac is locked (`EACCES`/`EPERM`). */
const RETRY_MS = 2_000;

const isLocked = (error: unknown) => {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  return code === "EACCES" || code === "EPERM";
};
const pause = (ms: number, signal: AbortSignal | undefined) =>
  new Promise<void>((resolve) => {
    if (signal?.aborted) return void resolve();
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", done);
      resolve();
    }, ms);
    const done = () => {
      clearTimeout(timer);
      resolve();
    };
    signal?.addEventListener("abort", done, { once: true });
  });

const signInOf = (ctx: Ctx) => (ctx.principal as { readonly signIn?: SignInId } | undefined)?.signIn;

export function inbox(host: FacetHost<PiRoamPrincipal>): void {
  /** The alerts while they run; how often each phone has the Inbox open. */
  const running: { alerts?: Alerts } = {};
  const opened = new Map<SignInId, number>();

  host.serve(AskersOf, { compose: composeAskers });
  contribute(host, oppiMobile.id("askers-now"), (own) => {
    const told = own.registry(AskersOf);
    askers.now = (request) => told.value(request);
    askers.starts = (...asked) => told.value.starts(...asked);
  });

  notices(host, () => running.alerts);
  inboxOpen.now = (signIn) => signIn !== undefined && opened.has(signIn as SignInId);

  contribute(host, oppiMobile.id("inbox"), (own) => {
    const icons = own.registry(Chosen);
    const fingerprint = own.registry(Fingerprint);
    const runtime = own.registry(ServerRuntime);
    const seen = (ctx: Ctx) => {
      const signIn = signInOf(ctx);
      if (signIn === undefined) return () => {};
      opened.set(signIn, (opened.get(signIn) ?? 0) + 1);
      return () => {
        const left = (opened.get(signIn) ?? 1) - 1;
        if (left > 0) opened.set(signIn, left);
        else opened.delete(signIn);
      };
    };
    own.contribute(Views, inboxView(() => running.alerts, () => icons.value, seen, (ctx) => serverOf(runtime.value)(ctx), () => fingerprint.value));
  });

  contribute(host, oppiMobile.id("reading"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const phones = own.registry(PairedPhones);
    const clock = own.writable<object>({});
    own.onLive((ctx) => markReading({ host: { root: (work, its, options) => runtime.value.host.root(work, its, options) }, phones, lookingMs: PACE.looking, clock }, ctx));
  });

  contribute(host, REPORTER, (own) => {
    const runtime = own.registry(ServerRuntime);
    const phones = own.registry(PairedPhones);
    const pairings = own.registry(PairingNews);
    const changed = own.writable<object>({});
    const capabilities = own.writable<JsonRecord>({});
    own.contribute(PhoneCapabilities, capabilities);
    const settings = own.registry(Settings);
    const trouble = own.writable<Trouble>({ part: "alerts", text: undefined });
    own.contribute(Troubles, trouble);
    let active: Alerts | undefined;
    let locked: string | undefined;
    let currentRelay: string | undefined;
    const openAlerts = (): Alerts | undefined => {
      if (active !== undefined) return active;
      const folder = join(runtime.value.dataDir, "oppi.mobile");
      const log = (words: string) => console.error(`oppi.mobile: ${words}`);
      try {
        const made = new Alerts({
          store: new AlertStore(join(folder, "alerts.json"), log),
          identity: ensureIdentityMaterial(identityConfigForDataDir(folder)),
          host: { root: (work, ctx, options) => runtime.value.host.root(work, ctx, options) },
          phones,
          pairings,
          changed,
          inboxOpen: (signIn) => opened.has(signIn),
          noticesPerHour: () => settings.value?.noticesPerHour ?? {},
          pace: PACE,
          log,
        });
        if (locked !== undefined) {
          locked = undefined;
          console.error("oppi.mobile: alerts state is readable again; resuming alerts.");
          trouble.set({ part: "alerts", text: locked });
        }
        active = made;
        running.alerts = made;
        made.setRelay(currentRelay);
        return made;
      } catch (error) {
        if (!isLocked(error)) throw error;
        if (locked === undefined) {
          locked = "Can't read alerts state or server identity (the Mac may be locked). Alerts will resume once readable.";
          console.error(`oppi.mobile: ${locked}`);
          trouble.set({ part: "alerts", text: locked });
        }
        return undefined;
      }
    };
    // Opened once the run before this one has closed: what that one still told is in the store.
    own.open(
      async () => {
        openAlerts();
        return {};
      },
      async () => {
        const made = active;
        if (made !== undefined && running.alerts === made) delete running.alerts;
        active = undefined;
        await made?.settled();
      },
      { closeTimeout: RELAY_MS },
    );
    own.on(settings, ({ value }) => {
      if (value === undefined) return;
      currentRelay = value.relay;
      active?.setRelay(currentRelay);
      capabilities.set(currentRelay ? { pushNotifications: { version: 1, relay: currentRelay } } : {});
    });
    own.onLive(async (ctx) => {
      while (!ctx.abortSignal?.aborted) {
        const made = openAlerts();
        if (made !== undefined) return void (await made.run(ctx));
        await pause(RETRY_MS, ctx.abortSignal);
      }
    });
    const body = async (request: HttpRequest) => ((await request.json()) ?? {}) as JsonRecord;
    const unavailable = () => ({ kind: "json" as const, status: 503, value: { error: locked ?? "Alerts are starting." } });
    const side = own.registry(PhoneSide);
    /** A route for a paired phone's own access alone, as all the app asks for. */
    const route =
      (answer: HttpRoute): HttpRoute =>
      async (request, ctx) =>
        side.value?.asks(request) ? answer(request, ctx) : { kind: "json", status: 401, value: { error: "Unauthorized" } };
    own.contribute(Http, {
      routes: {
        [`PUT ${BASE}/me/push-registration`]: route(async (request, ctx) => (await openAlerts()?.register(signInOf(ctx), await body(request), ctx)) ?? unavailable()),
        [`DELETE ${BASE}/me/push-registration`]: route(async (_request, ctx) => openAlerts()?.unregister(signInOf(ctx)) ?? unavailable()),
      },
    });
  });
}
