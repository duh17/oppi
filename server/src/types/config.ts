// ─── Server Config ───

import type { PushConfig, PushRegistration } from "./push.js";

/** Live Voice's backends (`asr.liveVoiceBackend`), in the order the Models page offers them. */
export const LIVE_VOICE_BACKENDS = ["yuwp", "fish-realtime", "grok-voice", "openrouter"] as const;
export type LiveVoiceBackend = (typeof LIVE_VOICE_BACKENDS)[number];

export type TlsMode = "auto" | "tailscale" | "self-signed" | "manual" | "disabled";

export interface TlsConfig {
  mode: TlsMode;
  certPath?: string;
  keyPath?: string;
  caPath?: string;
  /**
   * Explicit escape hatch for binding an HTTP server to non-loopback interfaces.
   * Defaults to false. Keep disabled unless the network path is otherwise protected.
   */
  allowInsecureNetworkHttp?: boolean;
}

export interface UploadStoreConfig {
  mode?: "local";
  path?: string;
  maxFileBytes?: number;
  maxTurnBytes?: number;
  unusedTtlMs?: number;
  retainedTtlMs?: number;
  allowedMimeTypes?: string[];
}

/** Why an owner plugin was auto-disabled after crashing the server. */
export interface CrashDisabledPluginRecord {
  crashedAt: string;
  message: string;
  path?: string;
  extension?: string;
}

/**
 * Which durable extensions (built-in and owner plugins) workspace sessions select, by extension
 * name. `disabled` turns a built-in off. `enabled` turns on a built-in that ships off (`ask`,
 * background jobs, `subagent`, the examples). `removed` names built-in plugins, by plugin name,
 * that do not load at all. `ownerOff` names owner plugins, by plugin name, that do not load at
 * all. A core built-in stays on whatever the lists say.
 */
export interface DurableExtensionSwitches {
  disabled?: string[];
  enabled?: string[];
  /** Built-in plugins whose code does not load, by plugin name (`oppi extensions remove`). */
  removed?: string[];
  /**
   * Owner plugins whose code does not load, by plugin name: turned off (`oppi extensions disable`)
   * or auto-disabled after crashing the server. Kept separate from `removed` so owner plugins and
   * built-ins never collide by name.
   */
  ownerOff?: string[];
  /**
   * Crash reasons for owner plugins in `ownerOff` that were auto-disabled after crashing the
   * server, keyed by plugin name. Persisted across restarts so `/server/info` keeps warning until
   * the owner re-enables the plugin (`oppi extensions enable <name>`).
   */
  crashDisabled?: Record<string, CrashDisabledPluginRecord>;
  /**
   * Known extension names for plugins whose extension name differs from their plugin name, keyed
   * by plugin name (e.g. `{ "live-browser": "browser_live_view" }`). Used to refuse saved Agents
   * naming a held-back plugin by its extension name even when its code is not loaded.
   */
  pluginExtensions?: Record<string, string>;
}

/** Coarse capability scope for an authenticated credential. */
export type DeviceScope = "device" | "admin" | "mirror";

/** Canonical P-256 device public key (JWK, RFC 7517 §6). */
export interface DevicePublicKey {
  kty: "EC";
  crv: "P-256";
  x: string;
  y: string;
}

/**
 * How a device got its pairing approved: a `pt_` invite, a same-user Tailscale invite, a typed
 * pairing code (`oppi pair --code`), `auth.module`, or same-Mac local enrollment over the owner
 * Unix socket.
 */
export type PairingMethod = "invite" | "tailscale" | "code" | "custom" | "local";

/** Enrollment facts kept with the device record. Absent on devices paired before they existed. */
export interface DevicePairingInfo {
  method: PairingMethod;
  /** Client IP, or the Tailscale login for `tailscale`, or the custom approver's `source`. */
  source?: string;
  /** Set when an existing device approved this pairing. */
  approvedByDeviceId?: string;
  /** `code` only: the owner minted the code with `--preapproved`, so no device approved it. */
  preapproved?: boolean;
  /** `code` only: the owner's `--name` label, which is also the device record's `name`. */
  label?: string;
  /** `code` only, with a label: the name the device itself sent when it paired. */
  deviceName?: string;
  /** `code` only: the code that paired it, so revoking the device clears that code. */
  codeId?: string;
}

/** Per-device identity stored server-side. Only the public key, never a private key. */
export interface DeviceRecord {
  id: string;
  name: string;
  publicKey: DevicePublicKey;
  scope: DeviceScope;
  /** Enrollment time. */
  createdAt: number;
  lastUsedAt?: number;
  revokedAt?: number;
  pairing?: DevicePairingInfo;
}

/**
 * Where the outstanding `pt_` invite came from. Stored next to `pairingToken` and cleared with it:
 * the approval policy needs the issued TTL and whether `/pair/tailscale` minted it.
 */
export interface PairingTokenOrigin {
  method: "invite" | "tailscale" | "code";
  ttlMs: number;
  /** Tailscale login for `tailscale`. */
  source?: string;
  /** `code` only: the owner waived the approval an existing device would otherwise give. */
  preapproved?: boolean;
  /** `code` only: the owner's label for the device that pairs with it. */
  label?: string;
  /** `code` only: the code's id, recorded on every device it pairs. */
  codeId?: string;
  /** `code` only: how many devices it pairs (`--max-uses`); absent means 1. */
  maxUses?: number;
}

/**
 * The outstanding pairing code (`oppi pair --code`), apart from the invite slot so minting one
 * never replaces the other. Only the code's hash is kept. `inviteToken` is the signed envelope
 * over `pairingToken` that `POST /pair/code` hands out (a pairing credential, so its key ends in
 * `Token` for redaction); each time `/pair` accepts that token or queues it for approval it
 * spends one use, and it clears the slot with the last.
 */
export interface PairingCodeSlot {
  /** `sha256:<hex>` of the normalized 12-character code. */
  codeHash: string;
  pairingToken: string;
  /** base64url signed invite envelope, the `invite` param of an `oppi://connect` link. */
  inviteToken: string;
  expiresAt: number;
  /** Devices it may still pair, 1 to `origin.maxUses`; 1 for a slot stored before it existed. */
  usesLeft: number;
  origin: PairingTokenOrigin;
}

/** Short-lived access token stored hashed at rest. The server is the only verifier. */
export interface AccessTokenRecord {
  id: string;
  tokenHash: string;
  deviceId: string;
  scope: DeviceScope;
  createdAt: number;
  expiresAt: number;
  lastUsedAt?: number;
}

/**
 * Server behaviour the owner turns off for every device. The list with its order is
 * `SERVER_FEATURES`.
 */
export type ServerFeature = "schedules" | "mcp" | "liveStreams" | "providerAuth";

/** A narrower server for a deploy that cannot run all of Oppi (`server-profile.ts`). */
export type ServerProfile = "durable-only";

export interface ServerConfig {
  configVersion?: number;
  port: number;
  /**
   * Network listener address. Unset (the default): `127.0.0.1`, `::1`, and this machine's
   * Tailscale addresses, never the local network. Set: one listener at exactly this address;
   * `0.0.0.0` serves every interface, the local network included.
   */
  host?: string;
  dataDir: string;
  sessionIdleTimeoutMs: number;
  maxSessionsPerWorkspace: number;
  maxSessionsGlobal: number;

  /** PATH entries used for runtime tool execution. */
  runtimePathEntries?: string[];
  /** Additional runtime environment variables. */
  runtimeEnv?: Record<string, string>;

  /**
   * Points Oppi-owned host sessions at the packaged Oppi docs (the app's Oppi Docs Hint switch).
   * Opt-in: a new config.json saves it off; one written before it was opt-in loads it as on and
   * saves that. Read at each session build, so a save applies to the next session.
   */
  oppiDocsPrompt?: {
    enabled: boolean;
    /** Counts saves made through `PUT /server/oppi-docs-prompt`; absent reads as 0. */
    revision?: number;
  };

  /**
   * Tells Oppi-owned host sessions how to drive other sessions with the `oppi` CLI (the app's
   * Oppi CLI Hint switch). Opt-in, saved and read like `oppiDocsPrompt`.
   */
  oppiCliPrompt?: {
    enabled: boolean;
    /** Counts saves made through `PUT /server/oppi-cli-prompt`; absent reads as 0. */
    revision?: number;
  };

  /**
   * Server and host resource sampling (CPU, memory, disk, event loop) behind the
   * app's Server Metrics page. Opt-in:
   * off (the default) runs no sampler at all.
   */
  serverMetrics?: {
    enabled: boolean;
    /** Counts saves made through `PUT /server/metrics/settings`; absent reads as 0. */
    revision?: number;
  };

  /**
   * Tells Oppi-owned sessions when to link and embed files (the app's Mobile Output Guide
   * switch). Absent means off, never saved. Read at each session build, so a save applies to the
   * next session without a restart.
   */
  mobileOutputGuide?: {
    enabled: boolean;
    /** Counts saves made through `PUT /server/mobile-output-guide`; absent reads as 0. */
    revision?: number;
  };

  /**
   * Feature switches (`server-features.ts`): whether each larger feature exists on this server, for
   * every device. An absent key is its default: on, except `liveStreams`. Saved through `PUT /server/features` (applies at once and
   * tells apps through `features_changed`) or `oppi config set features…` (at the next restart).
   */
  features?: Partial<Record<ServerFeature, boolean>>;

  /**
   * What this server runs (`server-profile.ts`). Unset: everything. `durable-only`: Durable is the
   * only engine; classic, Incognito, terminal Pi session import, and the Oppi Mirror bridge are
   * off, and `/server/info` says so in `capabilities.sessionEngines.engines`. Needs a server
   * restart.
   */
  profile?: ServerProfile;

  /**
   * Runtime switches that began as experiments and keep their stored names. Each needs a server
   * restart unless its comment says otherwise.
   */
  experimental?: {
    /**
     * Durable Sessions, on only when `true`: a create that names no engine starts durable and one
     * may name either; off (the default, unset included), new sessions are classic and naming
     * durable is refused. The running server latches it at startup; a save through `PUT /server/durable-sessions/settings`
     * (the app's Server Settings switch) applies at once, `oppi config set` at the next restart.
     */
    serverDurable?: boolean;
    /** Counts saves made through `PUT /server/durable-sessions/settings`; absent reads as 0. */
    serverDurableRevision?: number;
    /**
     * Durable extensions workspace sessions leave out or add, by extension name. Read at each use,
     * no restart; a bound session follows at its next attach or `/reload`. Write it with
     * `oppi extensions enable|disable`, which the running server sees.
     */
    durableExtensions?: DurableExtensionSwitches;
    /**
     * Experimental login vault (the credential broker), off unless `true` (unset included). Needs
     * a server restart. The flag turns the experimental feature on; once the root-owned installed
     * vault marker exists, the vault stays on and visible regardless of the flag, keeps vault
     * mode enforced and fails closed even when this is `false` or removed, and `GET /vault/status`
     * still reports it.
     */
    credentialVault?: boolean;
    /**
     * Mirror hosts, on only when `true`: a mirror bridge hello may describe the host it mirrors
     * (`host: { id, name, sessionUrl? }`, such as Pi Roam); the server saves it as
     * `session.mirror.host` and the app shows the host's name. Off (the default, unset included),
     * a hello with `host` is refused with `mirror_host_disabled`; terminal Pi mirrors work either
     * way. Needs a server restart.
     */
    mirrorHosts?: boolean;
    /**
     * Phone tools for local MCP clients, on only when `true`: a program of the owner's on this
     * machine reaches the `phone` MCP server with `oppi mcp phone` over the owner's local socket
     * (`POST /phone-tools/mcp`), and the phone asks about each call as a local MCP client's. Off
     * (the default, unset included), the route answers 404. Needs a server restart.
     */
    localPhoneMcp?: boolean;
  };

  /** Provider quota display options. */
  providerQuotas?: {
    /**
     * Show the legacy `openai-codex` connection's plan-wide usage on the official `openai`
     * (Sign in with ChatGPT) row. The operator confirms both sign-ins are the same ChatGPT
     * account/workspace; Oppi does not verify it. Default false.
     */
    openaiUseCodexPlan?: boolean;
  };

  /** Transport security (HTTPS/WSS). */
  tls?: TlsConfig;

  /**
   * Phone-facing HTTPS origin. Independent of the listener `host`/`port`/`tls`.
   * When set, signed invites advertise this origin and omit the origin TLS leaf pin.
   */
  publicUrl?: string;

  /**
   * Immediate reverse-proxy peers as Oppi sees them on the socket.
   * Required for trusted private HTTP; `publicUrl` alone never authorizes plaintext.
   */
  proxy?: {
    trustedPeers?: string[];
  };

  // Owner/admin bearer token
  token?: string;

  // One-time pairing token bootstrap state
  pairingToken?: string;
  pairingTokenExpiresAt?: number;
  pairingTokenOrigin?: PairingTokenOrigin;
  /** Outstanding `oppi pair --code` pairing code, separate from the invite slot. */
  pairingCode?: PairingCodeSlot;

  /** Pairing and network auth policy. Requires a server restart. */
  auth?: {
    /** `false` turns off `POST /pair/tailscale` (same-user Tailscale pairing). Default true. */
    tailscalePairing?: boolean;
    /**
     * Absolute path to an owner ES module exporting `approvePairing` and/or `gate`.
     * A module that fails to load makes every network request answer 503.
     */
    module?: string;
  };
  // Device-key auth state (issued during pairing)
  authDevices?: DeviceRecord[];
  authAccessTokens?: AccessTokenRecord[];
  /** End-to-end-encrypted push through a relay. Omitted means relay mode through Oppi's relay. */
  push?: PushConfig;
  // Push registrations (written by PUT /me/push-registration from paired devices)
  pushRegistrations?: PushRegistration[];

  /**
   * Read-aloud (text-to-speech) for chat messages. Enabled by `provider: "xai"`,
   * a non-empty `endpoint`, or a `modelProvider` that resolves one. The running server
   * serves its loaded config: a Models page save applies to the next request, an
   * `oppi config set` from another process after a restart. Apps read
   * `capabilities.speech` on connect.
   */
  tts?: {
    /**
     * Vendor. Omitted means infer from endpoint: api.x.ai is xai, else openai.
     * yuwp streams NDJSON audio; openai streams OpenAI PCM speech.
     */
    provider?: "openai" | "yuwp" | "xai";
    /** Pi model provider whose credential and base URL read aloud uses. */
    modelProvider?: string;
    /** Base URL. openai: an OpenAI-style base URL including its version (`…/v1`). yuwp: the speech server. xai: defaults to https://api.x.ai. */
    endpoint?: string;
    /** Model id for the openai or yuwp backend. Cloud hosts require one; a local server may choose. */
    model?: string;
    /** Voice id. Omitted lets the backend choose its default voice; cloud hosts usually require one. */
    voice?: string;
    /** BCP-47 language for xai. Defaults to `auto`. */
    language?: string;
    /** openai `pcm` playback rate in Hz. Defaults to 24000 mono. */
    sampleRate?: number;
    /** openai response body: `pcm` (default, streamed) or `wav` (decoded with its header's rate). */
    responseFormat?: "pcm" | "wav";
  };

  /**
   * ASR / dictation pipeline configuration. Controls remote dictation routing
   * by pointing Oppi at an STT backend endpoint.
   */
  asr?: {
    /** Explicit backend. Omitted with a non-empty sttEndpoint means "http". */
    backend?: "http";
    /** STT vendor. Omitted means infer from sttEndpoint, else Yuwp/http. */
    provider?: "http" | "openai" | "xai";
    /** Pi model provider whose credential and base URL an openai backend uses. */
    modelProvider?: string;
    sttEndpoint?: string;
    /** Model id for the HTTP/Yuwp or openai backend. */
    sttModel?: string;
    /** BCP-47 language for openai transcription, when known. */
    language?: string;
    /**
     * Live Voice media: local Yuwp ASR + TTS, Grok Voice (xAI realtime speech), Fish Realtime
     * (Yuwp's local realtime speech), or OpenRouter (HTTP transcription and speech with the
     * OpenRouter model credential).
     */
    liveVoiceBackend?: LiveVoiceBackend;
    /** Fish Realtime's ws(s) realtime socket. Defaults to ws://127.0.0.1:7939/v1/realtime. */
    fishRealtimeEndpoint?: string;
  };

  /** Image attachment preprocessing performed by clients before upload. */
  images?: {
    autoResize?: boolean;
  };

  /** Live Streams (the `liveStreams` switch): the loopback RTMP ingest. */
  liveStreams?: {
    /** The port the ingest binds on 127.0.0.1; default 1935, 0 picks a free one. Read when the listener starts. */
    rtmpPort?: number;
  };

  /** The file editor. Read once at startup. */
  fileEditing?: {
    /**
     * Whether a paired device edits home files no workspace, Skill, or Pi owns
     * (`/files/current?origin=host`). Absent means on; `false` keeps them
     * read-only and every other origin unchanged.
     */
    hostFiles?: boolean;
  };

  /**
   * Folder terminals from a paired device: "Open Terminal here" starts a login
   * shell on this server's host over SSH, from the device's own saved host.
   */
  terminal?: {
    /**
     * Whether this server's host has a login shell a device can reach. Absent
     * means it has one; `false` hides the folder-terminal entry points on
     * `/server/info` `capabilities.host.shell`, unless a saved SSH host already
     * serves this server. Sidebar Terminal and Rex are unchanged. Read at startup.
     */
    hostShell?: boolean;
  };

  /** Local upload store config for chat attachments. */
  uploadStore?: UploadStoreConfig;
}
