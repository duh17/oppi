// The Inbox part on Roam's server: the phone's Inbox page, alerts for a phone that is away, and sessions read on the
// phone read in Pi Roam. Each in an object of its own, so that one that fails takes nothing else down.

import { join } from "node:path";
import { type Ctx, contribute, type FacetHost, obj, opt, type PiRoamPrincipal, type SignInId, str } from "@earendil-works/pi-roam/v1";
import { ConfigFiles, configFile, defineConfigFile, Http, type HttpRequest, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { ensureIdentityMaterial, identityConfigForDataDir, type JsonRecord, parseRelayOrigin } from "../core/oppi.js";
import { serverOf } from "../phone/defaults.ts";
import { PhoneEntries } from "../phone/part-pages.ts";
import { PairedPhones, PairingNews, PhoneCapabilities } from "../phone/phones.ts";
import { BASE, oppiMobile } from "../plugin.ts";
import { Alerts, PACE } from "./alerts.ts";
import { inboxEntry } from "./pages.ts";
import { markReading } from "./reading.ts";
import { AlertStore } from "./store.ts";

const REPORTER = oppiMobile.id("alerts");
/** `oppi.mobile.alerts.json`: the push relay alerts go through, an https origin (http on this computer, to test). Without one, none are sent. */
const AlertsFile = defineConfigFile({
  name: "oppi.mobile.alerts.json",
  format: "jsonc",
  schema: obj({ relay: opt(str({ max: 1024, pattern: "^(https://[^/?#@\\s]+|http://(127\\.0\\.0\\.1|localhost)(:[0-9]+)?)/?$" })) }),
  display: { "/relay": "value" },
  reporters: [REPORTER],
});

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

  contribute(host, oppiMobile.id("inbox"), (own) => {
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
    own.contribute(PhoneEntries, inboxEntry(() => running.alerts, seen, (ctx) => serverOf(runtime.value)(ctx)));
  });

  contribute(host, oppiMobile.id("reading"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const phones = own.registry(PairedPhones);
    const clock = own.writable<object>({});
    own.onLive((ctx) => markReading({ host: { root: (work, its, options) => runtime.value.host.root(work, its, options) }, phones, lookingMs: PACE.looking, clock }, ctx));
  });

  // Not from the facet, which contributes one value to a registry, and the phone part gives its own file; nor from the
  // object below, which waits for it.
  contribute(host, oppiMobile.id("alerts-file"), (own) => own.contribute(ConfigFiles, [AlertsFile]));
  contribute(host, REPORTER, (own) => {
    const runtime = own.registry(ServerRuntime);
    const phones = own.registry(PairedPhones);
    const pairings = own.registry(PairingNews);
    const changed = own.writable<object>({});
    const capabilities = own.writable<JsonRecord>({});
    own.contribute(PhoneCapabilities, capabilities);
    const file = configFile(own, AlertsFile);
    const settings = own.follow(file.attach);
    let active: Alerts | undefined;
    let locked: string | undefined;
    let currentRelay: string | undefined;
    let generation: number | undefined;
    const report = () => {
      if (generation === undefined) return;
      file.report({ generation, reporter: REPORTER, entries: locked ? [{ at: "", status: "not-applied", text: locked }] : [] });
    };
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
          pace: PACE,
          log,
        });
        if (locked !== undefined) {
          locked = undefined;
          console.error("oppi.mobile: alerts state is readable again; resuming alerts.");
          report();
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
          report();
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
      const layer = value.layers.pi;
      const written = layer.kind === "read" ? layer.value.relay : layer.kind === "unreadable" ? layer.held?.value.relay : undefined;
      const relay = written === undefined ? undefined : parseRelayOrigin(written);
      generation = value.generation;
      currentRelay = relay?.ok ? relay.value : undefined;
      report();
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
    own.contribute(Http, {
      routes: {
        [`PUT ${BASE}/me/push-registration`]: async (request, ctx) => openAlerts()?.register(signInOf(ctx), await body(request)) ?? unavailable(),
        [`DELETE ${BASE}/me/push-registration`]: async (_request, ctx) => openAlerts()?.unregister(signInOf(ctx)) ?? unavailable(),
      },
    });
  });
}
