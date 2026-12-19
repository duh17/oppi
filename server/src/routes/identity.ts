import { timingSafeEqual } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import { hostname } from "node:os";

import { generateInvite } from "../invite.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "../security.js";
import { createLogger } from "../logger.js";
import { normalizeIp, trustConfigFromServerConfig } from "../proxy-config.js";
import { isLocalRequest, requestClientIp, resolveRequestProvenance } from "../request-trust.js";
import { deviceKeyThumbprint } from "../device-pairing.js";
import { normalizeDeviceName, parseDevicePublicKey } from "../storage/device-auth.js";
import { inviteHostForTlsMode, proveSameTailscaleUser } from "../tailscale-whois.js";
import { SourceRateLimiter } from "../source-rate-limit.js";
import { internalUrlViewSchemes } from "../internal-urls.js";
import { defaultSessionEngine } from "../agent-launch-service.js";
import { readyVoiceFeatures } from "../voice-backend-health.js";
import type { HostCapabilities } from "../host-facilities.js";
import { SCREENS_VERSION } from "../plugin-screens.js";
import { loadedViews, viewListings } from "../plugin-views.js";
import { serverFeatures } from "../server-features.js";
import { MAX_WORKSPACE_FILE_EDIT_BYTES } from "../file-serving-policy.js";
import { isDeviceAccessPrincipal, type RequestPrincipal } from "../request-principal.js";
import { checkPushRegistration } from "../push/registration.js";
import type {
  ModelJobsCapability,
  PushRegistrationRequest,
  ServerSurfacesCapability,
  WorkspaceFileEditingCapability,
} from "../types.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";
import {
  aggregateDailyDetail,
  aggregateStats,
  getActiveSessions,
  getMemoryStats,
  parseRange,
  parseTzOffset,
} from "../server-stats.js";

const PAIRING_MAX_FAILURES = 5;
const PAIRING_WINDOW_MS = 60_000;
const PAIRING_COOLDOWN_MS = 120_000;
const AUTH_BOOTSTRAP_MAX_BYTES = 16 * 1024;
const CHALLENGE_WINDOW_MS = 60_000;
const CHALLENGE_MAX_PER_WINDOW = 8;
/**
 * `POST /pair/code` per source, wrong or right: room for a retry or two, nowhere near enough to
 * guess a 60-bit code. Wrong codes also count toward the pairing failure lockout.
 */
const PAIR_CODE_WINDOW_MS = 60_000;
const PAIR_CODE_MAX_PER_WINDOW = 10;
/** Concurrent `tailscale` proofs; taken before spawn so 503/hangs cannot flood. */
const TAILSCALE_PROOF_MAX_CONCURRENT = 2;

const log = createLogger({ base: { component: "route_identity" } });

export function createIdentityRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const pairingFailuresBySource = new Map<string, number[]>();
  const pairingBlockedUntilBySource = new Map<string, number>();
  const challengeLimiter = new SourceRateLimiter(CHALLENGE_WINDOW_MS, CHALLENGE_MAX_PER_WINDOW);
  const pairCodeLimiter = new SourceRateLimiter(PAIR_CODE_WINDOW_MS, PAIR_CODE_MAX_PER_WINDOW);
  let tailscaleProofInFlight = 0;
  function currentTrustConfig(): ReturnType<typeof trustConfigFromServerConfig> {
    const config = typeof ctx.storage.getConfig === "function" ? ctx.storage.getConfig() : {};
    return trustConfigFromServerConfig(config);
  }

  function pairingSourceKey(req: IncomingMessage): string {
    return resolveRequestProvenance(req, currentTrustConfig()).clientIdentity;
  }

  function prunePairingLimiters(now: number): void {
    const staleBefore = now - PAIRING_WINDOW_MS - PAIRING_COOLDOWN_MS;
    for (const [source, failures] of pairingFailuresBySource) {
      const last = failures.at(-1) ?? 0;
      const blockedUntil = pairingBlockedUntilBySource.get(source) ?? 0;
      if (blockedUntil > now) continue;
      if (last < staleBefore) {
        pairingFailuresBySource.delete(source);
        pairingBlockedUntilBySource.delete(source);
      }
    }
  }

  async function parseBootstrapBody<T>(
    req: IncomingMessage,
  ): Promise<{ ok: true; body: T } | { ok: false; status: number; error: string }> {
    try {
      const body = await helpers.parseBody<T>(req, { maxBytes: AUTH_BOOTSTRAP_MAX_BYTES });
      // Valid JSON that is not an object (null, array, primitive) would make handlers
      // throw on property access and surface as a 500 from the unauthenticated path.
      if (typeof body !== "object" || body === null || Array.isArray(body)) {
        return { ok: false, status: 400, error: "Invalid JSON" };
      }
      return { ok: true, body };
    } catch (error) {
      const message = error instanceof Error ? error.message : "Invalid JSON";
      if (message.includes("too large")) {
        return { ok: false, status: 413, error: "Request body too large" };
      }
      return { ok: false, status: 400, error: "Invalid JSON" };
    }
  }

  function isPairingRateLimited(source: string, now: number): boolean {
    const blockedUntil = pairingBlockedUntilBySource.get(source) || 0;
    if (blockedUntil > now) {
      return true;
    }

    if (blockedUntil > 0 && blockedUntil <= now) {
      pairingBlockedUntilBySource.delete(source);
      pairingFailuresBySource.delete(source);
    }

    return false;
  }

  function recordPairingFailure(source: string, now: number): void {
    const windowStart = now - PAIRING_WINDOW_MS;
    const failures = (pairingFailuresBySource.get(source) || []).filter((ts) => ts >= windowStart);
    failures.push(now);
    pairingFailuresBySource.set(source, failures);

    if (failures.length >= PAIRING_MAX_FAILURES) {
      pairingBlockedUntilBySource.set(source, now + PAIRING_COOLDOWN_MS);
    }
  }

  function clearPairingFailures(source: string): void {
    pairingFailuresBySource.delete(source);
    pairingBlockedUntilBySource.delete(source);
  }

  async function handlePair(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const source = pairingSourceKey(req);
    const now = Date.now();
    prunePairingLimiters(now);
    if (isPairingRateLimited(source, now)) {
      helpers.error(res, 429, "Too many invalid pairing attempts. Try again later.");
      return;
    }

    const parsed = await parseBootstrapBody<{
      pairingToken?: string;
      devicePublicKey?: unknown;
      deviceName?: string;
      credential?: unknown;
    }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const body = parsed.body;
    const pairingToken = typeof body.pairingToken === "string" ? body.pairingToken.trim() : "";
    // Without an invite, only a loaded auth.module approver can admit the device.
    if (!pairingToken && !ctx.pairing.customApproverAvailable) {
      helpers.error(res, 400, "pairingToken required");
      return;
    }

    // Pairing issues short-lived at_ credentials bound to a device P-256 key.
    // Old clients without device-key support must update and re-pair.
    if (body.devicePublicKey === undefined) {
      helpers.error(res, 400, "devicePublicKey required");
      return;
    }

    // Checked before any approver runs, so a malformed key never burns the invite.
    const publicKey = parseDevicePublicKey(body.devicePublicKey);
    if (!publicKey) {
      recordPairingFailure(source, now);
      if (pairingToken) helpers.error(res, 401, "Invalid or expired pairing token");
      else helpers.error(res, 400, "Invalid devicePublicKey");
      return;
    }
    const name = normalizeDeviceName(body.deviceName);
    const clientIp = requestClientIp(req, currentTrustConfig());
    const candidate = { publicKey, name };
    const outcome = pairingToken
      ? ctx.pairing.pairWithInvite(pairingToken, candidate, clientIp)
      : await ctx.pairing.pairWithCustom(candidate, {
          deviceName: name,
          devicePublicKey: publicKey,
          keyThumbprint: deviceKeyThumbprint(publicKey),
          credential: body.credential,
          ...(clientIp ? { clientIp } : {}),
          headers: req.headers,
        });
    switch (outcome.kind) {
      case "invalid":
        recordPairingFailure(source, now);
        helpers.error(res, 401, "Invalid or expired pairing token");
        return;
      case "denied":
        recordPairingFailure(source, now);
        log.warn("auth.custom_pairing_denied", { source });
        helpers.error(res, 403, outcome.reason ?? "pairing_denied");
        return;
      case "enrolled":
        clearPairingFailures(source);
        helpers.json(res, outcome.result);
        return;
      case "approval_required":
        clearPairingFailures(source);
        helpers.json(
          res,
          {
            status: "approval_required",
            approvalId: outcome.approvalId,
            pendingToken: outcome.pendingToken,
            expiresAt: outcome.expiresAt,
          },
          202,
        );
        return;
      case "busy":
        helpers.error(res, 429, "Too many pending pairing approvals");
        return;
    }
  }

  /**
   * A typed pairing code for the signed invite over its pairing token; the device then pairs
   * with that invite as with a link. Every wrong, expired, or used code gets the same 404, and the
   * code is never logged.
   */
  async function handlePairCode(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const source = pairingSourceKey(req);
    const now = Date.now();
    prunePairingLimiters(now);
    if (isPairingRateLimited(source, now) || pairCodeLimiter.tooMany(`ip:${source}`, now)) {
      log.warn("auth.code_refused", { source, reason: "rate_limited" });
      helpers.error(res, 429, "Too many pairing attempts. Try again later.");
      return;
    }
    const parsed = await parseBootstrapBody<{ code?: unknown }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const code = parsed.body.code;
    const claim =
      typeof code === "string"
        ? ctx.storage.claimPairingCode(code)
        : ({ ok: false, reason: "unknown" } as const);
    if (!claim.ok) {
      recordPairingFailure(source, now);
      log.warn("auth.code_refused", { source, reason: claim.reason });
      helpers.error(res, 404, "invalid_code");
      return;
    }
    log.info("auth.code_claimed", { source, ...(claim.label ? { label: claim.label } : {}) });
    helpers.json(res, { invite: claim.invite });
  }

  /** The device waiting for approval polls here; the first poll after approval enrolls it. */
  async function handlePairApprovalStatus(
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const source = pairingSourceKey(req);
    const now = Date.now();
    prunePairingLimiters(now);
    if (isPairingRateLimited(source, now)) {
      helpers.error(res, 429, "Too many invalid pairing attempts. Try again later.");
      return;
    }
    const parsed = await parseBootstrapBody<{ approvalId?: unknown; pendingToken?: unknown }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const { approvalId, pendingToken } = parsed.body;
    if (typeof approvalId !== "string" || !approvalId || typeof pendingToken !== "string") {
      helpers.error(res, 400, "approvalId and pendingToken required");
      return;
    }
    const status = ctx.pairing.status(approvalId, pendingToken);
    switch (status.kind) {
      case "pending":
        helpers.json(res, { status: "pending", expiresAt: status.expiresAt }, 202);
        return;
      case "enrolled":
        helpers.json(res, status.result);
        return;
      case "denied":
        helpers.error(res, 403, "pairing_denied");
        return;
      case "expired":
        helpers.error(res, 410, "pairing_expired");
        return;
      case "unknown":
        recordPairingFailure(source, now);
        helpers.error(res, 404, "unknown_approval");
        return;
    }
  }

  /** Approve or deny a waiting device. Device credentials only: the owner socket never approves. */
  async function handleSettlePairingApproval(
    req: IncomingMessage,
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
    approvalId: string,
    action: "approve" | "deny",
  ): Promise<void> {
    if (!isDeviceAccessPrincipal(principal)) {
      helpers.error(res, 403, "Pairing approval requires a paired device credential");
      return;
    }
    if (action === "deny") {
      if (!ctx.pairing.deny(approvalId, principal.deviceId)) {
        helpers.error(res, 404, "unknown_approval");
        return;
      }
      helpers.json(res, { ok: true });
      return;
    }
    const parsed = await parseBootstrapBody<{ signature?: unknown }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    switch (ctx.pairing.approve(approvalId, principal.deviceId, parsed.body.signature)) {
      case "approved":
        helpers.json(res, { ok: true });
        return;
      case "bad_signature":
        helpers.error(res, 401, "bad_signature");
        return;
      case "inactive_device":
        helpers.error(res, 403, "Unknown or revoked device");
        return;
      case "not_found":
        helpers.error(res, 404, "unknown_approval");
        return;
    }
  }

  async function handleTailscalePairInvite(
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    if (isLocalRequest(req) || isOwnerBearer(req, ctx.storage.getToken?.())) {
      helpers.error(res, 404, "Not found");
      return;
    }

    const config = ctx.storage.getConfig();
    if (config.publicUrl || config.auth?.tailscalePairing === false) {
      helpers.error(res, 404, "Not found");
      return;
    }
    // Forwarding metadata means the socket peer may be a relay, not the caller.
    if (
      ["forwarded", "x-forwarded-for", "x-forwarded-proto", "x-real-ip", "via"].some(
        (header) => header in req.headers,
      )
    ) {
      helpers.error(res, 403, "Tailscale pairing is not available through a reverse proxy");
      return;
    }
    const provenance = resolveRequestProvenance(req, trustConfigFromServerConfig(config));
    const source = provenance.clientIdentity;
    const now = Date.now();
    prunePairingLimiters(now);
    if (isPairingRateLimited(source, now)) {
      helpers.error(res, 429, "Too many invalid pairing attempts. Try again later.");
      return;
    }

    // Socket-peer whois would mint for every caller behind a same-owner proxy.
    if (provenance.trustedPeer) {
      recordPairingFailure(source, now);
      helpers.error(res, 403, "Tailscale pairing is not available through a reverse proxy");
      return;
    }

    const peerIp = provenance.socketPeer ?? normalizeIp(req.socket?.remoteAddress);
    if (!peerIp) {
      recordPairingFailure(source, now);
      helpers.error(res, 403, "Different Tailscale user");
      return;
    }

    if (tailscaleProofInFlight >= TAILSCALE_PROOF_MAX_CONCURRENT) {
      helpers.error(res, 429, "Too many Tailscale identity checks");
      return;
    }
    tailscaleProofInFlight += 1;
    try {
      const proof = await proveSameTailscaleUser(peerIp);
      if (!proof.ok) {
        if (proof.status === 403 || proof.status === 503) {
          recordPairingFailure(source, now);
        }
        helpers.error(res, proof.status, proof.reason);
        return;
      }

      const tlsMode = config.tls?.mode;
      if (!tlsMode || tlsMode === "disabled") {
        recordPairingFailure(source, now);
        helpers.error(res, 503, "HTTPS pairing requires TLS");
        return;
      }

      const inviteHost = inviteHostForTlsMode(tlsMode, proof);
      if (!inviteHost) {
        recordPairingFailure(source, now);
        helpers.error(
          res,
          503,
          tlsMode === "tailscale"
            ? "Tailscale hostname is unavailable"
            : "Same-user Tailscale pairing requires tls.mode=tailscale",
        );
        return;
      }

      try {
        const invite = generateInvite(
          ctx.storage,
          (override) => override?.trim() || inviteHost,
          shortInviteHostLabel,
          {
            hostOverride: inviteHost,
            pairingTokenTtlMs: 90_000,
            pairingOrigin: { method: "tailscale", source: proof.login },
            ignorePublicUrl: true,
            skipRenewal: true,
            tailnetSuffixes: proof.tailnetSuffixes,
          },
        );
        if (invite.scheme !== "https") {
          recordPairingFailure(source, now);
          helpers.error(res, 503, "HTTPS pairing requires TLS");
          return;
        }
        clearPairingFailures(source);
        helpers.json(res, invite);
      } catch (error: unknown) {
        const detail = error instanceof Error ? error.message : String(error);
        recordPairingFailure(source, now);
        helpers.error(res, 503, shortInviteFailureReason(detail));
      }
    } finally {
      if (tailscaleProofInFlight > 0) tailscaleProofInFlight -= 1;
    }
  }

  function handleGetMe(res: ServerResponse): void {
    // Keep a stable single-user identifier for iOS decoding.
    helpers.json(res, {
      user: "owner",
      name: ctx.storage.getOwnerName(),
    });
  }

  async function handleGetServerInfo(
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
  ): Promise<void> {
    const config = ctx.storage.getConfig();
    const workspaces = ctx.storage.listWorkspaces();
    const sessions = ctx.storage.listSessions();
    const activeIds = ctx.sessionRuntimes.getActiveSessionIds();
    const activeSessions = sessions.filter(
      (s) => s.status !== "stopped" && s.status !== "error" && activeIds.has(s.id),
    );
    const uptimeSeconds = Math.floor((Date.now() - ctx.serverStartedAt) / 1000);

    let identity: { fingerprint: string; keyId: string; algorithm: "ed25519" } | null;
    try {
      const material = ensureIdentityMaterial(identityConfigForDataDir(ctx.storage.getDataDir()));
      identity = {
        fingerprint: material.fingerprint,
        keyId: material.keyId,
        algorithm: material.algorithm,
      };
    } catch {
      identity = null;
    }

    const piCliVersion = typeof ctx.piCliVersion === "string" ? ctx.piCliVersion.trim() : "";
    const update = ctx.serverUpdate?.infoSnapshot();
    // A voice control appears only while its backend is `ready` (configured, credentialed,
    // and answering). Cached state: this never waits on a probe.
    const voiceBackends = await ctx.voiceBackendHealth.entries();
    const voiceReady = readyVoiceFeatures(voiceBackends);
    const host = ctx.hostFacilities?.();
    const hostShell = config.terminal?.hostShell !== false;
    const features = serverFeatures(config);
    // Plugin views whose feature and extension are on: what is loaded now. The first request
    // starts the plugins' load and never waits for it; until it ends the lists are empty and the
    // app keeps its own entries.
    void Promise.resolve()
      .then(() => ctx.sessions.pluginViews())
      .catch((error: unknown) => {
        log.warn("server_info.sidebar_unavailable", { error: String(error) });
      });
    const loaded = loadedViews();
    const views = viewListings(loaded, features);
    const warnings = await ctx.serverWarnings?.();
    helpers.json(res, {
      name: hostname(),
      version: ctx.serverVersion,
      // Owner only, which means the local Unix socket: install.sh (through
      // `oppi server status --json`) checks that the process it started is the one
      // holding the port. Devices and anything reaching the network listener never see it.
      ...(principal?.kind === "owner"
        ? { process: { pid: process.pid, ...ctx.networkListener?.() } }
        : {}),
      ...(update ? { update } : {}),
      ...(warnings && warnings.length > 0 ? { warnings } : {}),
      uptime: uptimeSeconds,
      os: process.platform,
      arch: process.arch,
      hostname: hostname(),
      nodeVersion: process.version,
      piVersion: ctx.piVersion,
      ...(piCliVersion && piCliVersion !== "unknown" ? { piCliVersion } : {}),
      configVersion: config.configVersion ?? 1,
      identity,
      // A cap appears only when the owner set one; otherwise free disk space is the limit.
      uploadProtocol: {
        version: 1,
        ...(config.uploadStore?.maxFileBytes !== undefined
          ? { maxFileBytes: config.uploadStore.maxFileBytes }
          : {}),
        ...(config.uploadStore?.maxTurnBytes !== undefined
          ? { maxTurnBytes: config.uploadStore.maxTurnBytes }
          : {}),
      },
      images: {
        autoResize: config.images?.autoResize ?? true,
      },
      capabilities: {
        sessionStream: { version: 1 },
        // A session that stops on an error keeps its first line, and `POST /sessions/{id}/dismiss`
        // (`oppi session dismiss`) clears it: the session reads idle. A client offers Dismiss and
        // lists stopped errors with the live ones only when this is here.
        sessionDismiss: { version: 1 },
        // Saved Agents state capabilities (tools, plugins, MCP servers, Skills, context) instead
        // of Pi tool lists and extension IDs. An older app writes the old shape and an older
        // server cannot read the new one, so both sides gate on this. v2: an Agent's tools are a
        // Pi tool set (`capabilities.tools`), where v1 had a coding tier (`capabilities.core`).
        // v3: `sessionDefaults.fallbackModels`, which Edit Agent shows only from this version.
        agentCapabilities: { version: 3 },
        workspaceFileEditing: {
          version: 1,
          maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES,
        } satisfies WorkspaceFileEditingCapability,
        // `/files/current?origin=skill`: the same editor contract on an editable Skill's files.
        skillFileEditing: {
          version: 1,
          maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES,
        } satisfies WorkspaceFileEditingCapability,
        // `/files/current?origin=pi`: the same contract on Pi's own agent files
        // (`SYSTEM.md`, `prompts/`), never the rest of the host home.
        piFileEditing: {
          version: 1,
          maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES,
        } satisfies WorkspaceFileEditingCapability,
        // `/files/current?origin=oppi`: the same contract on Oppi's own prompt texts
        // (`prompts/output-guide.md` and the hints), never the rest of the data directory.
        oppiFileEditing: {
          version: 1,
          maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES,
        } satisfies WorkspaceFileEditingCapability,
        // A `/files/current` read sent with `X-Oppi-Edit-Resolve: 1` names the
        // origin that edits its file however it was reached (`X-Oppi-Edit-Origin`)
        // or why it has none (`X-Oppi-Edit-Refusal`), and `origin=host` writes a
        // home file no narrower origin owns, outside the refusal list.
        fileEditOrigins: {
          version: 1,
          maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES,
        } satisfies WorkspaceFileEditingCapability,
        // v2: a socket opened with `resume=1` gets numbered frames, and one reopened with
        // `streamEpoch` and `afterCursor` replays what it missed (`AppEventStreamMux`).
        appEventStream: { version: 2 },
        dictationStream: voiceReady.has("dictation") ? { version: 1 } : undefined,
        // `POST /speech` reads messages aloud with the configured `tts` provider.
        speech: voiceReady.has("speech") ? { version: 1 } : undefined,
        // A Live Voice call can start: its configured backend is ready.
        liveVoice: voiceReady.has("liveVoice") ? { version: 1 } : undefined,
        // `default` is the engine a create that names none starts on (`defaultSessionEngine`):
        // "durable" while Durable Sessions is on, when a create may also name either engine;
        // "classic" while it is off, when naming durable answers 409. It replaces
        // `durableSessions`, under which an omitted engine meant classic: Build 59 and older
        // omit it for a Classic launch, so they must not be offered the choice any more.
        // `engines` lists the engines this server runs, sent only when it runs fewer than both:
        // `["durable"]` under the durable-only profile. A client reads a missing `engines` as both.
        sessionEngines: {
          version: 1,
          default: defaultSessionEngine(ctx.sessions.durableSessionsAvailable()),
          ...(ctx.sessions.durableOnly ? { engines: ["durable"] } : {}),
        },
        // `attach` on a durable session's focused stream sends snapshot/update. Every server
        // streams durable conversations: a bound durable session keeps running with the flag off.
        // v2: `attach { mode: "live" }` streams the live tails of its subagents, and `detach`.
        // v3: `attach { previewBytes }` sends finished tool output as a preview in snapshots,
        // resume updates and `older` pages; `GET …/tool-output/:toolCallId` has the rest.
        conversationStream: { version: 3 },
        // `prompt`/`steer`/`follow_up` take `context` items
        // (`prompt-context.ts`). An app sends staged comments only to a server that says so:
        // an older one would drop them and acknowledge the send.
        promptContext: { version: 1 },
        // Saved pane routes: `GET|POST|PUT /pins` and the `pins_changed` app event.
        // v3: a pin's target is a pane route in the `protocol/links.json` route shape (a linkable
        // pane other than Git and commits: sessions, files, panels, web pages). v2 targets
        // (`origin` with a `kind`) are gone.
        pins: { version: 3 },
        // `GET|POST …/sessions/{id}/internal-url[/stop]`: the app shows these schemes' URLs in
        // its viewer (a status, facts, a command, live output) and opens them from links.
        internalUrlViews: { version: 1, schemes: internalUrlViewSchemes() },
        // Plugin views (`types/screens.ts`): the `sidebar` and `serverMenu` entries below and
        // `WS /screens/stream`, one integer for the whole vocabulary. `entries` names every view
        // the stream serves now, listed or not.
        screens: { v: SCREENS_VERSION, entries: views.entries },
        // Relay mode: paired apps that opt in register with this relay, then PUT
        // /me/push-registration (protocol/push/spec.md, section 5).
        pushNotifications: pushRelayCapability(),
        // An app may declare itself a render provider (`render_provider` on the app-event
        // stream) and answer `render_requested` (`/render/requests`, protocol/render-preview.json).
        renderPreview: { version: 1 },
        // An app may serve phone tools: `phone_tools_provider` and `phone_mcp` on the app-event
        // stream (`phone-tools.ts`, protocol/phone-tools.json). An app announces itself only to
        // a server that says so.
        phoneTools: { version: 1 },
        // A `/files/current` or git blob read with `pageRoot` is an HTML page's read of its own
        // folder: only files inside it by name and after symlinks, no dot paths, no credentials,
        // nothing from a broad folder (`page-folder-read.ts`). An app reads a page's folder only
        // from a server that says so; elsewhere the page loads alone.
        htmlPageFolders: { version: 1 },
        // What the host offers beside Oppi as last probed (`host-facilities.ts`): QEMU for sandbox
        // workspaces, and the login shell a device's folder terminal reaches (`terminal.hostShell`).
        // The app hides the Sandbox switch while `sandbox` is false and the folder-terminal entry
        // points while `shell` is false. The shell is the owner's config, known before the first
        // probe, so a server at startup still says `shell: false`; an app reads a server that sends
        // no `host` (no probe yet, shell offered) as having both.
        host:
          host || !hostShell
            ? ({
                version: 1,
                sandbox: host?.sandbox ?? true,
                shell: hostShell,
              } satisfies HostCapabilities)
            : undefined,
        // Experimental login vault: present while the flag is on or the root-owned installed
        // marker keeps it on. Absent means off, so clients hide the vault section,
        // enrollment/approval UI and vault push alerts.
        credentialVault: ctx.credentialVaultEnabled === true ? { version: 1 } : undefined,
        // `GET /model-jobs` and `PUT /model-jobs/{id}`: the Models page.
        modelJobs: { version: 1 } satisfies ModelJobsCapability,
        // Structural host surfaces: every real Oppi server serves all of them; an in-process
        // device host sets the server-only ones to false so the app hides them generically.
        surfaces: {
          version: 1,
          agents: true,
          extensions: true,
          pairingApprovals: true,
          git: true,
          serverSettings: true,
        } satisfies ServerSurfacesCapability,
      },
      // Each voice feature's backend state, for About This Server → Voice.
      voiceBackends,
      // Every feature switch (`server-features.ts`); an app hides a feature that is off.
      features,
      // Sidebar and Settings views. Every app since plugin screens lists each entry here, so the
      // server menu's are apart in `serverMenu`, which an app from before placements ignores; an
      // app that reads it shows them in place of its own Usage. Absent until the plugins have
      // loaded, so the app keeps its own Usage meanwhile; the end of that load sends
      // `features_changed`.
      sidebar: views.sidebar,
      ...(loaded ? { serverMenu: views.serverMenu } : {}),
      // Chat views, apart too: how each opens (`opens`, `size`). Which ones a chat shows is its
      // index's, watched on `WS /screens/stream` as `oppi.chat` in the chat's `session:<id>`.
      ...(loaded ? { chat: views.chat } : {}),
      // The screens of the app's own places (Pinned), apart too: the app opens each from that
      // place's row, command and links. Absent while the plugins load, as `serverMenu` is.
      ...(loaded ? { places: views.places } : {}),
      stats: {
        workspaceCount: workspaces.length,
        activeSessionCount: activeSessions.length,
        totalSessionCount: sessions.length,
        skillCount: ctx.skillRegistry.list().length,
        modelCount: ctx.getModelCatalog().length,
      },
    });
  }

  async function handleListModels(res: ServerResponse): Promise<void> {
    const vaultCheck = await ctx.ensureVaultModelsFresh?.();
    if (vaultCheck?.vaultUnavailable) {
      const models = ctx.getModelCatalog();
      if (models.length === 0) {
        helpers.error(res, 503, vaultCheck.error ?? "Credential vault unavailable");
        return;
      }
      helpers.json(res, {
        models,
        vaultUnavailable: true,
        vaultError: vaultCheck.error ?? "Credential vault unavailable",
      });
      return;
    }
    if (!vaultCheck?.refreshed) {
      await ctx.refreshModelCatalog();
    }
    helpers.json(res, { models: ctx.getModelCatalog() });
  }

  async function handleGetProviderQuotas(res: ServerResponse): Promise<void> {
    const getter = ctx.getProviderQuotasStatus;
    if (!getter) {
      helpers.json(res, {
        providers: [],
        fetchedAt: Date.now(),
      });
      return;
    }

    helpers.json(res, await getter());
  }

  function pushRelayCapability(): { version: 1; relay: string } | undefined {
    const primary = ctx.push?.sender.relays()?.[0];
    return primary ? { version: 1, relay: primary } : undefined;
  }

  /**
   * The calling paired device's push key and relay send token, signed by its device key.
   * Revoking the device removes the registration.
   */
  async function handlePutPushRegistration(
    req: IncomingMessage,
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
  ): Promise<void> {
    if (!isDeviceAccessPrincipal(principal)) {
      helpers.error(res, 403, "Push registration requires a paired device credential");
      return;
    }
    const push = ctx.push;
    const primaryRelay = push?.sender.relays()?.[0];
    if (!push || !primaryRelay) {
      helpers.error(res, 409, "push_disabled");
      return;
    }
    const device = ctx.storage
      .listDevices()
      .find((item) => item.id === principal.deviceId && item.revokedAt === undefined);
    if (!device) {
      helpers.error(res, 403, "Unknown or revoked device");
      return;
    }
    const body =
      await helpers.parseBody<Partial<Record<keyof PushRegistrationRequest, unknown>>>(req);
    const check = checkPushRegistration({
      body,
      deviceId: device.id,
      devicePublicKey: device.publicKey,
      serverFingerprint: push.serverFingerprint,
      primaryRelay,
      now: Date.now(),
    });
    if (!check.ok) {
      log.warn("identity.push.registration_rejected", { status: check.status, error: check.error });
      helpers.error(res, check.status, check.error);
      return;
    }

    // After the signature, so only the device that holds this send token learns it is dead.
    if (push.sender.isSendTokenGone(check.sendToken)) {
      log.info("identity.push.registration_rejected", { status: 410, error: "send_token_gone" });
      helpers.error(res, 410, "send_token_gone");
      return;
    }

    const replaced = ctx.storage.setPushRegistration({
      deviceId: device.id,
      keyId: check.keyId,
      publicKey: check.publicKey,
      sendToken: check.sendToken,
      ...(check.liveActivity ? { liveActivity: true } : {}),
      events: check.events,
      suites: check.suites,
      ...(check.pq ? { pqKeyId: check.pq.keyId, pqPublicKey: check.pq.publicKey } : {}),
    });
    if (replaced === false) {
      helpers.error(res, 403, "Unknown or revoked device");
      return;
    }
    if (replaced) push.sender.releasePermission(replaced);
    log.info("identity.push.registered", {
      device: device.id,
      suites: check.suites,
      pqKey: check.pq !== undefined,
    });
    helpers.json(res, { serverPublicKey: push.serverPublicKey, keyId: check.keyId });
  }

  function handleDeletePushRegistration(
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
  ): void {
    if (!isDeviceAccessPrincipal(principal)) {
      helpers.error(res, 403, "Push registration requires a paired device credential");
      return;
    }
    const removed = ctx.storage.removePushRegistration(principal.deviceId);
    if (removed) ctx.push?.sender.releasePermission(removed);
    helpers.json(res, { ok: true });
  }

  function handleGetDailyDetail(date: string, url: URL, res: ServerResponse): void {
    const parsed = new Date(date + "T00:00:00Z");
    if (isNaN(parsed.getTime())) {
      helpers.json(res, { error: "Invalid date format. Use YYYY-MM-DD." }, 400);
      return;
    }

    const tzOffsetMin = parseTzOffset(url.searchParams.get("tz"));
    const sessions = ctx.storage.listSessions();
    const result = aggregateDailyDetail(sessions, date, tzOffsetMin);
    helpers.json(res, result);
  }

  function handleGetServerStats(url: URL, res: ServerResponse): void {
    const rangeDays = parseRange(url.searchParams.get("range"));
    const tzOffsetMin = parseTzOffset(url.searchParams.get("tz"));
    const sessions = ctx.storage.listSessions();
    const workspaces = ctx.storage.listWorkspaces();

    const memory = getMemoryStats();
    const activeSessions = getActiveSessions(sessions, ctx.sessionRuntimes.getActiveSessionIds());
    const { daily, modelBreakdown, workspaceBreakdown, totals } = aggregateStats({
      sessions,
      workspaces,
      rangeDays,
      tzOffsetMin,
    });

    helpers.json(res, {
      memory,
      activeSessions,
      daily,
      modelBreakdown,
      workspaceBreakdown,
      totals,
    });
  }

  // ─── Device-key auth routes ───

  function isLocalOnlyDevice(deviceId: string): boolean {
    const device = ctx.storage.listDevices().find((item) => item.id === deviceId);
    return device?.pairing?.method === "local";
  }

  async function handleLocalEnroll(
    req: IncomingMessage,
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
  ): Promise<void> {
    if (!isLocalRequest(req) || principal?.kind !== "owner") {
      helpers.error(res, 403, "Local owner credentials required");
      return;
    }
    const parsed = await parseBootstrapBody<{
      devicePublicKey?: unknown;
      deviceName?: string;
    }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const body = parsed.body;
    if (body.devicePublicKey === undefined) {
      helpers.error(res, 400, "devicePublicKey required");
      return;
    }
    const publicKey = parseDevicePublicKey(body.devicePublicKey);
    if (!publicKey) {
      helpers.error(res, 400, "Invalid devicePublicKey");
      return;
    }
    const name = normalizeDeviceName(body.deviceName);
    const outcome = ctx.pairing.enrollLocal({ publicKey, name });
    if (outcome.kind === "conflict") {
      helpers.error(res, 409, "key_enrolled_other_method");
      return;
    }
    if (outcome.kind === "revoked") {
      helpers.error(res, 403, "revoked");
      return;
    }
    const identity = ensureIdentityMaterial(identityConfigForDataDir(ctx.storage.getDataDir()));
    if (outcome.kind === "reused") {
      helpers.json(res, {
        deviceId: outcome.deviceId,
        refreshChallenge: outcome.refreshChallenge,
        serverFingerprint: identity.fingerprint,
        serverName: hostname(),
      });
      return;
    }
    helpers.json(res, {
      ...outcome.result,
      serverFingerprint: identity.fingerprint,
      serverName: hostname(),
    });
  }

  async function handleAuthChallenge(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const source = pairingSourceKey(req);
    const now = Date.now();
    prunePairingLimiters(now);
    challengeLimiter.prune(now);
    const parsed = await parseBootstrapBody<{ deviceId?: string }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const deviceId = typeof parsed.body.deviceId === "string" ? parsed.body.deviceId.trim() : "";
    if (!deviceId) {
      helpers.error(res, 400, "deviceId required");
      return;
    }
    // Per source only: a per-device key would let anyone who knows a device id fill it and
    // block that device's own refresh.
    if (challengeLimiter.tooMany(`ip:${source}`, now)) {
      helpers.error(res, 429, "Too many challenge requests");
      return;
    }
    if (!isLocalRequest(req) && isLocalOnlyDevice(deviceId)) {
      helpers.error(res, 403, "local_only");
      return;
    }

    const challenge = ctx.storage.issueChallenge(deviceId);
    if (!challenge) {
      // A coded refusal, like /auth/refresh's: the client reads it as this device's pairing
      // being gone, which no retry can fix.
      helpers.error(res, 404, "unknown_device");
      return;
    }
    helpers.json(res, challenge);
  }

  async function handleAuthRefresh(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const parsed = await parseBootstrapBody<{
      deviceId?: string;
      nonce?: string;
      signature?: unknown;
    }>(req);
    if (!parsed.ok) {
      helpers.error(res, parsed.status, parsed.error);
      return;
    }
    const body = parsed.body;
    const deviceId = typeof body.deviceId === "string" ? body.deviceId.trim() : "";
    const nonce = typeof body.nonce === "string" ? body.nonce.trim() : "";
    if (!deviceId || !nonce || typeof body.signature !== "string" || body.signature.length === 0) {
      helpers.error(res, 400, "deviceId, nonce, and signature required");
      return;
    }
    if (!isLocalRequest(req) && isLocalOnlyDevice(deviceId)) {
      helpers.error(res, 403, "local_only");
      return;
    }

    const result = ctx.storage.refresh({ deviceId, nonce, signature: body.signature });
    if (!result.ok) {
      const status =
        result.code === "unknown_device"
          ? 404
          : result.code === "revoked"
            ? 403
            : result.code === "rate_limited"
              ? 429
              : 401;
      log.warn("auth.refresh_failed", { device: deviceId, code: result.code });
      helpers.error(res, status, result.code);
      return;
    }

    log.debug("auth.refresh_succeeded", { device: deviceId });
    const nextChallenge = ctx.storage.issueChallenge(deviceId);
    helpers.json(res, {
      accessToken: result.accessToken,
      expiresAt: result.expiresAt,
      ...(nextChallenge ? { refreshChallenge: nextChallenge } : {}),
    });
  }

  function handleListDevices(_req: IncomingMessage, res: ServerResponse): void {
    const devices = ctx.storage.listDevices().map((device) => ({
      id: device.id,
      name: device.name,
      scope: device.scope,
      createdAt: device.createdAt,
      lastUsedAt: device.lastUsedAt,
      revokedAt: device.revokedAt,
      keyEnrolled: device.publicKey !== undefined,
      ...(device.pairing
        ? {
            pairingMethod: device.pairing.method,
            ...(device.pairing.source ? { pairingSource: device.pairing.source } : {}),
            ...(device.pairing.approvedByDeviceId
              ? { approvedByDeviceId: device.pairing.approvedByDeviceId }
              : {}),
            ...(device.pairing.preapproved ? { pairingPreapproved: true } : {}),
            ...(device.pairing.deviceName ? { pairingDeviceName: device.pairing.deviceName } : {}),
          }
        : {}),
    }));
    helpers.json(res, { devices });
  }

  function handleRevokeDevice(_req: IncomingMessage, res: ServerResponse, deviceId: string): void {
    const pushRegistration = ctx.push
      ? ctx.storage.getPushRegistrations().find((entry) => entry.deviceId === deviceId)
      : undefined;
    // The end of a card this server drove is sent now, while the registration still exists; the
    // send is bounded and never throws, and nothing here waits for it.
    const cardEnded = pushRegistration
      ? (ctx.endLiveActivityCard?.(deviceId) ?? Promise.resolve()).catch(() => undefined)
      : Promise.resolve();
    // Removes the device's push registration, and the code that paired it, in the same write.
    const revoked = ctx.storage.revokeDevice(deviceId);
    if (!revoked) {
      helpers.error(res, 404, "Unknown or already-revoked device");
      return;
    }
    // The relay refuses the end once the permission is gone: release it after the end.
    if (pushRegistration) {
      void cardEnded.then(() => ctx.push?.sender.releasePermission(pushRegistration));
    }
    const codeRevoked = revoked.pairingCodeRevoked ? { pairingCodeRevoked: true } : {};
    log.warn("auth.device_revoked", { device: deviceId, ...codeRevoked });
    ctx.onDeviceRevoked?.(deviceId);
    helpers.json(res, { ok: true, ...codeRevoked });
  }

  function handleAuthRotate(
    req: IncomingMessage,
    res: ServerResponse,
    principal: RequestPrincipal | undefined,
  ): void {
    if (!isLocalRequest(req) || principal?.kind !== "owner") {
      helpers.error(res, 403, "Local admin only");
      return;
    }
    const pushRegistrations = ctx.push ? ctx.storage.getPushRegistrations() : [];
    // As on revoke: every card's end starts now, in parallel and bounded, while the
    // registrations still exist; each permission is released once its end has settled.
    const cardsEnded = pushRegistrations.map((registration) =>
      (ctx.endLiveActivityCard?.(registration.deviceId) ?? Promise.resolve()).catch(
        () => undefined,
      ),
    );
    // Revokes every device and removes their push registrations.
    ctx.storage.rotateToken();
    pushRegistrations.forEach((registration, index) => {
      void cardsEnded[index]?.then(() => ctx.push?.sender.releasePermission(registration));
    });
    // An emergency owner rotation must immediately sever every already-open
    // remote device socket; the cleared device/access-token state alone only
    // affects future upgrades.
    ctx.onOwnerTokenRotated?.();
    log.warn("auth.owner_rotated", {});
    helpers.json(res, { ok: true });
  }

  return async ({ method, path, url, req, res, principal }) => {
    if (path === "/pair/tailscale" && method === "POST") {
      await handleTailscalePairInvite(req, res);
      return true;
    }
    if (path === "/pair" && method === "POST") {
      await handlePair(req, res);
      return true;
    }
    if (path === "/pair/code" && method === "POST") {
      await handlePairCode(req, res);
      return true;
    }
    if (path === "/pair/approval-status" && method === "POST") {
      await handlePairApprovalStatus(req, res);
      return true;
    }
    if (path === "/auth/pairing-approvals" && method === "GET") {
      helpers.json(res, { approvals: ctx.pairing.list() });
      return true;
    }
    const approvalMatch = path.match(/^\/auth\/pairing-approvals\/([^/]+)\/(approve|deny)$/);
    if (approvalMatch && method === "POST") {
      await handleSettlePairingApproval(
        req,
        res,
        principal,
        decodeURIComponent(approvalMatch[1]),
        approvalMatch[2] as "approve" | "deny",
      );
      return true;
    }
    if (path === "/auth/local-enroll" && method === "POST") {
      await handleLocalEnroll(req, res, principal);
      return true;
    }
    if (path === "/auth/challenge" && method === "POST") {
      await handleAuthChallenge(req, res);
      return true;
    }
    if (path === "/auth/refresh" && method === "POST") {
      await handleAuthRefresh(req, res);
      return true;
    }
    if (path === "/auth/devices" && method === "GET") {
      handleListDevices(req, res);
      return true;
    }
    const deviceRevokeMatch = path.match(/^\/auth\/devices\/([^/]+)$/);
    if (deviceRevokeMatch && method === "DELETE") {
      handleRevokeDevice(req, res, decodeURIComponent(deviceRevokeMatch[1]));
      return true;
    }
    if (path === "/auth/rotate" && method === "POST") {
      handleAuthRotate(req, res, principal);
      return true;
    }
    if (path === "/me" && method === "GET") {
      handleGetMe(res);
      return true;
    }
    if (path === "/server/info" && method === "GET") {
      await handleGetServerInfo(res, principal);
      return true;
    }
    if (path === "/server/provider-quotas" && method === "GET") {
      await handleGetProviderQuotas(res);
      return true;
    }
    // Match /server/stats/daily/YYYY-MM-DD (must come before /server/stats)
    const dailyDetailMatch = path.match(/^\/server\/stats\/daily\/(\d{4}-\d{2}-\d{2})$/);
    if (dailyDetailMatch && method === "GET") {
      handleGetDailyDetail(dailyDetailMatch[1], url, res);
      return true;
    }
    if (path === "/server/stats" && method === "GET") {
      handleGetServerStats(url, res);
      return true;
    }
    if (path === "/models" && method === "GET") {
      await handleListModels(res);
      return true;
    }
    if (path === "/me/push-registration" && method === "PUT") {
      await handlePutPushRegistration(req, res, principal);
      return true;
    }
    if (path === "/me/push-registration" && method === "DELETE") {
      handleDeletePushRegistration(res, principal);
      return true;
    }
    return false;
  };
}

function shortInviteHostLabel(host: string): string {
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(host) || host.includes(":")) return host;
  return host.split(".")[0] || host;
}

function shortInviteFailureReason(detail: string): string {
  const trimmed = detail.trim();
  if (/certificate|cert/i.test(trimmed)) return "Tailscale certificate is unavailable";
  if (/pairing host|ts\.net/i.test(trimmed)) return trimmed.slice(0, 160);
  if (trimmed) return trimmed.slice(0, 160);
  return "Could not issue a pairing invite";
}

function isOwnerBearer(req: IncomingMessage, ownerToken: string | undefined): boolean {
  if (!ownerToken) return false;
  const auth = req.headers?.authorization;
  if (typeof auth !== "string" || !auth.startsWith("Bearer ")) return false;
  const candidate = auth.slice(7);
  if (!candidate) return false;
  const expected = Buffer.from(ownerToken, "utf8");
  const actual = Buffer.from(candidate, "utf8");
  return expected.length === actual.length && timingSafeEqual(expected, actual);
}
