// The phone part on Roam's server: Oppi's client protocol under `BASE`, each request and socket acting as the person whose
// phone it is. What isn't served here answers 404, and `/server/info` tells the app which parts to hide.

import { randomBytes, randomInt, timingSafeEqual } from "node:crypto";
import { hostname } from "node:os";
import { join } from "node:path";
import {
  type Context,
  contribute,
  type Ctx,
  type FacetHost,
  type FacetSelf,
  type PiRoamPrincipal,
  reportError,
  type RequestId,
  type SignInId,
  TOKEN_PROTOCOL,
  until,
  untilAborted,
  uuidv7,
  withAbortSignal,
  withTicks,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import {
  Authenticators,
  Http,
  type HttpRequest,
  type HttpResponse,
  type HttpRoute,
  type HttpRouteOptions,
  People,
  raiseAsServer,
  RequestOutcomeOf,
  serveMarks,
  ServerRuntime,
  serveSelections,
  ThingKinds,
  Things,
  type WebSocketHandle,
} from "@earendil-works/pi-roam/v1/server";
import { MachineConnections } from "@earendil-works/pi-roam/v1/server/environments";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { type Admitted, AiSharingRequiredError, type ApprovalStatus, type DevicePublicKey, type Entry, type JsonRecord, oppiVersion, type PairingApproval, type PairingEvents, sharingRefusal, SourceRateLimiter } from "../core/oppi.js";
import { closeAsOwner } from "../inbox/requests.ts";
import { defaultsRoutes } from "./defaults.ts";
import { Devices, type Phone } from "./devices.ts";
import { Diagnostics } from "./diagnostics.ts";
import { inChat, refusal } from "../archived/chat.ts";
import { ask, openReader } from "../archived/reader.ts";
import { askedFile, askedFolder, AskedReads, namesAsked } from "../ask/files.ts";
import { Chosen } from "../icons/chosen.ts";
import { answerCard, cardsIn, cardsNow, sentAs } from "../inbox/asks.ts";
import { knownTo } from "../inbox/known.ts";
import { agentPicture, type Agents, agentsChanged, composeAgents, PhoneAgents, sentRows } from "./agents.ts";
import { approvalRoutes } from "./approvals.ts";
import { Challenges, signed } from "./challenges.ts";
import { type Computers, currentFile, currentFileMediaInfo, currentFileSidecars, FileReadLimiter, listContents } from "./browse.ts";
import { filePaths, messageParts } from "./composer.ts";
import { attachmentContent, consumeUploads, createUpload, mentionsOf, receiveUpload } from "./files.ts";
import { isGone, refused } from "./follow.ts";
import { gitFor } from "./git.ts";
import { Folders } from "./folders.ts";
import { chooseIcon, pictureOf } from "./icons.ts";
import { FROM, type Gate, isItemAddress, isPagePath, makeGate } from "./gate.ts";
import { composeDisplays, Displays, itemContent, ROAM_DISPLAYS } from "./items.ts";
import { Fingerprint, linkRoutes, originsOf } from "./links.ts";
import type { McpApps } from "../mcp-apps/server.ts";
import { mcpAppRoutes } from "./mcp-apps.ts";
import { type News, newDevicesView } from "./new-devices.ts";
import { ChatOffers, composeOffers, offerRoutes } from "./offers.ts";
import { madeRoutes } from "./made.ts";
import { type Kept, once } from "./once.ts";
import { outline } from "./outline.ts";
import { CHALLENGE_MS, cookieOf, GRACE_MS, linkPage, pageLines, Pages } from "./pages.ts";
import { PairDevice, sayYesOnly } from "./pair-request.ts";
import { serveModelList } from "./model-list.ts";
import { servePinStore } from "./pin-store.ts";
import { PinPlace, pinRoutes, PINS } from "./pins.ts";
import { ProviderSignIns } from "./provider-sign-in.ts";
import { DRAWS_ICONS, placesNow, Sessions, SessionsHere, SessionsWorking, sessionNow, sessionsNow, workspacesNow } from "./places.ts";
import { Checking } from "../pairing/reach.ts";
import { type PhoneSettings, Settings, type Trouble, Troubles } from "../pairing/settings.ts";
import { BASE, oppiMobile } from "../plugin.ts";
import { Views } from "../contract.ts";
import { skillFolders, textContent } from "./project-settings.ts";
import { answers, AppStreams, composeCapabilities, composePairings, composePhones, composeSide, composeStreams, type GateNow, type OpenSocket, PairedPhones, type PairedPhone, type Pairings, PairingNews, PhoneCapabilities, PhoneSide } from "./phones.ts";
import { composeSenders, PhoneSenders, pluginsOf } from "./plugin-senders.ts";
import { changeReview, followReview, reviewsHere } from "./review.ts";
import { answerRoute, composeRoutes, PhoneRoutes } from "./routes.ts";
import { type Screens, screensSocket } from "./screens.ts";
import { searchSessions } from "./search.ts";
import { allowed, answeringModels, archive, type AsServer, createSession, findModel, type Model, modelForNew, modelsIn, openSession, placeForNewSession, rename } from "./session.ts";
import { Shares } from "./share.ts";
import { requireAllowed, requireAnswerAllowed, serveRecipients, sharingOf } from "./sharing.ts";
import { appEvents, renewalOf, sendFrame, SESSION_COMMANDS, sessionSocket } from "./socket.ts";
import { manyOrInSkill, namedOrInSkill, readFull } from "./skill-files.ts";
import { subagentsView } from "./subagents.ts";
import { mended } from "./text.ts";
import { sessionChanges, sessionDiff } from "./touched.ts";
import { usageNow } from "./usage.ts";
import { composeViews, listed, viewsFor, viewsNow } from "./views.ts";
import { addFile, prepareAdd, saveText, WRITING } from "./write.ts";
import { writtenOnPhone } from "./writing.ts";

/** Oppi's HTTP protocol, as its server says it in `/health`. */
const PROTOCOL = 2;
const REPORTER = oppiMobile.id("app");
/** The provider name of a phone's Roam sign-in. */
const PROVIDER = "oppi.mobile";

/** Tries to pair from one address in a minute, right or wrong. */
const PAIRS_A_MINUTE = 10;
const PAIRS_GLOBAL_A_MINUTE = 40;
/** Auth challenges from one address in a minute, matching Oppi's ordinary server. */
const CHALLENGES_A_MINUTE = 8;
/** Requests taken back from one address in a minute, right or wrong. */
const CANCELS_A_MINUTE = 10;
const MINUTE_MS = 60_000;
const DAY_MS = 24 * 60 * MINUTE_MS;

/** The header that marks a request as come by the gate, with a secret of this run. */
const MARK = "x-forwarded-oppi-gate";
/** How long the gate waits before it tries its port again while another program has it. */
const AGAIN_MS = 3_000;
/** The gate as Roam names it in the provenance of a request so marked. */
const GATE_RELAY = oppiMobile.id("gate");

/** The address phones load Roam's own pages at; undefined while those are off. */
const pagesOf = (now: PhoneSettings | undefined): string | undefined => (now?.address && now.pages ? new URL(now.address.url).origin : undefined);

/** What became of a device that waited. */
type Settled = Parameters<PairingEvents["emitPairingApprovalSettled"]>[1];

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

const json = (value: unknown, status = 200): HttpResponse => ({ kind: "json", status, value: value as never });
const whole = (answer: HttpResponse): HttpResponse => (answer.kind === "json" ? { ...answer, value: mended(answer.value) } : answer);
const failed = (status: number, error: string): HttpResponse => json({ error }, status);
const said = (error: unknown) => (error instanceof Error ? error.message : String(error));
/** A socket's close takes at most 123 bytes of words, and throws at more. */
const closeReason = (error: unknown) => Buffer.from(said(error)).subarray(0, 120).toString().replace(/\uFFFD$/, "");
const bodyOf = async (request: HttpRequest) => ((await request.json()) ?? {}) as JsonRecord;

/** The place a request names. */
const placeIn = ({ params }: HttpRequest) => (params.workspace ?? "") as WorkspaceId;
/** The access token a request carries. */
const tokenOf = (request: HttpRequest) => /^Bearer (at_\S+)$/.exec(request.headers.get("authorization") ?? "")?.[1];
/** The token of Roam's own page: a bearer token, or its link's second subprotocol. */
const pageTokenOf = (request: HttpRequest) =>
  /^Bearer (\S+)$/.exec(request.headers.get("authorization") ?? "")?.[1] ??
  request.headers
    .get("sec-websocket-protocol")
    ?.split(/, */)
    .find((each) => each.startsWith(TOKEN_PROTOCOL))
    ?.slice(TOKEN_PROTOCOL.length);

/** Paths the app may still ask for, by why there is nothing. */
const NOT_SERVED: Readonly<Record<string, readonly string[]>> = {
  "Pi Roam doesn't serve computer-wide files here. Open them in Pi Roam on your computer.": ["/host/contents/*"],
  "Manage paired devices in Pi Roam on your computer under Your settings → Sign-ins and security.": ["/auth/devices"],
};

type Answer = (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord | undefined>;

/** Grace period after a polite close frame before forcibly terminating an unresponsive revoked/expired socket. */
const CLOSE_GRACE_MS = 1_000;

/** Closes a socket politely, then forcibly terminates it after `graceMs` if the peer ignores the close frame. */
export function closeSocket(
  handle: Pick<WebSocketHandle, "close" | "terminate" | "once" | "readyState" | "CLOSED">,
  code: number,
  reason: string,
  graceMs = CLOSE_GRACE_MS,
): void {
  handle.close(code, reason);
  if (handle.readyState === handle.CLOSED) return;
  const force = setTimeout(() => {
    if (handle.readyState !== handle.CLOSED) handle.terminate();
  }, graceMs);
  force.unref?.();
  handle.once("close", () => clearTimeout(force));
}

/** The part's one entry. It only declares: what can fail runs in an object of its own (`contribute`) and fails alone. `fileReads`: how many files one phone may read at a time; `mcp`: the views of MCP servers' tools. */
export function phone(host: FacetHost<PiRoamPrincipal>, self: FacetSelf, fileReads: FileReadLimiter, mcp: McpApps): void {
  serveSelections(host, [Sessions, SessionsHere, SessionsWorking]);
  serveMarks(host, [PinPlace]);
  servePinStore(host);
  serveModelList(host);
  host.serve(Displays, { compose: composeDisplays });
  self.contribute(Displays, ROAM_DISPLAYS);
  host.serve(Views, { compose: composeViews });
  host.serve(Fingerprint, { compose: (table) => table[0]?.value });
  host.serve(PairedPhones, { compose: composePhones });
  host.serve(PhoneCapabilities, { compose: composeCapabilities });
  host.serve(PhoneRoutes, { compose: composeRoutes });
  host.serve(PhoneSenders, { compose: composeSenders });
  host.serve(PhoneAgents, { compose: composeAgents });
  host.serve(ChatOffers, { compose: composeOffers });
  host.serve(AppStreams, { compose: composeStreams });
  host.serve(PairingNews, { compose: composePairings });
  host.serve(PhoneSide, { compose: composeSide });
  serveRecipients(host);
  const running: { news?: News } = {};
  contribute(host, oppiMobile.id("new-devices"), (own) => own.contribute(Views, newDevicesView(() => running.news)));
  contribute(host, oppiMobile.id("subagents"), (own) => {
    const fingerprint = own.registry(Fingerprint);
    own.contribute(Views, subagentsView(() => fingerprint.value));
  });
  contribute(host, REPORTER, (own) => {
    const runtime = own.registry(ServerRuntime);
    const people = own.get(People, {});
    const signIns = own.get(SignIns, {});
    const settings = own.registry(Settings);
    let locked: string | undefined;
    const trouble = own.writable<Trouble>({ part: "app", text: undefined });
    own.contribute(Troubles, trouble);
    /** The app event streams phones have open. */
    const apps = new Set<WebSocketHandle>();
    const tellApps = (event: JsonRecord) => {
      for (const app of apps) sendFrame(app, { ...event, emittedAt: Date.now() });
    };
    /** Asks the owner at the desktop too, whose phones may all be lost; undefined while this part isn't running. */
    let askDesktop: ((approval: PairingApproval) => void) | undefined;
    /** The open request about each device that waits, by its approval. */
    const asked = new Map<string, RequestId>();
    /** Tells that request what became of the device, by its approval: a paired phone answered, or the device itself gave up. */
    const settled = new Map<string, (outcome: Settled) => void>();
    let reconcileMissing: (() => Promise<void>) | undefined;
    let devices: Devices | undefined;
    const fingerprint = own.writable<string | undefined>(undefined);
    own.contribute(Fingerprint, fingerprint);
    /** The parts of this plugin that hear what the app's event stream does (`PhoneSide`). */
    const listeners = new Set<(event: JsonRecord) => void>();
    /** The devices that wait and show their code themselves, by the words of where they come from. */
    const showCode = new Set<string>();
    /** `approval` as phones and the owner's page hear of it: `showsCode`, whether the waiting device shows its code. */
    const withShows = (approval: PairingApproval) => ({ ...approval, showsCode: showCode.has(approval.source ?? "") });
    const loadDevices = (): Devices | undefined => {
      if (devices !== undefined) return devices;
      try {
        devices = new Devices(join(runtime.value.dataDir, "oppi.mobile"), {
          events: {
            emitPairingApprovalRequested: (approval) => {
              tellPairings({ type: "pairing_approval_requested", approval: withShows(approval) });
              askDesktop?.(approval);
            },
            emitPairingApprovalSettled: (approvalId, outcome) => {
              const waiting = new Set(devices?.pairing.list().map(({ source }) => source));
              for (const source of showCode) if (!waiting.has(source)) showCode.delete(source);
              tellPairings({ type: "pairing_approval_settled", approvalId, outcome });
              settled.get(approvalId)?.(outcome);
            },
          },
          log: (words) => console.error(`oppi.mobile: ${words}`),
        });
        fingerprint.set(devices.identity.fingerprint);
        if (locked !== undefined) {
          locked = undefined;
          console.error("oppi.mobile: paired devices file is readable again; phone access resumed.");
          trouble.set({ part: "app", text: locked });
          tellPhones();
          tellPairings();
          void reconcileMissing?.();
        }
        return devices;
      } catch (error) {
        if (!isLocked(error)) throw error;
        if (locked === undefined) {
          locked = "Can't read paired devices or server identity (the Mac may be locked). Phone access will resume once readable.";
          console.error(`oppi.mobile: ${locked}`);
          trouble.set({ part: "app", text: locked });
        }
        return undefined;
      }
    };
    loadDevices();
    const diagnostics = new Diagnostics(join(runtime.value.dataDir, "oppi.mobile"), (words) => console.error(`oppi.mobile: ${words}`));
    own.onLive(async (ctx) => {
      diagnostics.prune();
      // Kept no longer once the app sends none any more, too.
      const pruning = setInterval(() => diagnostics.prune(), DAY_MS);
      try {
        await untilAborted(ctx);
      } finally {
        clearInterval(pruning);
      }
    });
    const pairingsNow = (): Pairings => ({ waiting: devices?.pairing.list() ?? [], paired: devices?.newly() ?? [], approving: devices?.approving() ?? [] });
    const pairings = own.writable(pairingsNow());
    own.contribute(PairingNews, pairings);
    /** After a change of the devices that wait or are paired. The app reads its sidebar again at `features_changed`. */
    const tellPairings = (event: JsonRecord = { type: "features_changed" }) => {
      try {
        pairings.set(pairingsNow());
        tellApps(event);
        for (const listener of listeners) listener(event);
      } catch {
        // This part has ended, and a timer's last word came after it: thrown on, it would end Roam.
      }
    };
    const phoneOf = (signIn: SignInId | undefined) => (signIn && devices?.bySignIn().get(signIn)) ?? "";
    running.news = {
      changed: pairings,
      unseen: (signIn) => devices?.unseen(phoneOf(signIn)) ?? [],
      seen: (signIn, at) => {
        devices?.see(phoneOf(signIn), at);
        tellPairings();
      },
    };
    const epoch = `roam-${uuidv7()}`;
    const shares = new Shares(() => runtime.value.host);
    const startedAt = Date.now();
    const sockets = new Map<SignInId, Set<WebSocketHandle>>();
    const pages = new Pages();
    /** The pages phones asked to open, each by the nonce to sign for it. */
    const pageChallenges = new Challenges<string>(CHALLENGE_MS);
    /** The sign-ins to model providers phones have running; undefined while this part starts. */
    let providerSignIns: ProviderSignIns | undefined;
    let pagesOrigin: string | undefined;
    const mark = randomBytes(32).toString("hex");
    // Also once somebody has a view they hadn't, or the reverse.
    const views = viewsNow(own.registry(Views), runtime, () => tellApps({ type: "features_changed" }));
    const others = own.registry(PhoneRoutes);
    const offers = own.registry(ChatOffers);
    const icons = own.registry(Chosen);
    const saved = own.registry(PhoneAgents);
    const agents: Agents = { host: { root: (work, ctx, options) => runtime.value.host.root(work, ctx, options) }, given: () => saved.value };
    own.on(saved, agentsChanged);
    let told = "";
    own.on(others, ({ value: { features } }) => {
      const now = [...features].join();
      if (now === told) return;
      told = now;
      // An open app reads again which parts it has to show.
      tellApps({ type: "features_changed" });
    });
    const capabilities = own.registry(PhoneCapabilities);
    let offered = "";
    own.on(capabilities, ({ value }) => {
      const now = JSON.stringify(value);
      if (now === offered) return;
      offered = now;
      // What it can use, such as projects' icons, which can be switched off.
      tellApps({ type: "features_changed" });
    });
    let stood = "";
    own.on(own.registry(Views), () => {
      const now = JSON.stringify([...views.value.values()].map(({ places, live, isFor, ...view }) => ({ ...view, places: [...places], live: live !== undefined, isFor: isFor !== undefined })));
      if (now === stood) return;
      stood = now;
      // An open chat's menu, the sidebar.
      tellApps({ type: "features_changed" });
    });
    let address: string | undefined;
    own.on(settings, ({ value }) => {
      // `things.origins` names it.
      if (value?.address?.url !== address) tellApps({ type: "features_changed" });
      address = value?.address?.url;
    });
    const streams = own.registry(AppStreams);
    /** The sockets phones have open, for the other parts (`PairedPhones`). */
    const showing = new Map<OpenSocket, string>();
    const phonesNow = (): readonly PairedPhone[] | undefined =>
      devices === undefined
        ? undefined
        : devices.paired().map((phone) => ({ ...phone, open: [...showing].flatMap(([socket, device]) => (device === phone.device ? [socket] : [])) }));
    const pairedPhones = own.writable(phonesNow());
    own.contribute(PairedPhones, pairedPhones);
    const tellPhones = () => {
      try {
        pairedPhones.set(phonesNow());
      } catch {
        // This part has ended, and a socket's last event came after it: thrown on, it would end Roam.
      }
    };
    own.onLive(async (ctx) => {
      while (devices === undefined && !ctx.abortSignal?.aborted) {
        if (loadDevices() !== undefined) break;
        await pause(2_000, ctx.abortSignal);
      }
    });
    const screens: Screens = {
      kinds: own.registry(ThingKinds),
      displays: own.registry(Displays),
      icons,
      settings,
      webPages: () => pagesOf(settings.value) !== undefined,
      host: { root: (work, ctx, options) => runtime.value.host.root(work, ctx, options) },
      views,
      server: () => devices?.identity.fingerprint,
      local: () => localMachine(),
    };
    const plugins = pluginsOf(runtime, own.registry(PhoneSenders), screens, mcp);

    /** Whether the Roam sign-in behind paired phone `device` still exists, read from Roam at the moment of asking. */
    const alive = async (device: string, ctx: Context) => {
      const { items } = await signIns.rows.ofIdentity.page({ provider: PROVIDER, subject: device }, 1, ctx);
      return items.length > 0;
    };
    /** Unpairs phone `device` and closes what it has open. */
    const endPhone = (device: string) => {
      const store = loadDevices();
      if (store === undefined) return;
      const signIn = store.phone(device)?.signIn;
      // First the sockets: a failed write of the phone's end must not keep them open.
      for (const socket of (signIn && sockets.get(signIn)) ?? []) closeSocket(socket, 4001, "auth_expired");
      if (signIn) git.end(signIn);
      pages.end(device);
      providerSignIns?.end(device);
      store.revoke(device, tellPhones);
      // Roam tells no plugin that it is being removed: with the last phone goes what they sent.
      if (store.paired().length === 0) diagnostics.clear();
    };
    // Ending a phone's sign-in in Roam unpairs it: Roam closes only its own page's links. Every request reads the sign-in
    // itself (`Authenticators` below); this closes the sockets already open, which else end with their token.
    const phones = own.list("phones", [[signIns.rows.ofProvider, { provider: PROVIDER }]], { first: 500 });
    own.onLive(async (ctx) => {
      const watch = await phones.value.watch(ctx);
      const endMissing = async (rows: readonly { readonly signIn: SignInId }[]) => {
        const store = loadDevices();
        if (store === undefined) return;
        const listed = new Set(rows.map((row) => row.signIn));
        // The list may lag a phone just paired, or stop at its page: the sign-in itself decides.
        for (const [signIn, device] of store.bySignIn()) {
          try {
            if (!listed.has(signIn) && !(await alive(device, ctx))) endPhone(device);
          } catch (error) {
            // Thrown on, it would end the watch, and no later ending would be seen.
            reportError("oppi.mobile: ending a phone", error, ctx);
          }
        }
      };
      reconcileMissing = () => endMissing(watch.value.rows);
      watch.start(async (call) => {
        if (call.kind === "value") await endMissing(call.value.rows);
      });
      await endMissing(watch.value.rows);
      try {
        await untilAborted(ctx);
      } finally {
        reconcileMissing = undefined;
        await watch.stop();
      }
    });

    /** This part's own time, while it runs. */
    let live: Ctx | undefined;
    own.onLive(async (ctx) => {
      live = ctx;
      try {
        await untilAborted(ctx);
      } finally {
        live = undefined;
      }
    });
    /**
     * Runs `work` to its end, whoever hangs up: cut off with its request, the making or ending of a Roam sign-in would leave
     * one in the list that belongs to no phone.
     */
    const toItsEnd = <T>(work: (root: Ctx) => Promise<T>, ctx: Context): Promise<T> => runtime.value.host.root((root) => work(root as Ctx), live ?? ctx);
    /** Unpairs phone `device`, its Roam sign-in with it. */
    const unpair = async (device: string, ctx: Context) => {
      const phone = loadDevices()?.phone(device);
      if (phone === undefined) return;
      endPhone(device);
      await toItsEnd((root) => signIns.revoke({ person: phone.person as never, signIn: phone.signIn }, root), ctx);
    };
    /** Unpairs phone `device` when it was away too long. */
    const endUnused = async (device: string, ctx: Ctx) => {
      if (loadDevices()?.unused(device)) await unpair(device, ctx);
    };

    own.contribute(Authenticators, async (request: HttpRequest, ctx: Context) => {
      const store = loadDevices();
      if (store === undefined) return undefined;
      const access = request.path.startsWith(`${BASE}/`) ? store.access(tokenOf(request)) : undefined;
      // A page's token counts only for what Roam's page asks for, never on a path of ours, and only by the gate, which asks
      // for its cookie too and closes what it opened: Roam may answer at other addresses.
      const { provenance } = request;
      const gated = provenance.kind === "relayed" && provenance.relay === GATE_RELAY;
      const page = gated && isPagePath(request.path, BASE) ? pages.byToken(pageTokenOf(request) ?? "") : undefined;
      const device = access?.device ?? page?.device;
      const phone = device === undefined ? undefined : store.phone(device);
      if (device === undefined || phone === undefined || !(await alive(device, ctx))) return undefined;
      if (access !== undefined) pages.seen(device, access.expiresAt);
      return { kind: "person" as const, person: phone.person, name: phone.name, signIn: phone.signIn };
    });
    /** A phone's route: no other Roam sign-in gets in by it, and refusals come back in words the app shows. */
    const route =
      (answer: Answer): HttpRoute =>
      async (request, ctx) => {
        const store = loadDevices();
        if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
        if (store.access(tokenOf(request)) === undefined) return failed(401, "Unauthorized");
        try {
          const value = await answer(request, ctx);
          if (value === undefined) return failed(404, "Not found");
          return whole(typeof value.kind === "string" ? (value as HttpResponse) : json(value));
        } catch (error) {
          if (error instanceof AiSharingRequiredError) return json(sharingRefusal(error), 409);
          // Somebody else changed it first: the app tells that apart from any other refusal.
          const { code } = error as { code?: unknown };
          if (typeof code === "string" && code.endsWith("_VERSION_CONFLICT")) return json({ error: said(error), code }, 409);
          if (!isGone(error) && !refused(error)) return whole(failed(400, said(error)));
          // What would change an archived chat says why it can't.
          const words = request.method === "GET" || !request.params.session ? undefined : await refusal(ctx, request.params.session);
          return words === undefined ? failed(404, "Not found") : failed(400, words);
        }
      };

    const gateNow = own.writable<GateNow | undefined>(undefined);
    const devicesNow = () => {
      const store = loadDevices();
      if (store === undefined) throw new Error(locked ?? "Can't read paired devices right now.");
      return store;
    };
    own.contribute(PhoneSide, {
      gate: gateNow,
      waiting: () => (devices?.pairing.list() ?? []).map(withShows),
      asked: (approval) => asked.get(approval),
      everPaired: () => devicesNow().everPaired,
      server: () => loadDevices()?.identity.fingerprint,
      asks: (request) => loadDevices()?.access(tokenOf(request)) !== undefined,
      invite: (at) => devicesNow().invite(at, "Pi Roam"),
      hear: (listener) => {
        listeners.add(listener);
        return () => void listeners.delete(listener);
      },
    });

    const asServer =
      (ctx: Ctx): AsServer =>
      (work) =>
        runtime.value.host.root((root) => work(root as Ctx), ctx) as never;
    /**
     * Whether `ctx` acts as the person whose computer this is, whom Pi Roam named at its first start and never changes. Not
     * by the owner flag, which they can give to others: the app says that diagnostics go only to the person's own server.
     */
    const atHome = async (ctx: Ctx) => {
      const { principal } = ctx;
      return principal?.kind === "person" && principal.person === (await asServer(ctx)(async (root) => (await root.get(Things, {})).owner({}, root)));
    };
    own.onLive(async (ctx) => {
      const ask = async (approval: PairingApproval, elsewhere: Promise<Settled>, root: Ctx) => {
        const things = await root.get(Things, {});
        const [pi, person] = await Promise.all([things.pi({}, root), things.owner({}, root)]);
        const { request } = await raiseAsServer(
          things,
          PairDevice,
          {
            workspace: pi,
            input: { device: approval.deviceName, from: approval.source ?? "" },
            why: `It has an invite of this Pi. ${sayYesOnly(approval.source, showCode.has(approval.source ?? ""))} It can then do what you can do in Pi Roam. One of your paired devices can say yes too.`,
            by: { kind: "plugin", plugin: "oppi.mobile" as never, name: "Oppi" },
            to: [person],
          },
          root,
        );
        asked.set(approval.id, request);
        const { outcome } = await root.get(RequestOutcomeOf, { request });
        const stop = new AbortController();
        const here = until(outcome, (now) => now.kind !== "open", withAbortSignal(stop.signal, root) as Ctx);
        // Its end by `stop` is no trouble.
        here.catch(() => {});
        const first = await Promise.race([here, elsewhere]).finally(() => {
          asked.delete(approval.id);
          stop.abort();
        });
        if (typeof first === "object") {
          // A yes or no here is the only thing that is ever done from this request.
          if (first.kind === "resolved") devices?.approveAtDesktop(approval);
          else if (first.kind === "declined") devices?.pairing.deny(approval.id, "desktop");
        } else if (first === "approved") await closeAsOwner(runtime.value.host, request, { answer: {} }, root);
        else if (first === "denied") await closeAsOwner(runtime.value.host, request, { why: "Declined on a paired device." }, root);
        // One that ran out runs out in Roam as well.
        else if (Date.now() < approval.expiresAt) await closeAsOwner(runtime.value.host, request, { why: "The device stopped asking." }, root);
      };
      askDesktop = (approval) => {
        // From here on, not from when the request stands: the device can be settled before that.
        const { promise, resolve } = Promise.withResolvers<Settled>();
        settled.set(approval.id, resolve);
        void runtime.value.host
          .root((root) => ask(approval, promise, root as Ctx), ctx)
          .catch((error: unknown) => {
            if (!ctx.abortSignal?.aborted) reportError("oppi.mobile: asking about a device at the desktop", error, ctx);
          })
          .finally(() => settled.delete(approval.id));
      };
      try {
        await untilAborted(ctx);
      } finally {
        askDesktop = undefined;
        devices?.dispose();
      }
    });

    own.onLive(async (ctx) => {
      const close = openReader(runtime.value.dataDir);
      try {
        await untilAborted(ctx);
      } finally {
        close();
      }
    });
    const port = () => {
      const listening = runtime.value.listening();
      if (listening === undefined) throw new Error("Pi Roam isn't listening yet.");
      return listening.port;
    };
    // The gate, open while the plugin serves and phones have an address, or the owner's page tries one (`pairing/reach.ts`);
    // a change of its port moves it.
    const checking = own.registry(Checking);
    own.onLive(async (ctx) => {
      const gatePages = { session: (cookie: string | undefined) => pages.byCookie(cookie), mark: [MARK, mark] as const };
      let open: { readonly port: number; readonly gate: Gate } | undefined;
      let saved = false;
      /** The port that another program has, from when that was said until ours is open there or wanted no more. */
      let taken: number | undefined;
      let again: NodeJS.Timeout | undefined;
      const start = (wanted: number) => {
        const gate = makeGate(BASE, port, () => (pagesOrigin === undefined ? undefined : gatePages), () => saved);
        gate.server.on("error", (error: NodeJS.ErrnoException) => {
          const isTaken = error.code === "EADDRINUSE";
          if (!isTaken || taken !== wanted) reportError(`oppi.mobile: port ${wanted}`, error, ctx);
          // A passing trouble, as with too many open files, leaves it listening: closed for that, it would cut off every phone.
          if (open?.gate !== gate || gate.server.listening) return;
          gate.close();
          open = undefined;
          gateNow.set({ port: wanted, open: false });
          // Phones know this port and no other, so ours waits for it. Any other trouble is tried again at the next change, and
          // when the page asks.
          taken = isTaken ? wanted : undefined;
          if (isTaken) again = setTimeout(() => start(wanted), AGAIN_MS);
        });
        gate.server.on("listening", () => {
          if (open?.gate !== gate) return;
          if (taken === wanted) console.error(`oppi.mobile: port ${wanted} is free again; phones can come in.`);
          taken = undefined;
          gateNow.set({ port: wanted, open: true });
        });
        open = { port: wanted, gate };
        gate.server.listen(wanted, "127.0.0.1");
      };
      const place = () => {
        const now = settings.value;
        // Not known for the moment: what is open stays so.
        if (now === undefined) return;
        saved = now.address !== undefined;
        const origin = pagesOf(now);
        if (origin !== pagesOrigin) {
          pages.end();
          pageChallenges.clear();
        }
        pagesOrigin = origin;
        const wanted = saved || checking.value ? now.port : undefined;
        if (open !== undefined && open.port === wanted) return;
        clearTimeout(again);
        open?.gate.close();
        open = undefined;
        // Of one still taken the page goes on saying so.
        if (wanted === undefined || taken !== wanted) {
          taken = undefined;
          gateNow.set(undefined);
        }
        if (wanted !== undefined) start(wanted);
      };
      const watches = await Promise.all([settings.watch(ctx), checking.watch(ctx)]);
      for (const watch of watches) watch.start(async (call) => void (call.kind === "value" && place()));
      place();
      try {
        await untilAborted(ctx);
      } finally {
        for (const watch of watches) await watch.stop();
        clearTimeout(again);
        open?.gate.close();
        open = undefined;
        pages.end();
      }
    });
    /**
     * A phone's socket. It lives as long as the access token it opened with, and `GRACE_MS` more; the app sends a newer
     * token before that (`auth_renew`). It closes at once when the phone's sign-in ends.
     */
    const socket =
      (serve: (socket: WebSocketHandle, request: HttpRequest, ctx: Ctx) => Promise<void>) =>
      async (handle: WebSocketHandle, request: HttpRequest, ctx: Ctx) => {
        const store = loadDevices();
        const access = store?.access(tokenOf(request));
        const signIn = access && store?.phone(access.device)?.signIn;
        if (store === undefined || access === undefined || signIn === undefined) return closeSocket(handle, 4001, "auth_expired");
        const expire = (expiresAt: number) =>
          setTimeout(() => closeSocket(handle, 4001, "auth_expired"), expiresAt + GRACE_MS - Date.now());
        let deadline = expire(access.expiresAt);
        const open = sockets.get(signIn) ?? new Set();
        sockets.set(signIn, open.add(handle));
        const { session } = request.params;
        const shown: OpenSocket = { ...(session ? { session } : {}), answers: () => answers(handle) };
        showing.set(shown, access.device);
        tellPhones();
        handle.once("close", () => {
          clearTimeout(deadline);
          showing.delete(shown);
          tellPhones();
          open.delete(handle);
          if (open.size === 0) sockets.delete(signIn);
        });
        /** Moves the deadline to a newer token's, while the phone's sign-in still exists. */
        const renew = async (token: string) => {
          const next = store.access(token);
          if (next?.device !== access.device || !(await alive(access.device, ctx))) return undefined;
          pages.seen(next.device, next.expiresAt);
          clearTimeout(deadline);
          if (handle.readyState === handle.OPEN) deadline = expire(next.expiresAt);
          return next.expiresAt;
        };
        handle.on("message", (raw: unknown) => {
          const token = renewalOf(raw);
          if (token === undefined || handle.readyState !== handle.OPEN) return;
          // Caught whole: what this listener throws would end Roam.
          renew(token)
            .catch((error: unknown) => void reportError("oppi.mobile: renewing a socket", error, ctx))
            .then((expiresAt) => {
              const answer = expiresAt === undefined ? { ok: false, reason: "unknown_token" } : { ok: true, expiresAt };
              sendFrame(handle, { type: "auth_renew_result", ...answer });
            })
            .catch(() => {});
        });
        try {
          await serve(handle, request, ctx);
        } catch (error) {
          if (isGone(error) || refused(error)) return handle.close(4004, closeReason(error));
          reportError("oppi.mobile: a socket", error, ctx);
          handle.close(1011, closeReason(error));
        }
      };

    const pairTries = new SourceRateLimiter(MINUTE_MS, PAIRS_A_MINUTE);
    const pairGlobalTries = new SourceRateLimiter(MINUTE_MS, PAIRS_GLOBAL_A_MINUTE);
    const cancelTries = new SourceRateLimiter(MINUTE_MS, CANCELS_A_MINUTE);
    const askedReads = new AskedReads(fileReads);
    const localMachine = () => ({ home: runtime.value.home, dataDir: runtime.value.dataDir, stateDir: runtime.value.stateDir });
    const withSkills = () => ({ local: localMachine(), skills: (ctx: Ctx, place: WorkspaceId) => skillFolders(ctx, place, screens) });
    const machines = own.registry(MachineConnections);
    /** For every part that works on a computer itself. */
    const computers: Computers = {
      things: own.get(Things, {}),
      machines: () => machines.value,
      local: localMachine,
      port,
      signedIn: (ctx) => alive(phoneOf((ctx.principal as { signIn?: SignInId }).signIn), ctx),
    };
    const git = gitFor(computers);
    const challengeTries = new SourceRateLimiter(MINUTE_MS, CHALLENGES_A_MINUTE);
    const fromOf = (request: HttpRequest) => request.headers.get(FROM) ?? "";
    /** The Roam sign-in of a device being paired: the owner's, whose phones all are. */
    const signInFor =
      (ctx: Context) =>
      ({ id, name }: { id: string; name: string }): Promise<Phone> =>
        toItsEnd(async (root) => {
          const owner = await people.owner({}, root);
          const { signIn } = await signIns.issue(
            { person: owner.person as never, name: owner.name, provider: PROVIDER, subject: id, label: `Oppi · ${name}`, kind: "device" },
            root,
          );
          return { person: owner.person, name: owner.name, signIn };
        }, ctx);
    /** What a device that pairs, or waits to, is told, as Oppi's server says it. */
    const admitted = (outcome: Admitted | ApprovalStatus, code?: string): HttpResponse => {
      switch (outcome.kind) {
        case "enrolled":
          tellPhones();
          tellPairings();
          return json(outcome.result);
        case "approval_required":
          return json({ status: outcome.kind, approvalId: outcome.approvalId, pendingToken: outcome.pendingToken, expiresAt: outcome.expiresAt, ...(code ? { approvalCode: code } : {}) }, 202);
        case "pending":
          return json({ status: outcome.kind, expiresAt: outcome.expiresAt }, 202);
        case "invalid":
          return failed(401, "Invalid or expired pairing token");
        case "busy":
          return failed(429, "Too many pending pairing approvals");
        case "denied":
          return failed(403, "pairing_denied");
        case "expired":
          return failed(410, "pairing_expired");
        case "unknown":
          return failed(404, "unknown_approval");
      }
    };

    const origins = () => originsOf(settings.value?.address?.url, runtime.value.listening()?.port);
    // What a stranger's page must not reach: the names of this Pi and of the computer it runs on.
    mcp.own = () => [...origins().map((origin) => new URL(origin).hostname), hostname().toLowerCase()];
    const open = (handler: HttpRoute): HttpRouteOptions => ({ handler, public: true });
    const at = (method: string, path: string) => `${method} ${BASE}${path}`;
    const session = "/workspaces/:workspace/sessions/:session";
    const signingIn = new ProviderSignIns({
      host: { root: (work, ctx, options) => runtime.value.host.root(work, ctx, options), usableRegistry: (registry) => runtime.value.host.usableRegistry(registry) },
      kinds: screens.kinds,
      devices: () => devices!,
      device: (request) => devices!.access(tokenOf(request))?.device ?? "",
      alive,
      asServer,
    });
    providerSignIns = signingIn;
    own.onLive((ctx) => untilAborted(ctx).finally(() => signingIn.end()));
    const approvals = approvalRoutes({ devices: () => devices!, device: (request) => devices!.access(tokenOf(request))?.device ?? "", kinds: screens, enrolled: () => tellPairings() });

    own.contribute(Http, {
      maxPayload: 16 * 1024 * 1024,
      // What comes by the gate comes from the phones' address, which Roam's page checks its own requests against.
      relays: [
        {
          name: GATE_RELAY,
          verify: ({ headers }) => {
            const sent = Buffer.from(headers.get(MARK) ?? "");
            const came = sent.length === mark.length && timingSafeEqual(sent, Buffer.from(mark));
            return came && pagesOrigin !== undefined ? { origin: pagesOrigin } : undefined;
          },
        },
      ],
      sockets: {
        [`${BASE}/app/events/stream`]: socket((handle, request, ctx) => {
          apps.add(handle);
          handle.once("close", () => apps.delete(handle));
          const device = devices!.access(tokenOf(request))?.device ?? "";
          for (const opened of streams.value) opened({ socket: handle, device, as: ctx.principal as never, alive: (its) => alive(device, its) });
          return appEvents(handle, request, ctx, agents);
        }),
        [`${BASE}/screens/stream`]: socket((handle, request, ctx) => screensSocket(handle, request, ctx, screens)),
        [`${BASE}${session}/stream`]: socket((handle, request, ctx) => {
          shares.opened(ctx, request.params.session ?? "");
          return sessionSocket(handle, request, ctx, epoch, asServer(ctx), localMachine(), undefined, undefined, plugins, async (send) =>
            reviewsHere(runtime.value.host) ? followReview(request.params.session ?? "", (comments) => send({ type: "review_comments", comments }), ctx, localMachine()) : () => {},
          );
        }),
      },
      routes: {
        // Pairing and token refresh: no sign-in yet, or an expired one.
        [at("GET", "/health")]: open(async () => json({ ok: true, protocol: PROTOCOL })),
        [at("POST", "/pair")]: open(async (request, ctx) => {
          const store = loadDevices();
          if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
          if (pairTries.tooMany(fromOf(request)) || pairGlobalTries.tooMany("*"))
            return failed(429, "Too many invalid pairing attempts. Try again later.");
          const body = await bodyOf(request);
          if (typeof body.pairingToken !== "string" || body.devicePublicKey === undefined)
            return failed(400, "pairingToken and devicePublicKey required");
          // Only a number to tell two apart that wait under one name: the same on the paired phones and at the desktop, and on
          // the waiting device itself when it says that it shows one. It opens nothing.
          const code = String(randomInt(1_000_000)).padStart(6, "0");
          const from = [fromOf(request), `Code ${code}`].filter(Boolean).join(" · ");
          const shows = body.showsApprovalCode === true;
          if (shows) showCode.add(from);
          const outcome = await store.pair({ pairingToken: body.pairingToken, devicePublicKey: body.devicePublicKey, deviceName: body.deviceName, from }, signInFor(ctx));
          if (outcome.kind !== "approval_required") showCode.delete(from);
          return admitted(outcome, shows ? code : undefined);
        }),
        [at("POST", "/pair/approval-status")]: open(async (request, ctx) => {
          const store = loadDevices();
          if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
          const { approvalId, pendingToken } = await bodyOf(request);
          if (typeof approvalId !== "string" || typeof pendingToken !== "string") return failed(400, "approvalId and pendingToken required");
          return admitted(await store.waited(approvalId, pendingToken, signInFor(ctx)));
        }),
        // The waiting device takes its request back. One answer in every case, so that it tells nobody whether there was one,
        // whether the token was right, or what became of it.
        [at("POST", "/pair/approval-cancel")]: open(async (request, ctx) => {
          const store = loadDevices();
          if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
          if (cancelTries.tooMany(fromOf(request))) return failed(429, "Too many requests. Try again later.");
          const { approvalId, pendingToken } = await bodyOf(request);
          if (typeof approvalId !== "string" || typeof pendingToken !== "string") return failed(400, "approvalId and pendingToken required");
          const abandoned = await store.withdraw(approvalId, pendingToken);
          if (abandoned !== undefined) await unpair(abandoned, ctx);
          return json({ ok: true });
        }),
        // The devices that wait, for a paired phone: Oppi's approval sheet, which signs a yes with the phone's own key.
        [at("GET", "/auth/pairing-approvals")]: route(async () => ({ approvals: devices!.pairing.list().map(withShows) })),
        [at("POST", "/auth/pairing-approvals/:approval/approve")]: route(async (request) => {
          const { signature } = await bodyOf(request);
          const device = devices!.access(tokenOf(request))?.device ?? "";
          switch (devices!.pairing.approve(request.params.approval ?? "", device, signature)) {
            case "approved":
              return { ok: true };
            case "bad_signature":
              return failed(401, "bad_signature");
            case "inactive_device":
              return failed(403, "Unknown or revoked device");
            case "not_found":
              return failed(404, "unknown_approval");
          }
        }),
        [at("POST", "/auth/pairing-approvals/:approval/deny")]: route(async (request) =>
          devices!.pairing.deny(request.params.approval ?? "", devices!.access(tokenOf(request))?.device ?? "") ? { ok: true } : failed(404, "unknown_approval"),
        ),
        ...Object.fromEntries(Object.entries({ ...approvals, ...signingIn.routes() }).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)])),
        [at("POST", "/auth/challenge")]: open(async (request, ctx) => {
          const store = loadDevices();
          if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
          if (challengeTries.tooMany(fromOf(request))) return failed(429, "Too many challenge requests");
          const deviceId = String((await bodyOf(request)).deviceId ?? "");
          await endUnused(deviceId, ctx);
          const challenge = store.challenge(deviceId);
          return challenge ? json(challenge) : failed(404, "unknown_device");
        }),
        [at("POST", "/auth/refresh")]: open(async (request, ctx) => {
          const store = loadDevices();
          if (store === undefined) return failed(503, locked ?? "Temporarily unavailable");
          const { deviceId, nonce, signature } = await bodyOf(request);
          if (typeof deviceId !== "string" || typeof nonce !== "string") return failed(400, "deviceId and nonce required");
          await endUnused(deviceId, ctx);
          const fresh = store.refresh({ deviceId, nonce, signature });
          if (!fresh.ok) {
            const status = { unknown_device: 404, revoked: 403, rate_limited: 429 }[fresh.code] ?? 401;
            return failed(status, fresh.code);
          }
          const refreshChallenge = store.challenge(deviceId);
          return json({ accessToken: fresh.accessToken, expiresAt: fresh.expiresAt, ...(refreshChallenge ? { refreshChallenge } : {}) });
        }),

        // The app forgetting this Pi: the phone's own sign-in ends, which unpairs it (`endMissing`).
        [at("DELETE", "/auth/devices/:device")]: route(async (request, ctx) => {
          const phone = devices!.phone(request.params.device ?? "");
          const { signIn } = ctx.principal as { signIn?: SignInId };
          if (phone === undefined || phone.signIn !== signIn) return undefined;
          await signIns.revoke({ person: phone.person as never, signIn: phone.signIn }, ctx);
          return { ok: true };
        }),

        // An item's own page in Roam: what the phone signs for it, a one-use link for the app's web view, and the page that
        // leads to (`linkPage`).
        [at("POST", "/web-pages/challenge")]: route(async (request) => {
          const { path } = await bodyOf(request);
          const device = devices!.access(tokenOf(request))?.device ?? "";
          const phone = devices!.phone(device);
          if (pagesOrigin === undefined || phone === undefined) return undefined;
          if (typeof path !== "string" || !isItemAddress(path)) return failed(400, "path must be an item's page");
          return { ...pageChallenges.give(device, path), person: phone.person };
        }),
        [at("POST", "/web-pages/open")]: route(async (request) => {
          const { path, nonce, signature } = await bodyOf(request);
          // From here to the link nothing waits: it is made while the phone is paired and pages are on.
          const device = devices!.access(tokenOf(request))?.device ?? "";
          const phone = devices!.paired().find((each) => each.device === device);
          if (pagesOrigin === undefined || phone === undefined) return undefined;
          const asked = pageChallenges.redeem(device, nonce);
          const right = asked !== undefined && asked === path && signed(phone.key as DevicePublicKey, pageLines(phone.person, device, devices!.identity.fingerprint, asked, nonce), signature);
          // The same words whatever was wrong.
          if (!right) return failed(401, "The signature isn't right.");
          return { url: `/web-pages/sign-in#${pages.link(device, phone.signIn, asked)}` };
        }),
        [at("GET", "/web-pages/sign-in")]: open(async (request) =>
          pagesOrigin === undefined ? { kind: "error", status: 401 } : { kind: "html", body: linkPage(request.nonce) },
        ),
        [at("POST", "/web-pages/sign-in")]: open(async (request) => {
          const opened = pagesOrigin === undefined ? undefined : pages.redeem(String((await bodyOf(request)).code));
          if (opened === undefined) return { kind: "error", status: 401 };
          const { session, path } = opened;
          return { kind: "json", value: { token: session.token, path }, headers: { "Set-Cookie": cookieOf(session) } };
        }),

        [at("GET", "/me")]: route(async (_request, ctx) => ({
          user: "owner",
          name: (ctx.principal as { name?: string } | undefined)?.name ?? "",
        })),
        [at("GET", "/server/info")]: route(async (_request, ctx) => {
          const [places, sessions, shown] = await Promise.all([placesNow(ctx), sessionsNow(ctx), viewsFor(views, views.value.values(), ctx)]);
          const entries = listed(shown);
          return {
            name: "Pi Roam",
            version: oppiVersion,
            uptime: Math.max(1, Math.floor((Date.now() - startedAt) / 1000)),
            os: process.platform,
            arch: process.arch,
            hostname: hostname(),
            nodeVersion: process.version,
            // The version of the plugins Roam ships is its own.
            piVersion: runtime.value.plugins.rows().all.find(({ origin }) => origin === "earendil")?.manifest?.version ?? "",
            configVersion: 1,
            identity: { fingerprint: devices!.identity.fingerprint, keyId: devices!.identity.keyId, algorithm: "ed25519" },
            uploadProtocol: { version: 1 },
            capabilities: {
              sessionStream: { version: 1 },
              appEventStream: { version: 1 },
              conversationStream: { version: 3 },
              sessionEngines: { version: 1, default: "durable", engines: ["durable"] },
              sessionCommands: { version: 1, commands: [...SESSION_COMMANDS] },
              host: { version: 1, sandbox: false, shell: false },
              places: { version: 2 },
              pins: PINS,
              things: { version: 1, origins: origins() },
              chatOffers: { version: 1 },
              promptContext: { version: 1 },
              sessionDefaults: { version: 2 },
              modelList: { version: 1 },
              ...WRITING,
              requestApprovals: { version: 1 },
              ...(signingIn.offered() ? { providerSignIn: { version: 1 } } : {}),
              // Beside `surfaces.git: false`: an app that doesn't name the chat it asks for would show another folder's Git.
              sessionGit: { version: 1 },
              ...(reviewsHere(runtime.value.host) ? { reviewComments: { version: 1 } } : {}),
              askAnswers: { version: 1 },
              namedPaths: { version: 2 },
              ...(others.value.features.has("agents") ? { readOnlyAgents: { version: 1 } } : {}),
              ...(others.value.features.has("agentEditor") ? { agentEditor: { version: 1 } } : {}),
              ...entries.capability,
              ...capabilities.value,
              surfaces: {
                version: 1,
                agents: false,
                extensions: false,
                pairingApprovals: true,
                git: false,
                files: true,
                hostFiles: false,
                sessionOutline: true,
                serverSettings: false,
                piExtensions: false,
                reload: false,
                sessionSearch: true,
                pluginScreens: entries.sidebar.length > 0 || entries.chat.length > 0,
                serverPageFolders: false,
                diagnostics: await atHome(ctx),
              },
            },
            features: { schedules: others.value.features.has("schedules"), mcp: false, liveStreams: false, providerAuth: false },
            sidebar: entries.sidebar,
            serverMenu: [],
            chat: entries.chat,
            places: [],
            stats: {
              workspaceCount: places.size,
              activeSessionCount: sessions.length,
              totalSessionCount: sessions.length,
              skillCount: 0,
              modelCount: 0,
            },
          };
        }),

        ...Object.fromEntries(
          Object.entries(diagnostics.routes).map(([path, answer]) => [
            at("POST", path),
            route(async (request, ctx) => {
              if (!(await atHome(ctx))) return undefined;
              const { status, body } = await answer(request);
              return json(body, status);
            }),
          ]),
        ),
        ...Object.fromEntries(Object.entries(pinRoutes).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)])),
        ...Object.fromEntries(Object.entries(linkRoutes(screens, origins, screens.server)).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)])),
        ...Object.fromEntries(
          Object.entries(offerRoutes({ offers: () => offers.value, pages: screens.webPages, server: screens.server, host: screens.host })).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)]),
        ),
        ...Object.fromEntries(
          Object.entries(madeRoutes({ things: screens, pages: screens.webPages, offers: () => offers.value })).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)]),
        ),
        ...Object.fromEntries(Object.entries(mcpAppRoutes(mcp)).map(([name, answer]) => [name.replace(" ", ` ${BASE}`), route(answer)])),
        [at("GET", "/items/:item/content")]: route(async (request, ctx) => {
          const item = request.params.item ?? "";
          return (await textContent(item, screens, ctx)) ?? itemContent(item, screens, ctx);
        }),
        [at("GET", "/workspaces")]: route((request, ctx) => workspacesNow(ctx, runtime.value.home, request.query.get("draws")?.split(",").includes(DRAWS_ICONS) ? icons.value : undefined)),
        // `capabilities.placeIcons`: a project's icon, as an `IconChoice` or a picture's bytes, and the picture it names.
        [at("PUT", "/workspaces/:workspace/icon")]: route((request, ctx) => chooseIcon(request, ctx)),
        [at("DELETE", "/workspaces/:workspace/icon")]: route((request, ctx) => chooseIcon(request, ctx)),
        [at("GET", "/icon-assets/:asset")]: route(async (request, ctx) => {
          const asset = request.params.asset ?? "";
          const project = await pictureOf(asset, ctx).catch((error: unknown) => {
            if (isGone(error) || refused(error)) return undefined;
            throw error;
          });
          return project ?? agentPicture(agents, asset, ctx);
        }),
        [at("POST", "/workspaces")]: route(async (request, ctx) => {
          const { name, hostMount } = await bodyOf(request);
          return json({ workspace: await (await Folders.open(ctx, asServer(ctx))).project(String(name ?? ""), String(hostMount ?? "")) }, 201);
        }),
        [at("GET", "/host/directories")]: route(async (_request, ctx) => ({ directories: await (await Folders.open(ctx, asServer(ctx))).projects() })),
        [at("GET", "/host/path/status")]: route(async (request, ctx) => ({ status: await (await Folders.open(ctx, asServer(ctx))).status(request.query.get("path") ?? "") })),
        [at("GET", "/host/path/completions")]: route(async (request, ctx) => ({
          completions: await (await Folders.open(ctx, asServer(ctx))).complete(request.query.get("prefix") ?? "", Number(request.query.get("limit") ?? 12)),
        })),
        [at("POST", "/host/path/create")]: route(async (request, ctx) => (await Folders.open(ctx, asServer(ctx))).make(String((await bodyOf(request)).path ?? ""))),
        [at("GET", "/sessions/search")]: route((request, ctx) => searchSessions(request.query, ctx)),
        [at("GET", "/sessions/recent")]: route(async (_request, ctx) => ({ sessions: await sessionsNow(ctx) })),
        [at("GET", "/workspaces/:workspace/sessions")]: route(async (request, ctx) => {
          const sessions = await sessionsNow(ctx, placeIn(request));
          sentRows(sessions.map(({ id }) => String(id)), ctx);
          return { serverNow: Date.now(), workspaceId: request.params.workspace, sessions };
        }),
        [at("GET", "/workspaces/:workspace/session-buckets")]: route(async (request) => ({
          workspaceId: request.params.workspace,
          status: "stopped",
          beforeMs: Number(request.query.get("beforeMs") ?? Date.now()),
          serverNow: Date.now(),
          buckets: [],
        })),
        [at("GET", "/workspaces/:workspace/attention")]: route(async (request, ctx) => ({
          workspaceId: request.params.workspace,
          serverNow: Date.now(),
          attention: { asks: (await cardsIn(placeIn(request), ctx, asServer(ctx))).map((card) => ({ ...card, workspaceId: request.params.workspace })) },
        })),
        [at("GET", "/workspaces/:workspace/worktrees")]: route(async () => ({ worktrees: [] })),
        [at("GET", "/workspaces/:workspace/contents/*")]: route(async (request, ctx) =>
          (await askedFolder(request, { local: localMachine(), port: port() }, ctx)) ?? listContents(request, ctx, placeIn(request), localMachine()),
        ),
        [at("GET", "/workspaces/:workspace/named-path")]: route((request, ctx) => namedOrInSkill(request, ctx, placeIn(request), withSkills())),
        [at("POST", "/workspaces/:workspace/named-paths")]: route((request, ctx) => manyOrInSkill(request, ctx, placeIn(request), withSkills())),
        [at("GET", "/workspaces/:workspace/paths")]: route((request, ctx) => filePaths(request, ctx, placeIn(request), computers)),
        [at("GET", "/files/current")]: route(async (request, ctx) =>
          (await askedFile(request, { local: localMachine(), port: port() }, askedReads, ctx)) ??
          (await readFull(request, port(), ctx, withSkills(), fileReads)) ??
          currentFile(request, port(), ctx, localMachine(), fileReads),
        ),
        [at("HEAD", "/files/current")]: route(async (request, ctx) =>
          (await askedFile(request, { local: localMachine(), port: port() }, askedReads, ctx)) ??
          (await readFull(request, port(), ctx, withSkills(), fileReads)) ??
          currentFile(request, port(), ctx, localMachine(), fileReads),
        ),
        [at("PUT", "/files/current")]: route((request, ctx) => saveText(request, ctx, computers)),
        [at("POST", "/workspaces/:workspace/attachments")]: route((request, ctx) => prepareAdd(request, ctx, placeIn(request), localMachine())),
        [at("PUT", "/workspaces/:workspace/attachments/content")]: route((request, ctx) => addFile(request, ctx, placeIn(request), computers)),
        [at("GET", "/files/current/sidecars")]: route(async (request, ctx) =>
          namesAsked(request) ? { names: [], truncated: false } : currentFileSidecars(request, ctx, localMachine()),
        ),
        [at("GET", "/files/current/media-info")]: route(async (request, ctx) =>
          namesAsked(request) ? {} : currentFileMediaInfo(request, ctx, localMachine()),
        ),
        ...Object.fromEntries(
          git.routes.flatMap(([path, answer]) =>
            (path === "blob" ? ["GET", "HEAD"] : ["GET"]).map((method) => [
              at(method, `/workspaces/:workspace/git/${path}`),
              route((request, ctx) => answer(request, placeIn(request), ctx)),
            ]),
          ),
        ),
        [at("GET", "/skills")]: route(async () => ({ skills: [] })),
        [at("GET", "/server/provider-quotas")]: route((_request, ctx) => usageNow(runtime.value.host, ctx, asServer(ctx))),
        ...Object.fromEntries(
          Object.entries(defaultsRoutes(asServer)).map(([name, answer]) => {
            const [method = "", path = ""] = name.split(" ");
            return [at(method, path), route(answer)];
          }),
        ),

        [at("POST", "/workspaces/:workspace/sessions")]: route(async (request, ctx) => {
          const body = await bodyOf(request);
          const prompt = typeof body.prompt === "string" ? body.prompt : "";
          const sends = prompt.trim() !== "";
          // A session without a first message sends nothing yet, and no app says anything with it.
          const sharing = sends ? sharingOf(body.sharing) : undefined;
          const place = placeIn(request);
          // Check as the person before any server-privileged read of the place's models or defaults.
          await placeForNewSession(ctx, place);
          type Made = { readonly id: string; readonly chosenModel: Model | undefined };
          return once(runtime.value.host, ctx, body.launchIdempotencyKey, [place, body.prompt, body.model], async (ctx, kept: Kept<Made>) => {
            const wanted = typeof body.model === "string" ? body.model : undefined;
            const thinking = typeof body.thinking === "string" ? body.thinking : undefined;
            const models = await asServer(ctx)((root) => modelsIn(root, place, "new"));
            const model = wanted ? findModel(models, wanted) : undefined;
            if (wanted && !model) throw new Error(`Pi Roam has no model ${wanted}.`);
            const fallback = model ? undefined : await asServer(ctx)((root) => modelForNew(root, place, models, thinking));
            // Roam keeps such a message unanswered and says why only on its own page.
            if (!model && !fallback && sends) throw new Error("Choose a model first.");
            const start = model ? { provider: model.thing, model: model.model, thinking: thinking ?? "medium" } : fallback?.choice;
            const name = typeof body.name === "string" && body.name.trim() ? body.name.trim() : undefined;
            // Before a session is made for it: a refused message leaves nothing behind.
            if (sharing) {
              if (kept.made) {
                // One a try that failed left: by the model it has now.
                const { session, agent, conversation } = await openSession(ctx, kept.made.id);
                await requireAllowed(asServer(ctx), sharing, { workspace: session, agents: "own" }, (root) => answeringModels(root, { session, agent }, conversation), ctx);
              } else if (start) await requireAllowed(asServer(ctx), sharing, { workspace: place, agents: "new" }, () => [start], ctx);
            }
            kept.made ??= { id: await createSession(ctx, place, { name, model: start }), chosenModel: model ?? fallback?.model };
            const { id, chosenModel } = kept.made;
            if (sends) {
              const opened = await openSession(ctx, id);
              const send = allowed(withTicks(opened.feed, "send"), "send to it");
              const attachments = (body.attachments as { id: string; name: string }[] | undefined) ?? [];
              const parts = await messageParts(ctx, opened, { message: prompt, uploads: mentionsOf(id, attachments) }, localMachine());
              await writtenOnPhone(asServer(ctx), opened);
              await send.submit({ parts, whenBusy: "followUp", requestId: kept.requestId as never }, ctx);
              consumeUploads(attachments);
            }
            const now = Date.now();
            const project = request.params.workspace ?? "";
            return json(
              {
                session: {
                  id, workspaceId: project, name: typeof body.name === "string" && body.name ? body.name : "New session",
                  status: sends ? "busy" : "ready", createdAt: now, lastActivity: now, messageCount: 0,
                  tokens: { input: 0, output: 0 }, cost: 0, runtime: "oppi", engine: "durable", ...(chosenModel ? { model: chosenModel.id } : {}),
                },
                prompted: sends,
              },
              201,
            );
          });
        }),
        ...Object.fromEntries(
          ["/sessions/:session", session].map((path) => [
            at("GET", path),
            route(async (request, ctx) => {
              try {
                const session = await sessionNow(ctx, request.params.session ?? "");
                sentRows([String(session.id)], ctx);
                return { session };
              } catch (error) {
                // Gone, archived or not the person's to see: Roam refuses all in one way.
                if (isGone(error) || refused(error)) return undefined;
                throw error;
              }
            }),
          ]),
        ),
        [at("GET", "/sessions/:session/dialogs")]: route(async (request, ctx) => {
          const id = request.params.session ?? "";
          const archived = await openSession(ctx, id).then(
            () => false,
            async (error: unknown) => {
              if (isGone(error) && (await refusal(ctx, id))) return true;
              throw error;
            },
          );
          const dialogs = archived ? [] : await sentAs(id, await cardsNow(id, ctx), asServer(ctx));
          knownTo(ctx).add(dialogs.map((card) => String(card.id)));
          return { dialogs, serverNow: Date.now() };
        }),
        [at("POST", "/sessions/:session/review")]: route(async (request, ctx) =>
          reviewsHere(runtime.value.host) ? changeReview(request, ctx, asServer(ctx), localMachine()) : failed(404, "Pi Roam's version control is off, and its review comments with it."),
        ),
        // The share sheet's way with files, which knows no socket (`share.ts`).
        [at("POST", `${session}/resume`)]: route((request, ctx) => shares.begin(ctx, request.params.session ?? "")),
        // A command to a chat whose stream isn't open (Ask card answer, renaming from a session list, or a share with files).
        ...Object.fromEntries(
          ["/sessions/:session/command", `${session}/command`].map((path) => [
            at("POST", path),
            route(async (request, ctx) => {
              const frame = await bodyOf(request);
              const id = request.params.session ?? "";
              const answered = (result: JsonRecord) => ({ messages: [{ type: "command_result", command: frame.type, ...result, ...(frame.requestId ? { requestId: frame.requestId } : {}) }] });
              if (frame.type === "extension_ui_response") {
                await openSession(ctx, id);
                try {
                  await requireAnswerAllowed(asServer(ctx), id, frame, ctx);
                } catch (error) {
                  if (error instanceof AiSharingRequiredError) return answered({ success: false, ...sharingRefusal(error) });
                  throw error;
                }
                await answerCard(id, frame, ctx);
              } else if (frame.type === "set_session_name") {
                await rename(ctx, id, String(frame.name ?? ""));
              } else if (frame.type === "prompt") {
                return { messages: await shares.send(ctx, id, frame, { asServer: asServer(ctx), local: localMachine(), plugins }) };
              } else {
                return undefined;
              }
              return answered({ success: true });
            }),
          ]),
        ),
        [at("POST", `${session}/stop`)]: route(async (request, ctx) => {
          const { id, feed } = await openSession(ctx, request.params.session ?? "");
          await allowed(withTicks(feed, "stop"), "stop it").abort(ctx);
          return { ok: true, session: { ...(await sessionNow(ctx, id)), status: "ready" } };
        }),
        [at("DELETE", session)]: route(async (request, ctx) => {
          await archive(ctx, request.params.session ?? "");
          return { ok: true };
        }),
        [at("GET", `${session}/changes`)]: route(sessionChanges),
        [at("GET", `${session}/diff`)]: route((request, ctx) => sessionDiff(request, port(), ctx, localMachine())),
        [at("GET", `${session}/tool-output/:call`)]: route((request, ctx) => toolOutput(request, ctx)),
        [at("GET", `${session}/trace-outline`)]: route((request, ctx) => outline(request, ctx, plugins)),
        [at("POST", `${session}/attachments`)]: route(async (request, ctx) =>
          json(await shares.upload(ctx, request.params.session ?? "", async () => createUpload(request.params.session ?? "", await bodyOf(request), ctx)), 201),
        ),
        [at("PUT", `${session}/attachments/:attachment/content`)]: route((request, ctx) =>
          shares.upload(ctx, request.params.session ?? "", () => receiveUpload(request, port(), ctx, computers.signedIn)),
        ),
        // The app loads a picture by its session alone, and an upload's bytes by the full path.
        ...Object.fromEntries(
          ["/sessions/:session/attachments/:attachment", `${session}/attachments/:attachment/content`].map((path) => [
            at("GET", path),
            route((request, ctx) => attachmentContent(request, port(), ctx)),
          ]),
        ),
        // What the app is told to hide (`surfaces`), for builds that offer it all the same: a reason instead of "Not found".
        ...Object.fromEntries(
          Object.entries(NOT_SERVED).flatMap(([why, paths]) => paths.map((path) => [at("GET", path), route(async () => failed(404, why))])),
        ),
        // Other plugins' routes. Without these, Roam answers an address nobody serves with its own page, which the app can't read.
        ...Object.fromEntries(
          ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"].map((method) => [
            at(method, "/*"),
            route(async (request, ctx) => {
              const value = await answerRoute(others.value, request, request.path.slice(BASE.length), runtime.value.host, ctx);
              // Always as JSON: a plugin's answer never chooses its own type at this address.
              return value === undefined ? undefined : json(value);
            }),
          ]),
        ),
      },
    });
  });
}

/** The whole text of `message`, the result of tool call `call`. */
function outputOf(message: JsonRecord, call: string): JsonRecord {
  const blocks = Array.isArray(message.content) ? (message.content as readonly JsonRecord[]) : [];
  const output = blocks.flatMap((block) => (block.type === "text" ? [String(block.text)] : [])).join("\n");
  return { toolCallId: call, output, isError: message.isError === true };
}

/** Most transcript pages `toolOutput` scans (100 entries each, a few milliseconds) when searching for a tool call result. */
const TOOL_OUTPUT_PAGES = 500;

/** A tool result's whole text, for a row that got only its start. */
export async function toolOutput(request: HttpRequest, ctx: Ctx, maxPages = TOOL_OUTPUT_PAGES): Promise<JsonRecord | undefined> {
  const id = request.params.session ?? "";
  const call = request.params.call ?? "";
  const open = await openSession(ctx, id).catch((error: unknown) => {
    if (!isGone(error)) throw error;
    return undefined;
  });
  if (open === undefined) {
    const message = await inChat(ctx, id, ({ session, conversation }) => ask("output", { session, conversation, call }, ctx));
    return message && outputOf(message, call);
  }
  const read = allowed(withTicks(open.feed, "read"), "read it");
  let maxEntry: number | undefined;
  for (let pages = 0; pages < maxPages; pages += 1) {
    const page = await read.entries({ order: "descending", limit: 100, ...(maxEntry ? { maxEntry: maxEntry as never } : {}) }, ctx);
    const entries = page.items as Entry[];
    for (const entry of entries)
      for (const message of entry.model ?? [])
        if (message.role === "toolResult" && message.toolCallId === call) return outputOf(message, call);
    if (entries.length === 0) return undefined;
    const oldest = Math.min(...entries.map(({ id }) => id));
    if (!page.more || oldest <= 1) return undefined;
    maxEntry = oldest - 1;
  }
  return undefined;
}
