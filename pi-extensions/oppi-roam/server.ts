// The plugin on Roam's server: Oppi's client protocol under `BASE`, each request and socket acting as the person whose
// phone it is. What isn't served here answers 404, and `/server/info` tells the app which parts to hide.

import { hostname } from "node:os";
import { join } from "node:path";
import {
  type Context,
  contribute,
  type Ctx,
  defineFacet,
  int,
  obj,
  opt,
  PI_WORKSPACE,
  reportError,
  type SignInId,
  str,
  untilAborted,
  uuidv7,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import {
  Authenticators,
  ConfigFiles,
  type ConfigState,
  configFile,
  defineConfigFile,
  Http,
  type HttpRequest,
  type HttpResponse,
  type HttpRoute,
  type HttpRouteOptions,
  People,
  ServerCommands,
  ServerRuntime,
  serveSelections,
  type WebSocketHandle,
} from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { type Entry, type JsonRecord, oppiVersion } from "./core/oppi.js";
import { type Address, Devices, type Phone } from "./devices.ts";
import { attachmentContent, createUpload, mentionsOf, receiveUpload } from "./files.ts";
import { type Gate, makeGate } from "./gate.ts";
import { BASE, oppiMobile } from "./plugin.ts";
import { archive } from "./rows.ts";
import {
  allowed,
  type AsServer,
  createSession,
  listing,
  modelsIn,
  openSession,
  Projects,
  Sessions,
  sessionView,
  workspaceIdOf,
  workspaceSummaries,
  workspaceViews,
} from "./sessions.ts";
import { appEvents, renewalOf, SESSION_COMMANDS, sessionSocket } from "./socket.ts";

/** Oppi's HTTP protocol, as its server says it in `/health`. */
const PROTOCOL = 2;
/** How long an open socket outlives its access token, as Oppi's server lets it. */
const GRACE_MS = 30_000;
const REPORTER = oppiMobile.id("app");
/** The provider name of a phone's Roam sign-in. */
const PROVIDER = "oppi.mobile";

/** The loopback port phones come in by (`gate.ts`) when `oppi.mobile.json` names none. */
const GATE_PORT = 8798;

/** `oppi.mobile.json`: where phones reach this plugin, and the loopback port that address leads to. */
const AddressFile = defineConfigFile({
  name: "oppi.mobile.json",
  format: "jsonc",
  schema: obj({
    url: opt(str({ min: 1, max: 1024 })),
    tlsCertFingerprint: opt(str({ min: 1, max: 200 })),
    port: opt(int({ min: 1024, max: 65_535 })),
  }),
  display: { "/url": "value", "/tlsCertFingerprint": "value", "/port": "value" },
  reporters: [REPORTER],
});
type FileValue = { url?: string | undefined; tlsCertFingerprint?: string | undefined; port?: number | undefined };

function valueOf(state: ConfigState<FileValue, FileValue>): FileValue | undefined {
  const layer = state.layers.pi;
  return layer.kind === "read" ? layer.value : layer.kind === "unreadable" ? layer.held?.value : undefined;
}

function addressOf(state: ConfigState<FileValue, FileValue>): Address | undefined {
  const value = valueOf(state);
  if (value?.url === undefined || !URL.canParse(value.url) || new URL(value.url).protocol !== "https:") return undefined;
  return { url: value.url, ...(value.tlsCertFingerprint ? { tlsCertFingerprint: value.tlsCertFingerprint } : {}) };
}

const json = (value: unknown, status = 200): HttpResponse => ({ kind: "json", status, value: value as never });
const failed = (status: number, error: string): HttpResponse => json({ error }, status);
const said = (error: unknown) => (error instanceof Error ? error.message : String(error));
const bodyOf = async (request: HttpRequest) => ((await request.json()) ?? {}) as JsonRecord;

/** The access token a request carries. */
const tokenOf = (request: HttpRequest) => /^Bearer (at_\S+)$/.exec(request.headers.get("authorization") ?? "")?.[1];

type Answer = (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord | undefined>;

export default defineFacet((host, self) => {
  self.contribute(ConfigFiles, [AddressFile]);
  serveSelections(host, [Sessions, Projects]);
  contribute(host, REPORTER, (own) => {
    const runtime = own.registry(ServerRuntime);
    const people = own.get(People, {});
    const signIns = own.get(SignIns, {});
    const file = configFile(own, AddressFile);
    const address = own.follow(file.attach);
    own.on(address, ({ value }) => {
      file.report({ generation: value.generation, reporter: REPORTER, entries: [] });
    });
    const devices = new Devices(join(runtime.value.dataDir, "oppi.mobile"));
    const epoch = `roam-${uuidv7()}`;
    const startedAt = Date.now();
    const sockets = new Map<SignInId, Set<WebSocketHandle>>();

    /** Whether the Roam sign-in behind paired phone `device` still exists, read from Roam at the moment of asking. */
    const alive = async (device: string, ctx: Context) => {
      const { items } = await signIns.rows.ofIdentity.page({ provider: PROVIDER, subject: device }, 1, ctx);
      return items.length > 0;
    };
    /** Unpairs phone `device` and closes what it has open. */
    const endPhone = (device: string) => {
      const signIn = devices.phone(device)?.signIn;
      // First the sockets: a failed write of the phone's end must not keep them open.
      for (const socket of (signIn && sockets.get(signIn)) ?? []) socket.close(4001, "auth_expired");
      devices.revoke(device);
    };
    // Ending a phone's sign-in in Roam unpairs it: Roam closes only its own page's links. Every request reads the sign-in
    // itself (`Authenticators` below); this closes the sockets already open, which else end with their token.
    const phones = own.list("phones", [[signIns.rows.ofProvider, { provider: PROVIDER }]], { first: 500 });
    own.onLive(async (ctx) => {
      const watch = await phones.value.watch(ctx);
      const endMissing = async (rows: readonly { readonly signIn: SignInId }[]) => {
        const listed = new Set(rows.map((row) => row.signIn));
        try {
          // The list may lag a phone just paired, or stop at its page: the sign-in itself decides.
          for (const [signIn, device] of devices.bySignIn())
            if (!listed.has(signIn) && !(await alive(device, ctx))) endPhone(device);
        } catch (error) {
          // Thrown on, it would end the watch, and no later ending would be seen.
          reportError("oppi.mobile: ending a phone", error, ctx);
        }
      };
      watch.start(async (call) => {
        if (call.kind === "value") await endMissing(call.value.rows);
      });
      await endMissing(watch.value.rows);
      try {
        await untilAborted(ctx);
      } finally {
        await watch.stop();
      }
    });

    /** Unpairs phone `device` when it was away too long, its Roam sign-in with it. */
    const endUnused = async (device: string, ctx: Ctx) => {
      const phone = devices.phone(device);
      if (phone === undefined || !devices.unused(device)) return;
      endPhone(device);
      await signIns.revoke({ person: phone.person as never, signIn: phone.signIn }, ctx);
    };

    own.contribute(Authenticators, async (request: HttpRequest, ctx: Context) => {
      if (!request.path.startsWith(`${BASE}/`)) return undefined;
      const device = devices.access(tokenOf(request))?.device;
      const phone = device === undefined ? undefined : devices.phone(device);
      if (device === undefined || phone === undefined || !(await alive(device, ctx))) return undefined;
      return { kind: "person" as const, person: phone.person, name: phone.name, signIn: phone.signIn };
    });
    /** A phone's route: no other Roam sign-in gets in by it, and refusals come back in words the app shows. */
    const route =
      (answer: Answer): HttpRoute =>
      async (request, ctx) => {
        if (devices.access(tokenOf(request)) === undefined) return failed(401, "Unauthorized");
        try {
          const value = await answer(request, ctx);
          if (value === undefined) return failed(404, "Not found");
          return typeof value.kind === "string" ? (value as HttpResponse) : json(value);
        } catch (error) {
          return failed(400, said(error));
        }
      };

    // Asked over the data directory's private socket, as Roam's own owner link is: the owner's processes only.
    own.contribute(ServerCommands, {
      name: "oppi-pair",
      run: async () => {
        const at = addressOf(address.value);
        if (at === undefined) throw new Error('Set "url" (https) in oppi.mobile.json first: where a phone reaches this Pi.');
        return devices.invite(at, "Pi Roam");
      },
    });

    const asServer =
      (ctx: Ctx): AsServer =>
      (work) =>
        runtime.value.host.root((root) => work(root as Ctx), ctx) as never;
    const newModels = (ctx: Ctx) => asServer(ctx)((root) => modelsIn(root, PI_WORKSPACE, "new"));
    const port = () => {
      const listening = runtime.value.listening();
      if (listening === undefined) throw new Error("Pi Roam isn't listening yet.");
      return listening.port;
    };
    // The gate, open while the plugin serves and phones have an address; a change of its port moves it.
    own.onLive(async (ctx) => {
      let open: { readonly port: number; readonly gate: Gate } | undefined;
      const place = (state: ConfigState<FileValue, FileValue>) => {
        const wanted = addressOf(state) && (valueOf(state)?.port ?? GATE_PORT);
        if (open?.port === wanted) return;
        open?.gate.close();
        open = undefined;
        if (wanted === undefined) return;
        const gate = makeGate(BASE, port);
        gate.server.on("error", (error) => reportError(`oppi.mobile: port ${wanted}`, error, ctx));
        gate.server.listen(wanted, "127.0.0.1");
        open = { port: wanted, gate };
      };
      const watch = await address.watch(ctx);
      watch.start(async (call) => {
        if (call.kind === "value") place(call.value);
      });
      place(watch.value);
      try {
        await untilAborted(ctx);
      } finally {
        await watch.stop();
        open?.gate.close();
      }
    });
    /**
     * A phone's socket. It lives as long as the access token it opened with, and `GRACE_MS` more; the app sends a newer
     * token before that (`auth_renew`). It closes at once when the phone's sign-in ends.
     */
    const socket =
      (serve: (socket: WebSocketHandle, request: HttpRequest, ctx: Ctx) => Promise<void>) =>
      async (handle: WebSocketHandle, request: HttpRequest, ctx: Ctx) => {
        const access = devices.access(tokenOf(request));
        const signIn = access && devices.phone(access.device)?.signIn;
        if (access === undefined || signIn === undefined) return handle.close(4001, "auth_expired");
        const expire = (expiresAt: number) =>
          setTimeout(() => handle.close(4001, "auth_expired"), expiresAt + GRACE_MS - Date.now());
        let deadline = expire(access.expiresAt);
        const open = sockets.get(signIn) ?? new Set();
        sockets.set(signIn, open.add(handle));
        handle.once("close", () => {
          clearTimeout(deadline);
          open.delete(handle);
          if (open.size === 0) sockets.delete(signIn);
        });
        /** Moves the deadline to a newer token's, while the phone's sign-in still exists. */
        const renew = async (token: string) => {
          const next = devices.access(token);
          if (next?.device !== access.device || !(await alive(access.device, ctx))) return undefined;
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
              if (handle.readyState === handle.OPEN) handle.send(JSON.stringify({ type: "auth_renew_result", ...answer }));
            })
            .catch(() => {});
        });
        try {
          await serve(handle, request, ctx);
        } catch (error) {
          reportError("oppi.mobile: a socket", error, ctx);
          handle.close(1011, said(error).slice(0, 100));
        }
      };

    const open = (handler: HttpRoute): HttpRouteOptions => ({ handler, public: true });
    const at = (method: string, path: string) => `${method} ${BASE}${path}`;
    const session = "/workspaces/:workspace/sessions/:session";

    own.contribute(Http, {
      maxPayload: 16 * 1024 * 1024,
      sockets: {
        [`${BASE}/app/events/stream`]: socket(appEvents),
        [`${BASE}${session}/stream`]: socket((handle, request, ctx) => sessionSocket(handle, request, ctx, epoch, asServer(ctx))),
      },
      routes: {
        // Pairing and token refresh: no sign-in yet, or an expired one.
        [at("GET", "/health")]: open(async () => json({ ok: true, protocol: PROTOCOL })),
        [at("POST", "/pair")]: open(async (request, ctx) => {
          const body = await bodyOf(request);
          if (typeof body.pairingToken !== "string" || body.devicePublicKey === undefined)
            return failed(400, "pairingToken and devicePublicKey required");
          const paired = await devices.pair(
            { pairingToken: body.pairingToken, devicePublicKey: body.devicePublicKey, deviceName: body.deviceName },
            async ({ id, name }): Promise<Phone> => {
              const owner = await people.owner({}, ctx);
              const { signIn } = await signIns.issue(
                { person: owner.person as never, name: owner.name, provider: PROVIDER, subject: id, label: `Oppi · ${name}`, kind: "device" },
                ctx,
              );
              return { person: owner.person, name: owner.name, signIn };
            },
          );
          return paired ? json(paired) : failed(401, "Invalid or expired pairing token");
        }),
        [at("POST", "/auth/challenge")]: open(async (request, ctx) => {
          const deviceId = String((await bodyOf(request)).deviceId ?? "");
          await endUnused(deviceId, ctx);
          const challenge = devices.challenge(deviceId);
          return challenge ? json(challenge) : failed(404, "unknown_device");
        }),
        [at("POST", "/auth/refresh")]: open(async (request, ctx) => {
          const { deviceId, nonce, signature } = await bodyOf(request);
          if (typeof deviceId !== "string" || typeof nonce !== "string") return failed(400, "deviceId and nonce required");
          await endUnused(deviceId, ctx);
          const fresh = devices.refresh({ deviceId, nonce, signature });
          if (!fresh.ok) {
            const status = { unknown_device: 404, revoked: 403, rate_limited: 429 }[fresh.code] ?? 401;
            return failed(status, fresh.code);
          }
          const refreshChallenge = devices.challenge(deviceId);
          return json({ accessToken: fresh.accessToken, expiresAt: fresh.expiresAt, ...(refreshChallenge ? { refreshChallenge } : {}) });
        }),

        // The app forgetting this Pi: the phone's own sign-in ends, which unpairs it (`endMissing`).
        [at("DELETE", "/auth/devices/:device")]: route(async (request, ctx) => {
          const phone = devices.phone(request.params.device ?? "");
          const { signIn } = ctx.principal as { signIn?: SignInId };
          if (phone === undefined || phone.signIn !== signIn) return undefined;
          await signIns.revoke({ person: phone.person as never, signIn: phone.signIn }, ctx);
          return { ok: true };
        }),

        [at("GET", "/me")]: route(async (_request, ctx) => ({
          user: "owner",
          name: (ctx.principal as { name?: string } | undefined)?.name ?? "",
        })),
        [at("GET", "/server/info")]: route(async (_request, ctx) => {
          const lists = await listing(ctx);
          return {
            name: "Pi Roam",
            version: oppiVersion,
            uptime: Math.max(1, Math.floor((Date.now() - startedAt) / 1000)),
            os: process.platform,
            arch: process.arch,
            hostname: hostname(),
            nodeVersion: process.version,
            piVersion: "1.11.0",
            configVersion: 1,
            identity: { fingerprint: devices.identity.fingerprint, keyId: devices.identity.keyId, algorithm: "ed25519" },
            uploadProtocol: { version: 1 },
            capabilities: {
              sessionStream: { version: 1 },
              appEventStream: { version: 1 },
              conversationStream: { version: 3 },
              sessionEngines: { version: 1, default: "durable", engines: ["durable"] },
              sessionCommands: { version: 1, commands: [...SESSION_COMMANDS] },
              host: { version: 1, sandbox: false, shell: false },
              surfaces: {
                version: 1,
                agents: false,
                extensions: false,
                pairingApprovals: false,
                git: false,
                serverSettings: false,
                piExtensions: false,
                reload: false,
                sessionSearch: false,
                pluginScreens: false,
                serverPageFolders: false,
              },
            },
            features: { schedules: false, mcp: false, liveStreams: false, providerAuth: false },
            sidebar: [],
            serverMenu: [],
            places: [],
            stats: {
              workspaceCount: lists.projects.length + 1,
              activeSessionCount: lists.sessions.length,
              totalSessionCount: lists.sessions.length,
              skillCount: 0,
              modelCount: 0,
            },
          };
        }),

        [at("GET", "/workspaces")]: route(async (_request, ctx) => {
          const lists = await listing(ctx);
          return { serverNow: Date.now(), workspaces: workspaceViews(lists), summaries: workspaceSummaries(lists) };
        }),
        [at("GET", "/sessions/recent")]: route(async (_request, ctx) => {
          const lists = await listing(ctx);
          return { sessions: lists.sessions.map((row) => sessionView(row, lists)) };
        }),
        [at("GET", "/workspaces/:workspace/sessions")]: route(async (request, ctx) => {
          const lists = await listing(ctx);
          const here = lists.sessions.filter((row) => workspaceIdOf(row, lists.projects) === request.params.workspace);
          return { serverNow: Date.now(), workspaceId: request.params.workspace, sessions: here.map((row) => sessionView(row, lists)) };
        }),
        [at("GET", "/workspaces/:workspace/session-buckets")]: route(async (request) => ({
          workspaceId: request.params.workspace,
          status: "stopped",
          beforeMs: Number(request.query.get("beforeMs") ?? Date.now()),
          serverNow: Date.now(),
          buckets: [],
        })),
        [at("GET", "/workspaces/:workspace/attention")]: route(async (request) => ({
          workspaceId: request.params.workspace,
          serverNow: Date.now(),
          attention: { asks: [] },
        })),
        [at("GET", "/workspaces/:workspace/worktrees")]: route(async () => ({ worktrees: [] })),
        [at("GET", "/skills")]: route(async () => ({ skills: [] })),
        [at("GET", "/server/provider-quotas")]: route(async () => ({ providers: [], fetchedAt: Date.now() })),
        [at("GET", "/models")]: route(async (_request, ctx) => ({
          models: (await newModels(ctx)).map(({ id, name, provider, contextWindow }) => ({ id, name, provider, contextWindow })),
        })),

        [at("POST", "/workspaces/:workspace/sessions")]: route(async (request, ctx) => {
          const body = await bodyOf(request);
          const wanted = typeof body.model === "string" ? body.model : undefined;
          const model = wanted ? (await newModels(ctx)).find(({ id }) => id === wanted) : undefined;
          if (wanted && !model) throw new Error(`Pi Roam has no model ${wanted}.`);
          const thinking = model?.reasoning ? (typeof body.thinking === "string" ? body.thinking : "medium") : "off";
          const id = await createSession(ctx, request.params.workspace ?? "", {
            ...(typeof body.name === "string" && body.name.trim() ? { name: body.name.trim() } : {}),
            ...(model ? { model: { provider: model.thing, model: model.model, thinking } } : {}),
          });
          const prompt = typeof body.prompt === "string" ? body.prompt : "";
          if (prompt.trim()) {
            const { feed } = await openSession(ctx, id);
            const mentions = mentionsOf((body.attachments as { id: string; name: string }[] | undefined) ?? []);
            const parts = [prompt, ...mentions.flatMap((mention) => [" ", mention])];
            await allowed(withTicks(feed, "send"), "send to it").submit({ parts, whenBusy: "followUp", requestId: uuidv7() }, ctx);
          }
          const now = Date.now();
          const project = request.params.workspace ?? "";
          return json(
            {
              session: {
                id, workspaceId: project, name: typeof body.name === "string" && body.name ? body.name : "New session",
                status: prompt.trim() ? "busy" : "ready", createdAt: now, lastActivity: now, messageCount: 0,
                tokens: { input: 0, output: 0 }, cost: 0, runtime: "oppi", engine: "durable", ...(model ? { model: model.id } : {}),
              },
              prompted: prompt.trim() !== "",
            },
            201,
          );
        }),
        ...Object.fromEntries(
          ["/sessions/:session", session].map((path) => [
            at("GET", path),
            route(async (request, ctx) => {
              const lists = await listing(ctx);
              const row = lists.sessions.find((each) => each.row === request.params.session);
              return row && { session: sessionView(row, lists) };
            }),
          ]),
        ),
        [at("GET", "/sessions/:session/dialogs")]: route(async () => ({ dialogs: [], serverNow: Date.now() })),
        [at("POST", `${session}/stop`)]: route(async (request, ctx) => {
          const { feed } = await openSession(ctx, request.params.session ?? "");
          await allowed(withTicks(feed, "stop"), "stop it").abort(ctx);
          const lists = await listing(ctx);
          const row = lists.sessions.find((each) => each.row === request.params.session);
          return { ok: true, ...(row ? { session: { ...sessionView(row, lists), status: "ready" } } : {}) };
        }),
        [at("DELETE", session)]: route(async (request, ctx) => {
          await archive(ctx, request.params.session ?? "");
          return { ok: true };
        }),
        [at("GET", `${session}/tool-output/:call`)]: route((request, ctx) => toolOutput(request, ctx)),
        [at("POST", `${session}/attachments`)]: route(async (request) => json(createUpload(request.params.session ?? "", await bodyOf(request)), 201)),
        [at("PUT", `${session}/attachments/:attachment/content`)]: route((request, ctx) => receiveUpload(request, port(), ctx)),
        // The app loads a picture by its session alone, and an upload's bytes by the full path.
        ...Object.fromEntries(
          ["/sessions/:session/attachments/:attachment", `${session}/attachments/:attachment/content`].map((path) => [
            at("GET", path),
            route((request, ctx) => attachmentContent(request, port(), ctx)),
          ]),
        ),
        // Without these, Roam answers an address nobody serves with its own page, which the app can't read.
        ...Object.fromEntries(
          ["GET", "POST", "PUT", "DELETE", "HEAD"].map((method) => [at(method, "/*"), route(async () => undefined)]),
        ),
      },
    });
  });
});

/** A tool result's whole text, for a row that got only its start. */
async function toolOutput(request: HttpRequest, ctx: Ctx): Promise<JsonRecord | undefined> {
  const { feed } = await openSession(ctx, request.params.session ?? "");
  const read = allowed(withTicks(feed, "read"), "read it");
  let maxEntry: number | undefined;
  for (;;) {
    const page = await read.entries({ order: "descending", limit: 100, ...(maxEntry ? { maxEntry: maxEntry as never } : {}) }, ctx);
    const entries = page.items as Entry[];
    for (const entry of entries)
      for (const message of entry.model ?? [])
        if (message.role === "toolResult" && message.toolCallId === request.params.call) {
          const blocks = (message.content as readonly JsonRecord[] | undefined) ?? [];
          const output = blocks.flatMap((block) => (block.type === "text" ? [String(block.text)] : [])).join("\n");
          return { toolCallId: request.params.call, output, isError: message.isError === true };
        }
    const oldest = Math.min(...entries.map(({ id }) => id));
    if (!page.more || oldest <= 1) return undefined;
    maxEntry = oldest - 1;
  }
}
