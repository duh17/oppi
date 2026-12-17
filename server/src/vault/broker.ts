import { createHash, randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, rmSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import type { Credential, Provider } from "@earendil-works/pi-ai";
import { builtinProviders } from "@earendil-works/pi-ai/providers/all";
import {
  normalizeRouteCredentialHeaders,
  PendingApprovalStore,
  type PendingApprovalOperation,
} from "./approvals.js";
import { readVaultApprovers, recordApproverCandidate } from "./approvers.js";
import { VaultCertificateAuthority } from "./ca.js";
import { VaultError } from "./errors.js";
import { createLogger } from "../logger.js";
import type { VaultPaths } from "./paths.js";
import { peerUidOfSocket } from "./peer-credentials.js";
import { VaultProxy } from "./proxy.js";
import { openSealedApiKey } from "./sealed.js";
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
  VaultApproveResult,
  VaultBrokerStatus,
  VaultControlErrorCode,
  VaultControlRequest,
  VaultCredentialChange,
  VaultRoute,
  VaultWaitingRoute,
  VaultWriteGateResult,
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
  /** Test-only (`testMode: true` only) OpenAI Codex callback port so tests never bind port 1455. */
  testCodexCallbackPort?: number;
  /** Test-only (`testMode: true` only) Anthropic preferred callback port so tests never bind port 53692. */
  testAnthropicPreferredPort?: number;
  /** Test-only (`testMode: true` only) subset/override of built-in providers the broker knows. */
  testProviders?: readonly Provider[];
  testUpstreamOverrides?: Record<string, { host: string; port: number }>;
  testUpstreamPortOverrides?: Record<string, number>;
  testInsecureUpstream?: boolean;
  now?: () => number;
}

interface WaitingEntry extends RefusedRequest {
  waitingKey: string;
  firstSeenAt: number;
  lastSeenAt: number;
  count: number;
}

function waitingKeyFor(entry: RefusedRequest): string {
  const canonical = [
    entry.providerId ?? "",
    entry.origin,
    entry.method ?? "",
    entry.path ?? "",
    entry.credentialHeader ?? "",
  ].join("|");
  return createHash("sha256").update(canonical, "utf8").digest("hex").slice(0, 24);
}

function isPhoneApprovableWaitingRoute(entry: RefusedRequest): boolean {
  const exactPath = entry.path?.split("?")[0];
  return Boolean(
    entry.providerId && entry.method && exactPath && exactPath !== "/" && entry.credentialHeader,
  );
}

function waitingRoute(
  entry: RefusedRequest,
  waitingKey = waitingKeyFor(entry),
  pendingApprovalId?: string,
): VaultWaitingRoute {
  return {
    ...(isPhoneApprovableWaitingRoute(entry) ? { waitingKey } : {}),
    ...(entry.providerId ? { providerId: entry.providerId } : {}),
    ...(pendingApprovalId ? { pendingApprovalId } : {}),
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
  private readonly pendingApprovals: PendingApprovalStore;
  private approvalChain: Promise<void> = Promise.resolve();
  private readonly recentChanges: VaultCredentialChange[] = [];
  /** Every change since start, so changes pushed out of `recentChanges` still show. */
  private changeCount = 0;
  /** Unique per broker start so pollers detect restarts even if changeCount matches or passes. */
  private readonly brokerStartId = randomUUID();
  private readonly now: () => number;
  private readonly sockets = new Set<Socket>();
  private controlServer: Server | undefined;
  private started = false;

  constructor(private readonly options: VaultBrokerOptions) {
    this.store = new VaultStore(options.paths, {
      ...(options.now ? { now: options.now } : {}),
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
    this.pendingApprovals = new PendingApprovalStore(this.now);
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
      ...this.store.phoneRoutes(),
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
    const key = waitingKeyFor(entry);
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
      this.waiting.set(key, {
        ...entry,
        waitingKey: key,
        firstSeenAt: now,
        lastSeenAt: now,
        count: 1,
      });
      log.info("vault.route_waiting", {
        providerId: entry.providerId ?? null,
        origin: entry.origin,
        method: entry.method ?? null,
        path: entry.path ?? null,
      });
    }
    return waitingRoute(entry, key);
  }

  private pruneWaiting(now: number): void {
    for (const [key, entry] of this.waiting) {
      if (now - entry.lastSeenAt > WAITING_ROUTE_TTL_MS) this.waiting.delete(key);
    }
  }

  waitingRoutes(): VaultWaitingRoute[] {
    this.pruneWaiting(this.now());
    const pendingByWaitingKey = this.pendingApprovals.pendingRouteApprovalIdsByWaitingKey();
    return [...this.waiting.values()].map((entry) =>
      waitingRoute(entry, entry.waitingKey, pendingByWaitingKey.get(entry.waitingKey)),
    );
  }

  private builtinOriginsForProvider(providerId: string): Set<string> {
    const origins = new Set<string>();
    for (const route of this.builtinRoutes) {
      if (route.providerId === providerId) origins.add(route.origin.toLowerCase());
    }
    return origins;
  }

  /**
   * Single write gate over EVERY store write and delete (`put`, `migrationPut`, `delete`,
   * `signIn` completion, and `sealedPut` in step 3). Only the broker's own OAuth refresh in
   * `store.ensureFresh` bypasses this gate.
   */
  private async gateStoreWrite(
    operation: Exclude<PendingApprovalOperation, { kind: "route_add" }>,
    callerUid: number,
  ): Promise<VaultWriteGateResult> {
    if (operation.kind !== "delete") {
      if (!this.knownProviderSet.has(operation.providerId)) {
        throw new VaultError("refused", "The vault holds credentials for built-in providers only");
      }
      this.store.validatePutInput(operation.providerId, operation.credential);
    } else {
      if (typeof operation.providerId !== "string" || operation.providerId.length === 0) {
        throw new VaultError("bad_request", "delete needs providerId");
      }
      if (
        !this.knownProviderSet.has(operation.providerId) &&
        !this.store.has(operation.providerId)
      ) {
        throw new VaultError("refused", "The vault holds credentials for built-in providers only");
      }
    }

    const approversState = readVaultApprovers(this.options.paths);
    if (approversState.gated) {
      const currentGen = this.store.generation(operation.providerId);
      if (operation.kind === "migration_put") {
        const existingPending = this.pendingApprovals.findMatchingMigrationPut(
          operation.providerId,
          operation.credential,
          currentGen,
        );
        if (existingPending) {
          return { pendingApproval: existingPending.id };
        }
      }
      const pending = this.pendingApprovals.create({
        brokerKeyId: this.store.brokerKey().brokerKeyId,
        operation,
        existingCredential: this.store.realCredential(operation.providerId),
        expectedGeneration: currentGen,
        builtinOriginsForProvider: this.builtinOriginsForProvider(operation.providerId),
      });
      log.info("vault.approval_pending", {
        id: pending.id,
        action: operation.kind,
        providerId: operation.providerId,
        callerUid,
      });
      return { pendingApproval: pending.id };
    }

    return this.executeCredentialOperation(operation, callerUid);
  }

  private async executeCredentialOperation(
    operation: Exclude<PendingApprovalOperation, { kind: "route_add" }>,
    callerUid: number,
  ): Promise<VaultWriteGateResult> {
    if (operation.kind === "delete") {
      await this.store.delete(operation.providerId);
      this.syncCa();
      log.info("vault.credential_changed", {
        providerId: operation.providerId,
        action: "delete",
        callerUid,
      });
      return { deleted: true };
    }
    await this.store.put(
      operation.providerId,
      operation.credential,
      operation.kind === "migration_put" ? { migratedSourceHash: operation.sourceHash } : {},
    );
    this.syncCa();
    log.info("vault.credential_changed", {
      providerId: operation.providerId,
      action: operation.kind === "migration_put" ? "migrate" : operation.kind,
      callerUid,
    });
    return { stored: true };
  }

  private executeApprovedRequest(
    input: { id: string; approverId: string; signature: string },
    callerUid: number,
  ): Promise<VaultApproveResult> {
    const run = this.approvalChain.then(() => this.runApprovedRequest(input, callerUid));
    this.approvalChain = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  private async runApprovedRequest(
    input: { id: string; approverId: string; signature: string },
    callerUid: number,
  ): Promise<VaultApproveResult> {
    const { record, approverId } = this.pendingApprovals.verifyAndConsume({
      paths: this.options.paths,
      brokerKeyId: this.store.brokerKey().brokerKeyId,
      id: input.id,
      approverId: input.approverId,
      signatureB64: input.signature,
      currentGeneration: (providerId) => this.store.generation(providerId),
    });
    const op = record.operation;
    if (op.kind === "route_add") {
      await this.store.addPhoneRoute({
        ...op.route,
        channel: "phone",
        approverId,
        approvedAt: this.now(),
      });
      this.waiting.delete(op.waitingKey);
      this.syncCa();
      log.info("vault.route_approved", {
        id: record.id,
        approverId,
        providerId: op.route.providerId,
        origin: op.route.origin,
        pathPrefix: op.route.pathPrefix,
        callerUid,
      });
      return {
        approved: true,
        id: record.id,
        action: op.kind,
        providerId: op.route.providerId,
      };
    }
    await this.executeCredentialOperation(op, callerUid);
    log.info("vault.approval_executed", {
      id: record.id,
      approverId,
      action: op.kind,
      providerId: op.providerId,
      callerUid,
    });
    return {
      approved: true,
      id: record.id,
      action: op.kind,
      providerId: op.providerId,
    };
  }

  private syncCa(): void {
    this.ca.syncPermittedHosts(this.currentRoutes().map((route) => new URL(route.origin).hostname));
  }

  status(): VaultBrokerStatus {
    const routes = this.currentRoutes();
    this.ca.syncPermittedHosts(routes.map((route) => new URL(route.origin).hostname));
    const approversState = readVaultApprovers(this.options.paths);
    const pending = this.pendingApprovals.list();
    return {
      brokerStartId: this.brokerStartId,
      knownProviders: this.knownProviders,
      credentials: this.store.list(),
      // Which header a route takes its credential in stays inside the broker.
      routes: routes.map(({ credentialHeaders: _credentialHeaders, ...route }) => route),
      waitingRoutes: this.waitingRoutes(),
      recentChanges: this.recentChanges.map((change) => ({ ...change })),
      changeCount: this.changeCount,
      migratedProviders: this.store.migratedProviders(),
      approverCount: approversState.approvers.length,
      approvalsGated: approversState.gated,
      ...(approversState.status === "untrusted" ? { approversError: approversState.error } : {}),
      pendingApprovalCount: pending.length,
    };
  }

  async start(): Promise<void> {
    if (this.started) return;
    // OAuth callback servers inside the broker must always bind loopback only,
    // and OAuth endpoints must never be redirected by environment overrides.
    delete process.env.PI_OAUTH_CALLBACK_HOST;
    delete process.env.KIMI_CODE_OAUTH_HOST;
    delete process.env.KIMI_OAUTH_HOST;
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
        commitCredential: (providerId, credential) =>
          this.gateStoreWrite({ kind: "sign_in", providerId, credential }, callerUid),
        activeSignIns: this.activeSignIns,
        ...(this.options.testMode === true && this.options.providerLogin
          ? { testProviderLogin: this.options.providerLogin }
          : {}),
        ...(this.options.testMode === true && this.options.testSignInDnsLookup
          ? { testDnsLookup: this.options.testSignInDnsLookup }
          : {}),
        ...(this.options.testMode === true && this.options.testCodexCallbackPort !== undefined
          ? { testCodexCallbackPort: this.options.testCodexCallbackPort }
          : {}),
        ...(this.options.testMode === true && this.options.testAnthropicPreferredPort !== undefined
          ? { testAnthropicPreferredPort: this.options.testAnthropicPreferredPort }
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
      case "brokerKey":
        return this.store.brokerKey();
      case "enrollCandidate": {
        if (typeof request.publicKeyX963 !== "string" || typeof request.label !== "string") {
          throw new VaultError("bad_request", "enrollCandidate needs publicKeyX963 and label");
        }
        const candidate = recordApproverCandidate(
          this.options.paths,
          { publicKeyX963: request.publicKeyX963, label: request.label },
          this.now,
        );
        log.info("vault.approver_candidate_recorded", {
          id: candidate.id,
          callerUid,
        });
        return candidate;
      }
      case "approvals":
        return this.pendingApprovals.list();
      case "requestRouteApproval": {
        if (typeof request.waitingKey !== "string" || request.waitingKey.length === 0) {
          throw new VaultError("bad_request", "requestRouteApproval needs waitingKey");
        }
        const approversState = readVaultApprovers(this.options.paths);
        if (!approversState.gated) {
          throw new VaultError(
            "refused",
            "No vault approver is enrolled; approve routes with the admin CLI",
          );
        }
        this.pruneWaiting(this.now());
        const entry = this.waiting.get(request.waitingKey);
        if (!entry) {
          throw new VaultError("not_found", "Waiting route not found or expired");
        }
        if (!entry.providerId) {
          throw new VaultError(
            "bad_request",
            "Waiting route has no provider id; approve with the admin CLI",
          );
        }
        const exactPath = entry.path?.split("?")[0];
        if (!entry.method || !exactPath || exactPath === "/" || !entry.credentialHeader) {
          throw new VaultError(
            "refused",
            "Waiting route has no exact request method, path or credential header; approve it with the admin CLI",
          );
        }
        const pending = this.pendingApprovals.create({
          brokerKeyId: this.store.brokerKey().brokerKeyId,
          operation: {
            kind: "route_add",
            waitingKey: entry.waitingKey,
            route: {
              providerId: entry.providerId,
              origin: entry.origin,
              pathPrefix: exactPath,
              methods: [entry.method.toUpperCase()],
              reason: `Approved on phone for ${entry.providerId}`,
              credentialHeaders: normalizeRouteCredentialHeaders(entry.credentialHeader),
            },
          },
          builtinOriginsForProvider: this.builtinOriginsForProvider(entry.providerId),
        });
        log.info("vault.approval_pending", {
          id: pending.id,
          action: "route_add",
          providerId: entry.providerId,
          origin: entry.origin,
          callerUid,
        });
        return { pendingApproval: pending.id, payloadB64: pending.payloadB64 };
      }
      case "sealedPut": {
        if (
          typeof request.providerId !== "string" ||
          typeof request.enc !== "string" ||
          typeof request.ct !== "string"
        ) {
          throw new VaultError("bad_request", "sealedPut needs providerId, enc, and ct");
        }
        if (!this.knownProviderSet.has(request.providerId)) {
          throw new VaultError(
            "refused",
            "The vault holds credentials for built-in providers only",
          );
        }
        const approversState = readVaultApprovers(this.options.paths);
        if (!approversState.gated) {
          throw new VaultError(
            "refused",
            "No vault approver is enrolled; enroll a phone approver before sealing keys",
          );
        }
        const brokerKeyId = this.store.brokerKey().brokerKeyId;
        const { apiKey, sealedDigest } = await openSealedApiKey({
          brokerSeed: this.store.brokerKeySeed(),
          brokerKeyId,
          providerId: request.providerId,
          encB64: request.enc,
          ctB64: request.ct,
        });
        const credential: Credential = { type: "api_key", key: apiKey };
        this.store.validatePutInput(request.providerId, credential);
        const pending = this.pendingApprovals.create({
          brokerKeyId,
          operation: {
            kind: "sealed_put",
            providerId: request.providerId,
            credential,
            sealedDigest,
          },
          existingCredential: this.store.realCredential(request.providerId),
          expectedGeneration: this.store.generation(request.providerId),
          builtinOriginsForProvider: this.builtinOriginsForProvider(request.providerId),
        });
        log.info("vault.approval_pending", {
          id: pending.id,
          action: "sealed_put",
          providerId: request.providerId,
          callerUid,
        });
        return { pendingApproval: pending.id, payloadB64: pending.payloadB64 };
      }
      case "approve": {
        if (
          typeof request.id !== "string" ||
          typeof request.approverId !== "string" ||
          typeof request.signature !== "string"
        ) {
          throw new VaultError("bad_request", "approve needs id, approverId, and signature");
        }
        return this.executeApprovedRequest(
          { id: request.id, approverId: request.approverId, signature: request.signature },
          callerUid,
        );
      }
      case "removeRoute": {
        if (request.providerId !== undefined && typeof request.providerId !== "string") {
          throw new VaultError("bad_request", "removeRoute providerId must be a string");
        }
        if (request.origin !== undefined && typeof request.origin !== "string") {
          throw new VaultError("bad_request", "removeRoute origin must be a string");
        }
        if (request.pathPrefix !== undefined && typeof request.pathPrefix !== "string") {
          throw new VaultError("bad_request", "removeRoute pathPrefix must be a string");
        }
        if (!request.providerId && !request.origin && !request.pathPrefix) {
          throw new VaultError(
            "bad_request",
            "removeRoute requires at least one of providerId, origin, or pathPrefix",
          );
        }
        const removed = await this.store.removePhoneRoutes({
          ...(request.providerId ? { providerId: request.providerId } : {}),
          ...(request.origin ? { origin: request.origin } : {}),
          ...(request.pathPrefix ? { pathPrefix: request.pathPrefix } : {}),
        });
        if (removed > 0) this.syncCa();
        log.info("vault.phone_routes_removed", {
          removed,
          providerId: request.providerId ?? null,
          origin: request.origin ?? null,
          callerUid,
        });
        return { removed };
      }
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
        return this.gateStoreWrite(
          request.op === "migrationPut"
            ? {
                kind: "migration_put",
                providerId: request.providerId,
                credential: request.credential,
                sourceHash: request.sourceHash,
              }
            : {
                kind: "put",
                providerId: request.providerId,
                credential: request.credential,
              },
          callerUid,
        );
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
        return this.gateStoreWrite({ kind: "delete", providerId: request.providerId }, callerUid);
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
