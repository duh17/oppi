import { chmodSync, existsSync, mkdirSync, rmSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import type { Credential, Provider } from "@earendil-works/pi-ai";
import { builtinProviders } from "@earendil-works/pi-ai/providers/all";
import { VaultCertificateAuthority } from "./ca.js";
import { VaultError } from "./errors.js";
import { createLogger } from "../logger.js";
import type { VaultPaths } from "./paths.js";
import { peerUidOfSocket } from "./peer-credentials.js";
import { VaultProxy } from "./proxy.js";
import {
  approvableRequest,
  approvalCommandFor,
  buildBuiltinRoutes,
  readAdminRoutes,
  type RefusedRequest,
} from "./routes.js";
import {
  runBrokerSignIn,
  type ActiveBrokerSignIn,
  type BrokerTestDnsLookup,
  type BrokerTestProviderLogin,
} from "./sign-in.js";
import { VaultStore } from "./store.js";
import type {
  VaultBrokerStatus,
  VaultControlErrorCode,
  VaultControlRequest,
  VaultCredentialChange,
  VaultRoute,
  VaultWaitingRoute,
} from "./types.js";

const log = createLogger({ base: { component: "vault_broker" } });
const MAX_CONTROL_LINE = 16 * 1024 * 1024;
const CONTROL_IDLE_TIMEOUT_MS = 15_000;
/** Refused requests kept for the status screen: the most recent ones, for a day. */
export const MAX_WAITING_ROUTES = 50;
export const WAITING_ROUTE_TTL_MS = 24 * 60 * 60 * 1000;
/** Credential changes kept for status, newest first. */
export const MAX_RECENT_CHANGES = 20;

export interface VaultBrokerOptions {
  paths: VaultPaths;
  ownerUid: number;
  roleUid?: number;
  testMode?: boolean;
  oauthRefresh?: (providerId: string, credential: Credential) => Promise<Credential>;
  /** Test-only (`testMode: true` only) replacement for built-in provider `login` during `signIn`. */
  providerLogin?: BrokerTestProviderLogin;
  /** Test-only (`testMode: true` only) DNS lookup override for Copilot enterprise domain checks. */
  testSignInDnsLookup?: BrokerTestDnsLookup;
  /** Test-only (`testMode: true` only) subset/override of built-in providers the broker knows. */
  testProviders?: readonly Provider[];
  testUpstreamOverrides?: Record<string, { host: string; port: number }>;
  testUpstreamPortOverrides?: Record<string, number>;
  testInsecureUpstream?: boolean;
  now?: () => number;
}

interface WaitingEntry extends RefusedRequest {
  firstSeenAt: number;
  lastSeenAt: number;
  count: number;
}

function waitingRoute(entry: RefusedRequest): VaultWaitingRoute {
  return {
    ...(entry.providerId ? { providerId: entry.providerId } : {}),
    origin: entry.origin,
    ...(entry.method ? { method: entry.method } : {}),
    ...(entry.path ? { path: entry.path } : {}),
    approvalCommand: approvalCommandFor(entry),
  };
}

export class VaultBroker {
  private readonly store: VaultStore;
  private readonly ca: VaultCertificateAuthority;
  private readonly proxy: VaultProxy;
  private readonly builtinRoutes: VaultRoute[];
  private readonly providersById: ReadonlyMap<string, Provider>;
  private readonly knownProviders: string[];
  private readonly knownProviderSet: ReadonlySet<string>;
  private readonly activeSignIns = new Map<string, ActiveBrokerSignIn>();
  private readonly waiting = new Map<string, WaitingEntry>();
  private readonly recentChanges: VaultCredentialChange[] = [];
  /** Every change since start, so changes pushed out of `recentChanges` still show. */
  private changeCount = 0;
  private readonly now: () => number;
  private readonly sockets = new Set<Socket>();
  private controlServer: Server | undefined;
  private started = false;

  constructor(private readonly options: VaultBrokerOptions) {
    this.store = new VaultStore(options.paths, {
      ...(options.oauthRefresh ? { oauthRefresh: options.oauthRefresh } : {}),
      // Every stored or removed credential, whoever asked: the owner sees changes an agent made.
      onNotice: (notice) => {
        this.changeCount += 1;
        this.recentChanges.unshift({ ...notice, at: this.now() });
        this.recentChanges.length = Math.min(this.recentChanges.length, MAX_RECENT_CHANGES);
      },
    });
    this.ca = new VaultCertificateAuthority(options.paths);
    this.now = options.now ?? Date.now;
    const providers =
      options.testMode === true && options.testProviders
        ? [...options.testProviders]
        : builtinProviders();
    this.providersById = new Map(providers.map((provider) => [provider.id, provider]));
    this.knownProviders = providers.map((provider) => provider.id).sort();
    this.knownProviderSet = new Set(this.knownProviders);
    this.builtinRoutes = buildBuiltinRoutes(providers);
    this.proxy = new VaultProxy({
      paths: options.paths,
      store: this.store,
      ca: this.ca,
      ownerUid: options.ownerUid,
      ...(options.testMode ? { testMode: true } : {}),
      routes: () => this.currentRoutes(),
      onWaitingRoute: (entry) => this.recordWaiting(entry),
      ...(options.testUpstreamOverrides
        ? { testUpstreamOverrides: options.testUpstreamOverrides }
        : {}),
      ...(options.testUpstreamPortOverrides
        ? { testUpstreamPortOverrides: options.testUpstreamPortOverrides }
        : {}),
      ...(options.testInsecureUpstream ? { testInsecureUpstream: true } : {}),
    });
  }

  private currentRoutes(): VaultRoute[] {
    const routes = new Map<string, VaultRoute>();
    for (const route of [
      ...this.builtinRoutes,
      ...this.store.derivedCopilotRoutes(),
      ...readAdminRoutes(this.options.paths),
    ]) {
      const key = [
        route.providerId,
        route.origin,
        route.pathPrefix,
        [...route.methods].sort().join(","),
        // An owner approval for another header must not be dropped as a copy of a built-in route.
        [...route.credentialHeaders].sort().join(","),
      ].join("|");
      if (!routes.has(key)) routes.set(key, route);
    }
    return [...routes.values()];
  }

  /**
   * Keep a refused request for the status screen, reduced to what an approval may name, and
   * return it with its approval command; undefined when it could never be approved.
   */
  private recordWaiting(request: RefusedRequest): VaultWaitingRoute | undefined {
    const entry = approvableRequest(request, this.knownProviderSet);
    if (!entry) return undefined;
    const key = [
      entry.providerId ?? "",
      entry.origin,
      entry.method ?? "",
      entry.path ?? "",
      entry.credentialHeader ?? "",
    ].join("|");
    const now = this.now();
    this.pruneWaiting(now);
    const existing = this.waiting.get(key);
    if (existing) {
      existing.lastSeenAt = now;
      existing.count += 1;
    } else {
      if (this.waiting.size >= MAX_WAITING_ROUTES) {
        let oldestKey: string | undefined;
        let oldestSeen = Number.POSITIVE_INFINITY;
        for (const [candidate, waiting] of this.waiting) {
          if (waiting.lastSeenAt < oldestSeen) {
            oldestSeen = waiting.lastSeenAt;
            oldestKey = candidate;
          }
        }
        if (oldestKey !== undefined) this.waiting.delete(oldestKey);
      }
      this.waiting.set(key, { ...entry, firstSeenAt: now, lastSeenAt: now, count: 1 });
      log.info("vault.route_waiting", {
        providerId: entry.providerId ?? null,
        origin: entry.origin,
        method: entry.method ?? null,
        path: entry.path ?? null,
      });
    }
    return waitingRoute(entry);
  }

  private pruneWaiting(now: number): void {
    for (const [key, entry] of this.waiting) {
      if (now - entry.lastSeenAt > WAITING_ROUTE_TTL_MS) this.waiting.delete(key);
    }
  }

  waitingRoutes(): VaultWaitingRoute[] {
    this.pruneWaiting(this.now());
    return [...this.waiting.values()].map(waitingRoute);
  }

  private syncCa(): void {
    this.ca.syncPermittedHosts(this.currentRoutes().map((route) => new URL(route.origin).hostname));
  }

  status(): VaultBrokerStatus {
    const routes = this.currentRoutes();
    this.ca.syncPermittedHosts(routes.map((route) => new URL(route.origin).hostname));
    return {
      knownProviders: this.knownProviders,
      credentials: this.store.list(),
      // Which header a route takes its credential in stays inside the broker.
      routes: routes.map(({ credentialHeaders: _credentialHeaders, ...route }) => route),
      waitingRoutes: this.waitingRoutes(),
      recentChanges: this.recentChanges.map((change) => ({ ...change })),
      changeCount: this.changeCount,
    };
  }

  async start(): Promise<void> {
    if (this.started) return;
    await this.store.load();
    this.ca.initialize();
    this.syncCa();
    await this.startControlServer();
    await this.proxy.start();
    this.started = true;
    log.info("vault.broker_started", { testMode: this.options.testMode === true });
  }

  private async startControlServer(): Promise<void> {
    const { paths } = this.options;
    mkdirSync(paths.runDir, { recursive: true, mode: paths.mode === "test" ? 0o700 : 0o750 });
    if (existsSync(paths.controlSocketPath)) {
      try {
        rmSync(paths.controlSocketPath, { force: true });
      } catch {
        /* stale socket from a previous run */
      }
    }
    const controlServer = createServer((socket) => {
      this.sockets.add(socket);
      socket.once("close", () => this.sockets.delete(socket));
      socket.on("error", () => socket.destroy());
      void this.handleControlConnection(socket);
    });
    this.controlServer = controlServer;
    await new Promise<void>((resolve, reject) => {
      controlServer.once("error", reject);
      controlServer.listen(paths.controlSocketPath, () => {
        controlServer.off("error", reject);
        try {
          chmodSync(paths.controlSocketPath, paths.mode === "test" ? 0o600 : 0o660);
        } catch {
          /* socket mode stays umask-derived */
        }
        resolve();
      });
    });
  }

  private async handleControlConnection(socket: Socket): Promise<void> {
    socket.setTimeout(CONTROL_IDLE_TIMEOUT_MS, () => socket.destroy());
    const uid = await peerUidOfSocket(socket, this.options.paths, {
      testMode: this.options.testMode === true,
    });
    if (uid === undefined || uid !== this.options.ownerUid) {
      socket.end(
        `${JSON.stringify({ ok: false, code: "forbidden", error: "Caller user is not the vault owner" })}\n`,
      );
      return;
    }
    let buffer = "";
    let handled = false;
    socket.setEncoding("utf8");
    const onInitialData = (chunk: string): void => {
      if (handled) return;
      buffer += chunk;
      if (Buffer.byteLength(buffer) > MAX_CONTROL_LINE) {
        handled = true;
        socket.off("data", onInitialData);
        socket.setTimeout(0);
        socket.end(
          `${JSON.stringify({ ok: false, code: "bad_request", error: "Control request is too large" })}\n`,
        );
        return;
      }
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      handled = true;
      socket.off("data", onInitialData);
      socket.setTimeout(0);
      const line = buffer.slice(0, newline);
      const remainder = buffer.slice(newline + 1);
      void this.answerControl(socket, line, remainder, uid);
    };
    socket.on("data", onInitialData);
    socket.on("error", () => socket.destroy());
  }

  private async answerControl(
    socket: Socket,
    line: string,
    remainder: string,
    callerUid: number,
  ): Promise<void> {
    let parsed: unknown;
    try {
      parsed = JSON.parse(line);
    } catch {
      socket.end(
        `${JSON.stringify({ ok: false, code: "bad_request", error: "Invalid JSON control request" })}\n`,
      );
      return;
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      socket.end(
        `${JSON.stringify({ ok: false, code: "bad_request", error: "Control request must be an object" })}\n`,
      );
      return;
    }
    const request = parsed as VaultControlRequest;
    if (request.op === "signIn") {
      await runBrokerSignIn({
        socket,
        initialRemainder: remainder,
        request,
        callerUid,
        providersById: this.providersById,
        store: this.store,
        syncCa: () => this.syncCa(),
        activeSignIns: this.activeSignIns,
        ...(this.options.testMode === true && this.options.providerLogin
          ? { testProviderLogin: this.options.providerLogin }
          : {}),
        ...(this.options.testMode === true && this.options.testSignInDnsLookup
          ? { testDnsLookup: this.options.testSignInDnsLookup }
          : {}),
      });
      return;
    }

    let response: string;
    try {
      const result = await this.dispatch(request, callerUid);
      response = `${JSON.stringify({ ok: true, result })}\n`;
    } catch (error) {
      const code: VaultControlErrorCode = error instanceof VaultError ? error.code : "bad_request";
      const message = error instanceof Error ? error.message : String(error);
      response = `${JSON.stringify({ ok: false, code, error: message })}\n`;
    }
    socket.end(response);
  }

  private async dispatch(request: VaultControlRequest, callerUid: number): Promise<unknown> {
    switch (request.op) {
      case "health":
        return { ok: true };
      case "put":
      case "migrationPut": {
        if (typeof request.providerId !== "string" || typeof request.credential !== "object") {
          throw new VaultError("bad_request", "put needs providerId and credential");
        }
        if (
          request.op === "migrationPut" &&
          (typeof request.sourceHash !== "string" || !/^[0-9a-f]{64}$/.test(request.sourceHash))
        ) {
          throw new VaultError("bad_request", "migrationPut needs the source entry's sha256");
        }
        // Only providers the broker has routes for: made-up names would only crowd real changes
        // out of the status list.
        if (!this.knownProviderSet.has(request.providerId)) {
          throw new VaultError(
            "refused",
            "The vault holds credentials for built-in providers only",
          );
        }
        await this.store.put(
          request.providerId,
          request.credential,
          request.op === "migrationPut" ? { migratedSourceHash: request.sourceHash } : {},
        );
        this.syncCa();
        log.info("vault.credential_changed", {
          providerId: request.providerId,
          action: request.op === "migrationPut" ? "migrate" : "put",
          callerUid,
        });
        return { stored: true };
      }
      case "migrationState":
        return this.store.migrationState();
      case "migrationComplete":
        await this.store.completeMigration(this.knownProviders);
        return { completed: true };
      case "delete": {
        if (typeof request.providerId !== "string") {
          throw new VaultError("bad_request", "delete needs providerId");
        }
        await this.store.delete(request.providerId);
        this.syncCa();
        log.info("vault.credential_changed", {
          providerId: request.providerId,
          action: "delete",
          callerUid,
        });
        return { deleted: true };
      }
      case "list":
        return this.store.list();
      case "ensureFresh": {
        if (typeof request.providerId !== "string") {
          throw new VaultError("bad_request", "ensureFresh needs providerId");
        }
        const credential = await this.store.ensureFresh(
          request.providerId,
          typeof request.minValidityMs === "number" && Number.isFinite(request.minValidityMs)
            ? Math.max(0, request.minValidityMs)
            : 0,
        );
        return { credential: credential ?? null };
      }
      case "status":
        return this.status();
      default:
        throw new VaultError("bad_request", "Unknown vault control operation");
    }
  }

  async stop(): Promise<void> {
    if (!this.started) return;
    this.started = false;
    const active = [...this.activeSignIns.values()];
    for (const signIn of active) signIn.cancel("Vault broker stopped");
    if (active.length > 0) {
      await Promise.allSettled(active.map((signIn) => signIn.done));
    }
    await this.proxy.stop();
    for (const socket of this.sockets) socket.destroy();
    this.sockets.clear();
    const server = this.controlServer;
    this.controlServer = undefined;
    if (server) await new Promise<void>((resolve) => server.close(() => resolve()));
    try {
      rmSync(this.options.paths.controlSocketPath, { force: true });
    } catch {
      /* already gone */
    }
  }
}
