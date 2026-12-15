import {
  closeSync,
  constants,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  rmdirSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import { createLogger } from "../logger.js";
import { MAX_PAIRING_CODE_USES } from "../pairing-code.js";
import { parsePublicUrl, parseTrustedPeers } from "../proxy-config.js";
import { writeFileAtomic } from "./atomic-file.js";
import { extractAutoTitle, hasAutoTitle } from "./auto-title-extension-migration.js";
import { carryOverLegacyMobileOutputGuide } from "./mobile-output-guide-migration.js";
import { parsePushEvents } from "../push/events.js";
import { parsePushSuites } from "../push/suites.js";
import { isRevision } from "../settings/revision.js";
import { migrateReadAloudConfig, parseReadAloudConfig } from "./read-aloud-config.js";
import { validateDurableExtensionSwitches } from "./durable-extensions-config.js";
import { resolveAsrProvider } from "../dictation-types.js";
import { httpOrigin } from "../http-origin.js";
import { parseRelayOrigins } from "../push/relay-origin.js";
import { parseFeaturePatch } from "../server-features.js";
import { isServerProfile, SERVER_PROFILES } from "../server-profile.js";
import type {
  DevicePairingInfo,
  DevicePublicKey,
  PairingCodeSlot,
  PairingTokenOrigin,
  PushConfig,
  PushRegistration,
  ServerConfig,
} from "../types.js";
import { isRecord } from "../json-shape.js";

export const DEFAULT_DATA_DIR = join(homedir(), ".config", "oppi");
/**
 * Version 4 has no migration step: some config.json files already carry it, so the next step
 * takes 5 and still reaches them.
 *
 * Version 5 renames read aloud's `http` adapter to `openai` and appends `/v1` to its endpoint,
 * matching the OpenAI-style base URL the adapter now takes.
 */
const CONFIG_VERSION = 5;
/** The config version from which read aloud uses the `openai` adapter. */
const OPENAI_TTS_CONFIG_VERSION = 5;
/** The config version from which a bare durable session is plain Pi (`normalizeConfig`). */
const MINIMAL_DEFAULTS_CONFIG_VERSION = 3;
/**
 * The extensions of the built-in features that shipped on before version 3: `ask`, background
 * jobs, `subagent`'s `oppi.sessions` and the SQL explorer (`OFF_BY_DEFAULT_PLUGINS` in
 * `durable-plugin-catalog.ts`).
 */
const FORMERLY_DEFAULT_EXTENSIONS = ["ask", "background-jobs", "oppi.sessions", "sql-explorer"];
/** Feature switches an earlier server had (`normalizeConfig` drops them). */
const RETIRED_FEATURES: ReadonlySet<string> = new Set([
  "godotPane",
  "agents",
  "skills",
  "extensions",
  "terminal",
  "rex",
  "herdr",
  "browserPane",
]);
const RETIRED_DEFAULT_MAX_FILE_BYTES = 50 * 1024 * 1024;
const RETIRED_DEFAULT_MAX_TURN_BYTES = 100 * 1024 * 1024;

const log = createLogger({ base: { component: "config_store" } });

export interface ConfigValidationResult {
  valid: boolean;
  errors: string[];
  warnings: string[];
  config?: ServerConfig;
}

function normalizeDevicePublicKey(value: unknown): DevicePublicKey | undefined {
  if (!isRecord(value)) return undefined;
  if (value.kty !== "EC" || value.crv !== "P-256") return undefined;
  if (typeof value.x !== "string" || value.x.trim().length === 0) return undefined;
  if (typeof value.y !== "string" || value.y.trim().length === 0) return undefined;
  return { kty: "EC", crv: "P-256", x: value.x, y: value.y };
}

const PAIRING_METHODS = new Set<string>(["invite", "tailscale", "code", "custom"]);

/** A saved setting's revision: absent reads as 0 (undefined); anything else must be a count. */
function readSettingRevision(value: unknown, path: string, errors: string[]): number | undefined {
  if (value === undefined) return undefined;
  if (isRevision(value)) return value;
  errors.push(`${path}.revision: expected a non-negative safe integer`);
  return undefined;
}

/** A saved on/off setting: `{ enabled, revision? }`, as Server Metrics and the Mobile Output Guide keep it. */
function readEnabledSetting(
  value: unknown,
  path: string,
  strictUnknown: boolean,
  errors: string[],
): { enabled: boolean; revision?: number } | undefined {
  if (!isRecord(value)) {
    errors.push(`${path}: expected object`);
    return undefined;
  }
  if (strictUnknown) {
    for (const key of Object.keys(value)) {
      if (key !== "enabled" && key !== "revision") errors.push(`${path}.${key}: unknown key`);
    }
  }
  if (!("enabled" in value)) return undefined;
  if (typeof value.enabled !== "boolean") {
    errors.push(`${path}.enabled: expected boolean`);
    return undefined;
  }
  const setting: { enabled: boolean; revision?: number } = { enabled: value.enabled };
  const revision = readSettingRevision(value.revision, path, errors);
  if (revision !== undefined) setting.revision = revision;
  return setting;
}

function isWebSocketUrl(value: string): boolean {
  try {
    const { protocol } = new URL(value);
    return protocol === "ws:" || protocol === "wss:";
  } catch {
    return false;
  }
}

function optionalNonEmptyString(value: unknown): string | undefined {
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

function normalizeDevicePairingInfo(value: unknown): DevicePairingInfo | undefined {
  if (!isRecord(value) || typeof value.method !== "string") return undefined;
  if (!PAIRING_METHODS.has(value.method)) return undefined;
  const source = optionalNonEmptyString(value.source);
  const approvedByDeviceId = optionalNonEmptyString(value.approvedByDeviceId);
  const label = optionalNonEmptyString(value.label);
  const deviceName = optionalNonEmptyString(value.deviceName);
  const codeId = optionalNonEmptyString(value.codeId);
  return {
    method: value.method as DevicePairingInfo["method"],
    ...(source ? { source } : {}),
    ...(approvedByDeviceId ? { approvedByDeviceId } : {}),
    ...(value.preapproved === true ? { preapproved: true } : {}),
    ...(label ? { label } : {}),
    ...(deviceName ? { deviceName } : {}),
    ...(codeId ? { codeId } : {}),
  };
}

function normalizePairingTokenOrigin(value: unknown): PairingTokenOrigin | undefined {
  if (!isRecord(value)) return undefined;
  if (value.method !== "invite" && value.method !== "tailscale" && value.method !== "code") {
    return undefined;
  }
  if (typeof value.ttlMs !== "number" || !Number.isFinite(value.ttlMs)) return undefined;
  const source = optionalNonEmptyString(value.source);
  // Only a code carries the owner's waiver; an invite with one would skip approval unasked.
  const code = value.method === "code";
  const label = code ? optionalNonEmptyString(value.label) : undefined;
  const codeId = code ? optionalNonEmptyString(value.codeId) : undefined;
  // A malformed count drops the origin, and with it the code: a code must never pair more
  // devices than it was minted for. Absent means a single-use code from before counts.
  if (code && value.maxUses !== undefined && !isPairingCodeUseCount(value.maxUses)) {
    return undefined;
  }
  const maxUses = code && isPairingCodeUseCount(value.maxUses) ? value.maxUses : 1;
  return {
    method: value.method,
    ttlMs: value.ttlMs,
    ...(source ? { source } : {}),
    ...(code && value.preapproved === true ? { preapproved: true } : {}),
    ...(label ? { label } : {}),
    ...(codeId ? { codeId } : {}),
    ...(maxUses > 1 ? { maxUses } : {}),
  };
}

function normalizePairingCodeSlot(value: unknown): PairingCodeSlot | undefined {
  if (!isRecord(value)) return undefined;
  const codeHash = optionalNonEmptyString(value.codeHash);
  const pairingToken = optionalNonEmptyString(value.pairingToken);
  const inviteToken = optionalNonEmptyString(value.inviteToken);
  const origin = normalizePairingTokenOrigin(value.origin);
  if (!codeHash || !pairingToken || !inviteToken || origin?.method !== "code") return undefined;
  if (typeof value.expiresAt !== "number" || !Number.isFinite(value.expiresAt)) return undefined;
  // A slot stored before codes had uses is single-use; a malformed count drops the code.
  const usesLeft = value.usesLeft ?? 1;
  if (!isPairingCodeUseCount(usesLeft) || usesLeft > (origin.maxUses ?? 1)) return undefined;
  return { codeHash, pairingToken, inviteToken, expiresAt: value.expiresAt, usesLeft, origin };
}

function isPairingCodeUseCount(value: unknown): value is number {
  return (
    Number.isInteger(value) && (value as number) >= 1 && (value as number) <= MAX_PAIRING_CODE_USES
  );
}

/**
 * Invalid values fail safe instead of falling back to the default: a malformed
 * `tailscalePairing` turns Tailscale pairing off, and a malformed `module` stays configured
 * so the server's module loader refuses it and network requests answer 503.
 */
/** Not a path, so the module loader refuses it and the network answers 503. */
const INVALID_AUTH_MODULE_SENTINEL = "<invalid auth config>";

function normalizeAuthConfig(
  value: unknown,
  errors: string[],
  warnings: string[],
): ServerConfig["auth"] {
  if (!isRecord(value)) {
    errors.push("config.auth: expected object");
    // Unreadable intent: no Tailscale pairing, and a module path the loader refuses (503).
    return { tailscalePairing: false, module: INVALID_AUTH_MODULE_SENTINEL };
  }
  const auth: NonNullable<ServerConfig["auth"]> = {};
  for (const key of Object.keys(value)) {
    if (key !== "tailscalePairing" && key !== "module") {
      errors.push(`config.auth.${key}: unknown key`);
    }
  }
  if ("tailscalePairing" in value) {
    if (typeof value.tailscalePairing === "boolean") {
      auth.tailscalePairing = value.tailscalePairing;
    } else {
      errors.push("config.auth.tailscalePairing: expected boolean");
      auth.tailscalePairing = false;
    }
  }
  if ("module" in value) {
    if (typeof value.module === "string") {
      auth.module = value.module;
      if (!isAbsolute(value.module)) {
        warnings.push("config.auth.module: must be an absolute path; the server will refuse it");
      }
    } else {
      errors.push("config.auth.module: expected absolute path string");
      auth.module = JSON.stringify(value.module) ?? "invalid";
    }
  }
  return Object.keys(auth).length > 0 ? auth : undefined;
}

function normalizePushRegistration(value: unknown): PushRegistration | undefined {
  if (!isRecord(value)) return undefined;
  for (const key of ["deviceId", "keyId", "publicKey", "sendToken"] as const) {
    if (typeof value[key] !== "string" || (value[key] as string).length === 0) return undefined;
  }
  const registeredAt =
    typeof value.registeredAt === "number" && Number.isFinite(value.registeredAt)
      ? value.registeredAt
      : 0;
  const events = parsePushEvents(value.events);
  if (!events) return undefined;
  // A registration made before the app named its suites keeps an empty list: it is stored, and
  // gets no alert until the phone registers again, because the server cannot seal one it reads.
  const suites = parsePushSuites(value.suites) ?? [];
  // The X-Wing key and its kid together, or neither: without them the device gets 0x02 pushes.
  const pq =
    typeof value.pqKeyId === "string" &&
    value.pqKeyId.length > 0 &&
    typeof value.pqPublicKey === "string" &&
    value.pqPublicKey.length > 0
      ? { pqKeyId: value.pqKeyId, pqPublicKey: value.pqPublicKey }
      : {};
  return {
    deviceId: value.deviceId as string,
    keyId: value.keyId as string,
    publicKey: value.publicKey as string,
    sendToken: value.sendToken as string,
    registeredAt,
    ...(value.liveActivity === true ? { liveActivity: true } : {}),
    events,
    suites,
    ...pq,
  };
}

function defaultRuntimePathEntries(): string[] {
  const home = homedir();
  return [
    join(home, ".local", "bin"),
    join(home, ".cargo", "bin"),
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
  ];
}

function createDefaultConfig(dataDir: string): ServerConfig {
  return {
    configVersion: CONFIG_VERSION,
    port: 7749,
    dataDir,
    sessionIdleTimeoutMs: 10 * 60 * 1000,
    maxSessionsPerWorkspace: 100,
    maxSessionsGlobal: 200,

    runtimePathEntries: defaultRuntimePathEntries(),
    runtimeEnv: {},
    // Prompt hints are opt-in: a new server adds nothing to a session's prompt. A config.json
    // without them is from before that, and keeps them on (`normalizeConfig`).
    oppiDocsPrompt: {
      enabled: false,
    },
    oppiCliPrompt: {
      enabled: false,
    },
    // Explicit opt-in: off means no sampler timer, no host reads, no files.
    serverMetrics: {
      enabled: false,
    },
    // New hosts leave TLS undecided; the first `oppi init`, `oppi serve`, or
    // `oppi pair` picks Tailscale when a certificate is available, else self-signed.
    tls: { mode: "disabled" },
    providerQuotas: {
      openaiUseCodexPlan: false,
    },
    // Phones shrink screenshots before upload. Pi resizes anything over 2000 px
    // anyway, and doing it on the server delays the prompt ack by seconds.
    images: {
      autoResize: true,
    },
    uploadStore: {
      mode: "local",
      path: join(dataDir, "uploads"),
      unusedTtlMs: 24 * 60 * 60 * 1000,
    },
  };
}

function normalizeConfig(
  raw: unknown,
  dataDir: string,
  strictUnknown: boolean,
): ConfigValidationResult & { config: ServerConfig; changed: boolean; invalidTls?: unknown } {
  const defaults = createDefaultConfig(dataDir);
  const errors: string[] = [];
  const warnings: string[] = [];
  let changed = false;
  let invalidTls: unknown;

  const config: ServerConfig = {
    ...defaults,
  };

  if (!isRecord(raw)) {
    errors.push("config: expected top-level JSON object");
    return { valid: false, errors, warnings, config, changed: true };
  }

  const obj = raw;

  const topLevelKeys = new Set([
    "configVersion",
    "port",
    "host",
    "dataDir",
    "sessionIdleTimeoutMs",
    "maxSessionsPerWorkspace",
    "maxSessionsGlobal",
    "runtimePathEntries",
    "runtimeEnv",
    "oppiDocsPrompt",
    "oppiCliPrompt",
    "serverMetrics",
    "mobileOutputGuide",
    "features",
    "profile",
    "experimental",
    "tls",
    "publicUrl",
    "proxy",

    "token",
    "pairingToken",
    "pairingTokenExpiresAt",
    "pairingTokenOrigin",
    "pairingCode",
    "auth",
    "authDevices",
    "authAccessTokens",
    "push",
    "pushRegistrations",
    "asr",
    "tts",
    "providerQuotas",
    "images",
    "fileEditing",
    "terminal",
    "liveStreams",
    "uploadStore",
  ]);
  // `extensions` held only `voice.defaultVoiceId`, and `workspaceIdleTimeoutMs`
  // was parsed but never read; nothing uses either. Older files keep validating,
  // even strictly; load drops the key on rewrite.
  const retiredTopLevelKeys = new Set(["extensions", "workspaceIdleTimeoutMs"]);

  for (const key of retiredTopLevelKeys) {
    if (key in obj) {
      warnings.push(`config.${key}: ignored; Oppi no longer reads it`);
      changed = true;
    }
  }

  const unknownTopLevelKeys = Object.keys(obj).filter(
    (key) => !topLevelKeys.has(key) && !retiredTopLevelKeys.has(key),
  );
  if (unknownTopLevelKeys.length > 0) {
    changed = true;
  }

  if (strictUnknown) {
    for (const key of unknownTopLevelKeys) {
      errors.push(`config.${key}: unknown key`);
    }
  } else if (unknownTopLevelKeys.length > 0) {
    warnings.push(
      `config: ignored ${unknownTopLevelKeys.length} unknown top-level key${unknownTopLevelKeys.length === 1 ? "" : "s"}`,
    );
  }

  const readNumber = (
    key: string,
    opts?: { min?: number; integer?: boolean },
  ): number | undefined => {
    if (!(key in obj)) {
      changed = true;
      return undefined;
    }
    const value = obj[key];
    const integer = opts?.integer ?? true;
    if (typeof value !== "number" || Number.isNaN(value) || !Number.isFinite(value)) {
      errors.push(`config.${key}: expected number`);
      changed = true;
      return undefined;
    }
    if (integer && !Number.isInteger(value)) {
      errors.push(`config.${key}: expected integer`);
      changed = true;
      return undefined;
    }
    if (opts?.min !== undefined && value < opts.min) {
      errors.push(`config.${key}: expected >= ${opts.min}`);
      changed = true;
      return undefined;
    }
    return value;
  };

  const readString = (key: string): string | undefined => {
    if (!(key in obj)) {
      changed = true;
      return undefined;
    }
    const value = obj[key];
    if (typeof value !== "string" || value.trim().length === 0) {
      errors.push(`config.${key}: expected non-empty string`);
      changed = true;
      return undefined;
    }
    return value;
  };

  if (obj.features !== undefined) {
    // Switches an earlier server had: `godotPane` switched the removed Godot pane, the rest only
    // hid app surfaces that are now always there. Older files keep validating, even strictly;
    // load drops them on rewrite.
    let rawFeatures = obj.features;
    if (
      isRecord(rawFeatures) &&
      Object.keys(rawFeatures).some((key) => RETIRED_FEATURES.has(key))
    ) {
      rawFeatures = Object.fromEntries(
        Object.entries(rawFeatures).filter(([key]) => !RETIRED_FEATURES.has(key)),
      );
      warnings.push("config.features: retired switches ignored; Oppi no longer reads them");
      changed = true;
    }
    // A switch this server does not have (written by a newer one) is dropped unless strict.
    const features = parseFeaturePatch(rawFeatures, strictUnknown ? "refuse" : "drop");
    if (typeof features === "string") {
      errors.push(`config.features: ${features}`);
    } else {
      config.features = features;
    }
  }

  if (obj.profile !== undefined) {
    if (isServerProfile(obj.profile)) {
      config.profile = obj.profile;
    } else {
      errors.push(`config.profile: expected one of ${SERVER_PROFILES.join(", ")}`);
    }
  }

  if (obj.experimental !== undefined) {
    if (!isRecord(obj.experimental)) {
      errors.push("config.experimental: expected object");
    } else {
      for (const key of Object.keys(obj.experimental)) {
        if (
          key !== "serverDurable" &&
          key !== "serverDurableRevision" &&
          key !== "durableExtensions" &&
          strictUnknown
        ) {
          errors.push(`config.experimental.${key}: unknown key`);
        }
      }
      const experimental: NonNullable<ServerConfig["experimental"]> = {};
      if ("serverDurable" in obj.experimental) {
        if (typeof obj.experimental.serverDurable !== "boolean") {
          errors.push("config.experimental.serverDurable: expected boolean");
        } else {
          experimental.serverDurable = obj.experimental.serverDurable;
        }
      }
      if ("serverDurableRevision" in obj.experimental) {
        if (isRevision(obj.experimental.serverDurableRevision)) {
          experimental.serverDurableRevision = obj.experimental.serverDurableRevision;
        } else {
          errors.push(
            "config.experimental.serverDurableRevision: expected a non-negative safe integer",
          );
        }
      }
      if ("durableExtensions" in obj.experimental) {
        const parsed = validateDurableExtensionSwitches(obj.experimental.durableExtensions);
        if (!parsed.ok) {
          errors.push(parsed.error);
        } else {
          experimental.durableExtensions = parsed.switches;
        }
      }
      if (Object.keys(experimental).length > 0) {
        config.experimental = experimental;
      }
    }
  }

  const configVersion = readNumber("configVersion", { min: 1 });
  if (configVersion !== undefined) {
    config.configVersion = configVersion;
  }
  // Version 3: a bare session became plain Pi, and the built-in features that shipped on now ship
  // off. A config.json from before that never chose them kept each one on, so it keeps it in
  // `enabled` once with the new version; a new config.json starts minimal.
  if ((configVersion ?? 0) < MINIMAL_DEFAULTS_CONFIG_VERSION) {
    // Each of them has one list from now on, `enabled`: one the owner had disabled stays out of
    // it, and its `disabled` entry goes.
    const switches = config.experimental?.durableExtensions ?? {};
    const disabled = new Set(switches.disabled ?? []);
    const enabled = [...(switches.enabled ?? [])];
    for (const name of FORMERLY_DEFAULT_EXTENSIONS)
      if (!disabled.has(name) && !enabled.includes(name)) enabled.push(name);
    config.experimental = {
      ...config.experimental,
      durableExtensions: {
        ...switches,
        ...(switches.disabled
          ? {
              disabled: switches.disabled.filter(
                (name) => !FORMERLY_DEFAULT_EXTENSIONS.includes(name),
              ),
            }
          : {}),
        enabled,
      },
    };
    config.configVersion = MINIMAL_DEFAULTS_CONFIG_VERSION;
    changed = true;
  }
  // Version 5: read aloud's `http` adapter is the OpenAI adapter, now named `openai`, and its
  // endpoint is the OpenAI-style base URL including `/v1`. An old endpoint-only config inferred
  // `http` too, so it gets the same base URL; an `api.x.ai` endpoint inferred xai and stays.
  let rawTts = obj.tts;
  if ((configVersion ?? 0) < OPENAI_TTS_CONFIG_VERSION) {
    if (isRecord(rawTts)) rawTts = migrateReadAloudConfig(rawTts);
    config.configVersion = OPENAI_TTS_CONFIG_VERSION;
    changed = true;
  }

  const port = readNumber("port", { min: 0 });
  if (port !== undefined && port <= 65_535) {
    config.port = port;
  } else if (port !== undefined) {
    errors.push("config.port: expected <= 65535");
    changed = true;
  }

  // Absent is the default (loopback plus Tailscale addresses), not a key to backfill.
  const host = "host" in obj ? readString("host") : undefined;
  if (host !== undefined) {
    config.host = host;
  }

  const configuredDataDir = readString("dataDir");
  if (configuredDataDir !== undefined) {
    config.dataDir = configuredDataDir;
  }

  const sessionIdleTimeoutMs = readNumber("sessionIdleTimeoutMs", { min: 1 });
  if (sessionIdleTimeoutMs !== undefined) {
    config.sessionIdleTimeoutMs = sessionIdleTimeoutMs;
  }

  const maxSessionsPerWorkspace = readNumber("maxSessionsPerWorkspace", { min: 1 });
  if (maxSessionsPerWorkspace !== undefined) {
    config.maxSessionsPerWorkspace = maxSessionsPerWorkspace;
  }

  const maxSessionsGlobal = readNumber("maxSessionsGlobal", { min: 1 });
  if (maxSessionsGlobal !== undefined) {
    config.maxSessionsGlobal = maxSessionsGlobal;
  }

  if (!("runtimePathEntries" in obj)) {
    changed = true;
  } else if (Array.isArray(obj.runtimePathEntries)) {
    const entries: string[] = [];
    for (let i = 0; i < obj.runtimePathEntries.length; i++) {
      const value = obj.runtimePathEntries[i];
      if (typeof value !== "string" || value.trim().length === 0) {
        errors.push(`config.runtimePathEntries[${i}]: expected non-empty string`);
        changed = true;
        continue;
      }
      entries.push(value.trim());
    }
    config.runtimePathEntries = entries;
  } else {
    errors.push("config.runtimePathEntries: expected array of strings");
    changed = true;
  }

  if (!("runtimeEnv" in obj)) {
    changed = true;
  } else if (isRecord(obj.runtimeEnv)) {
    const runtimeEnv: Record<string, string> = {};
    for (const [key, value] of Object.entries(obj.runtimeEnv)) {
      if (typeof value !== "string") {
        errors.push(`config.runtimeEnv.${key}: expected string`);
        changed = true;
        continue;
      }
      runtimeEnv[key] = value;
    }
    config.runtimeEnv = runtimeEnv;
  } else {
    errors.push("config.runtimeEnv: expected object with string values");
    changed = true;
  }

  // The prompt hints were on until they became opt-in. A config.json without a saved value is
  // from a server that never chose: it keeps the hints on, and the load's rewrite saves that as
  // its choice, once. Only a new config.json (`createDefaultConfig`) starts with them off.
  for (const key of ["oppiDocsPrompt", "oppiCliPrompt"] as const) {
    const saved =
      key in obj ? readEnabledSetting(obj[key], `config.${key}`, strictUnknown, errors) : undefined;
    if (!saved) changed = true;
    config[key] = saved ?? { enabled: true };
  }

  if (!("serverMetrics" in obj)) {
    changed = true;
  } else {
    config.serverMetrics =
      readEnabledSetting(obj.serverMetrics, "config.serverMetrics", strictUnknown, errors) ??
      config.serverMetrics;
  }

  // No default: absent means never saved, which the one-time migration from the old settings file
  // tells apart from a saved value.
  if ("mobileOutputGuide" in obj) {
    const saved = readEnabledSetting(
      obj.mobileOutputGuide,
      "config.mobileOutputGuide",
      strictUnknown,
      errors,
    );
    if (saved) config.mobileOutputGuide = saved;
  }

  const parseTlsConfig = (
    value: unknown,
    path: string,
  ): NonNullable<ServerConfig["tls"]> | null => {
    if (!isRecord(value)) {
      errors.push(`${path}: expected object`);
      changed = true;
      return null;
    }

    const allowed = new Set(["mode", "certPath", "keyPath", "caPath", "allowInsecureNetworkHttp"]);
    if (strictUnknown) {
      for (const key of Object.keys(value)) {
        if (!allowed.has(key)) {
          errors.push(`${path}.${key}: unknown key`);
        }
      }
    }

    const validModes = new Set(["auto", "tailscale", "self-signed", "manual", "disabled"]);

    if (typeof value.mode !== "string" || !validModes.has(value.mode)) {
      errors.push(`${path}.mode: expected one of auto|tailscale|self-signed|manual|disabled`);
      changed = true;
      return null;
    }

    const tls: NonNullable<ServerConfig["tls"]> = {
      mode: value.mode as NonNullable<ServerConfig["tls"]>["mode"],
    };

    const readOptionalString = (key: "certPath" | "keyPath" | "caPath"): void => {
      if (!(key in value)) return;
      const rawValue = value[key];
      if (typeof rawValue !== "string" || rawValue.trim().length === 0) {
        errors.push(`${path}.${key}: expected non-empty string`);
        changed = true;
        return;
      }
      tls[key] = rawValue;
    };

    readOptionalString("certPath");
    readOptionalString("keyPath");
    readOptionalString("caPath");

    if ("allowInsecureNetworkHttp" in value) {
      if (typeof value.allowInsecureNetworkHttp !== "boolean") {
        errors.push(`${path}.allowInsecureNetworkHttp: expected boolean`);
        changed = true;
      } else {
        tls.allowInsecureNetworkHttp = value.allowInsecureNetworkHttp;
      }
    }

    if (tls.mode === "manual") {
      if (!tls.certPath) {
        errors.push(`${path}.certPath: required when mode=manual`);
        changed = true;
      }
      if (!tls.keyPath) {
        errors.push(`${path}.keyPath: required when mode=manual`);
        changed = true;
      }
    }

    return tls;
  };

  if ("tls" in obj) {
    const errorsBeforeTls = errors.length;
    const parsed = parseTlsConfig(obj.tls, "config.tls");
    if (errors.length > errorsBeforeTls) {
      invalidTls = obj.tls;
    } else if (parsed) {
      config.tls = parsed;
    }
  } else {
    // A paired config without `tls` predates the TLS key and was always
    // backfilled to self-signed. Keep that: the new-config `disabled` default
    // would make an already-served host refuse to bind until the operator sets
    // a mode by hand. An unpaired one has not chosen yet, so `disabled` stays.
    if (typeof obj.token === "string" && obj.token.length > 0) {
      config.tls = { mode: "self-signed" };
    }
    changed = true;
  }

  if ("publicUrl" in obj) {
    if (typeof obj.publicUrl !== "string") {
      errors.push("config.publicUrl: expected https URL string");
      changed = true;
    } else {
      const parsed = parsePublicUrl(obj.publicUrl);
      if (!parsed.ok) {
        errors.push(`config.publicUrl: ${parsed.error}`);
        changed = true;
      } else {
        config.publicUrl = parsed.value.href;
        if (parsed.value.href !== obj.publicUrl.trim()) {
          changed = true;
        }
      }
    }
  }

  if ("proxy" in obj) {
    if (!isRecord(obj.proxy)) {
      errors.push("config.proxy: expected object");
      changed = true;
    } else {
      const proxyObj = obj.proxy;
      if (strictUnknown) {
        for (const key of Object.keys(proxyObj)) {
          if (key !== "trustedPeers") {
            errors.push(`config.proxy.${key}: unknown key`);
          }
        }
      }
      if (!("trustedPeers" in proxyObj)) {
        errors.push("config.proxy.trustedPeers: required when proxy is set");
        changed = true;
      } else {
        const parsed = parseTrustedPeers(proxyObj.trustedPeers);
        if (!parsed.ok) {
          errors.push(`config.proxy.trustedPeers: ${parsed.error}`);
          changed = true;
        } else {
          config.proxy = { trustedPeers: parsed.value };
        }
      }
    }
  }

  if (config.proxy && !config.publicUrl) {
    errors.push(
      "config.proxy.trustedPeers: requires publicUrl so Oppi knows the public HTTPS origin",
    );
    changed = true;
    delete config.proxy;
  }

  // Pairing/auth/push runtime state — passthrough (no strict schema validation, optional)
  if ("token" in obj && typeof obj.token === "string") {
    config.token = obj.token;
  }

  if ("pairingToken" in obj && typeof obj.pairingToken === "string") {
    config.pairingToken = obj.pairingToken;
  }

  if (
    "pairingTokenExpiresAt" in obj &&
    typeof obj.pairingTokenExpiresAt === "number" &&
    Number.isFinite(obj.pairingTokenExpiresAt)
  ) {
    config.pairingTokenExpiresAt = obj.pairingTokenExpiresAt;
  }

  // The origin belongs to the outstanding invite; without one it is stale.
  if (config.pairingToken && "pairingTokenOrigin" in obj) {
    const origin = normalizePairingTokenOrigin(obj.pairingTokenOrigin);
    if (origin) config.pairingTokenOrigin = origin;
  }

  if ("pairingCode" in obj) {
    const slot = normalizePairingCodeSlot(obj.pairingCode);
    if (slot) config.pairingCode = slot;
  }

  if ("auth" in obj) {
    const auth = normalizeAuthConfig(obj.auth, errors, warnings);
    if (auth) config.auth = auth;
  }

  if ("authDevices" in obj && Array.isArray(obj.authDevices)) {
    config.authDevices = (obj.authDevices as unknown[]).flatMap((value) => {
      if (!isRecord(value)) return [];
      if (typeof value.id !== "string" || value.id.trim().length === 0) return [];
      if (typeof value.name !== "string") return [];
      const scope = value.scope === "admin" || value.scope === "mirror" ? value.scope : "device";
      const createdAt =
        typeof value.createdAt === "number" && Number.isFinite(value.createdAt)
          ? value.createdAt
          : Date.now();
      const lastUsedAt =
        typeof value.lastUsedAt === "number" && Number.isFinite(value.lastUsedAt)
          ? value.lastUsedAt
          : undefined;
      const revokedAt =
        typeof value.revokedAt === "number" && Number.isFinite(value.revokedAt)
          ? value.revokedAt
          : undefined;
      const publicKey = normalizeDevicePublicKey(value.publicKey);
      if (!publicKey) return [];
      const pairing = normalizeDevicePairingInfo(value.pairing);
      return [
        {
          id: value.id,
          name: value.name,
          publicKey,
          scope,
          createdAt,
          ...(lastUsedAt !== undefined ? { lastUsedAt } : {}),
          ...(revokedAt !== undefined ? { revokedAt } : {}),
          ...(pairing ? { pairing } : {}),
        },
      ];
    });
  }

  if ("authAccessTokens" in obj && Array.isArray(obj.authAccessTokens)) {
    config.authAccessTokens = (obj.authAccessTokens as unknown[]).flatMap((value) => {
      if (!isRecord(value)) return [];
      if (typeof value.id !== "string" || value.id.trim().length === 0) return [];
      if (typeof value.tokenHash !== "string" || value.tokenHash.trim().length === 0) return [];
      if (typeof value.deviceId !== "string" || value.deviceId.trim().length === 0) return [];
      const scope = value.scope === "admin" || value.scope === "mirror" ? value.scope : "device";
      const createdAt =
        typeof value.createdAt === "number" && Number.isFinite(value.createdAt)
          ? value.createdAt
          : Date.now();
      const expiresAt =
        typeof value.expiresAt === "number" && Number.isFinite(value.expiresAt)
          ? value.expiresAt
          : createdAt;
      const lastUsedAt =
        typeof value.lastUsedAt === "number" && Number.isFinite(value.lastUsedAt)
          ? value.lastUsedAt
          : undefined;
      return [
        {
          id: value.id,
          tokenHash: value.tokenHash,
          deviceId: value.deviceId,
          scope,
          createdAt,
          expiresAt,
          ...(lastUsedAt !== undefined ? { lastUsedAt } : {}),
        },
      ];
    });
  }

  if ("push" in obj) {
    if (!isRecord(obj.push)) {
      errors.push("config.push: expected object");
      changed = true;
    } else {
      const pushObj = obj.push;
      if (strictUnknown) {
        for (const key of Object.keys(pushObj)) {
          if (key !== "mode" && key !== "relays") errors.push(`config.push.${key}: unknown key`);
        }
      }
      const mode = pushObj.mode ?? "relay";
      if (mode !== "off" && mode !== "relay") {
        errors.push("config.push.mode: expected off or relay");
        changed = true;
      } else {
        const push: PushConfig = { mode };
        if ("relays" in pushObj) {
          const parsed = parseRelayOrigins(pushObj.relays);
          if (parsed.ok) {
            push.relays = parsed.value;
          } else {
            errors.push(`config.push.relays: ${parsed.error}`);
            changed = true;
          }
        }
        config.push = push;
      }
    }
  }

  if ("pushRegistrations" in obj && Array.isArray(obj.pushRegistrations)) {
    const entries = obj.pushRegistrations as unknown[];
    const registrations = entries.flatMap((value) => {
      const registration = normalizePushRegistration(value);
      return registration ? [registration] : [];
    });
    // An unreadable registration cannot be sealed to; the app registers again.
    if (registrations.length !== entries.length) {
      changed = true;
      warnings.push(
        `config.pushRegistrations: dropped ${entries.length - registrations.length} invalid`,
      );
    }
    config.pushRegistrations = registrations;
  }
  // ASR / dictation pipeline config
  if ("asr" in obj && isRecord(obj.asr)) {
    const asr = obj.asr;
    const allowedAsrKeys = new Set([
      "sttEndpoint",
      "backend",
      "provider",
      "modelProvider",
      "sttModel",
      "language",
      "liveVoiceBackend",
      "fishRealtimeEndpoint",
    ]);
    const retiredAsrKeys = new Set(["extension"]);

    if ("extension" in asr) {
      warnings.push("config.asr.extension: ignored; Pi-extension STT is no longer supported");
      changed = true;
    }

    if (strictUnknown) {
      for (const key of Object.keys(asr)) {
        if (!allowedAsrKeys.has(key) && !retiredAsrKeys.has(key)) {
          errors.push(`config.asr.${key}: unknown key`);
        }
      }
    }

    const asrConfig: NonNullable<ServerConfig["asr"]> = {};

    if ("backend" in asr) {
      if (asr.backend === "http") {
        asrConfig.backend = "http";
      } else if (asr.backend === "pi-extension") {
        if (strictUnknown) {
          errors.push("config.asr.backend: expected http");
        } else {
          warnings.push(
            "config.asr.backend: ignored pi-extension; server dictation is HTTP/Yuwp only",
          );
        }
        changed = true;
      } else {
        errors.push("config.asr.backend: expected http");
        changed = true;
      }
    }

    // A rejected endpoint leaves dictation off: dropping only the field would send audio to
    // the provider's default host instead of the one the config names.
    let endpointRejected = false;
    const sttEndpoint = typeof asr.sttEndpoint === "string" ? asr.sttEndpoint.trim() : "";
    if (sttEndpoint.length > 0) {
      // xAI streams over a WebSocket, so a ws(s) URL (a proxy, say) is an endpoint for it too.
      const provider = typeof asr.provider === "string" ? asr.provider : undefined;
      const xai = resolveAsrProvider({ provider, sttEndpoint }) === "xai";
      if (httpOrigin(sttEndpoint) || (xai && isWebSocketUrl(sttEndpoint))) {
        asrConfig.sttEndpoint = sttEndpoint;
      } else {
        errors.push(
          xai
            ? "config.asr.sttEndpoint: expected http(s) or ws(s) URL"
            : "config.asr.sttEndpoint: expected http(s) URL",
        );
        endpointRejected = true;
        changed = true;
      }
    }
    if ("provider" in asr) {
      if (asr.provider === "http" || asr.provider === "xai" || asr.provider === "openai") {
        asrConfig.provider = asr.provider;
      } else {
        errors.push("config.asr.provider: expected http, openai, or xai");
        changed = true;
      }
    }
    for (const key of ["modelProvider", "language"] as const) {
      const value = asr[key];
      if (typeof value === "string") {
        if (value.trim().length > 0) asrConfig[key] = value.trim();
      } else if (value !== undefined) {
        errors.push(`config.asr.${key}: expected string`);
        changed = true;
      }
    }
    if (typeof asr.sttModel === "string" && asr.sttModel.trim().length > 0) {
      asrConfig.sttModel = asr.sttModel.trim();
    } else if ("sttModel" in asr && asr.sttModel !== undefined && asr.sttModel !== "") {
      errors.push("config.asr.sttModel: expected string");
      changed = true;
    }
    if (asr.liveVoiceBackend !== undefined) {
      if (
        asr.liveVoiceBackend === "yuwp" ||
        asr.liveVoiceBackend === "grok-voice" ||
        asr.liveVoiceBackend === "fish-realtime" ||
        asr.liveVoiceBackend === "openrouter"
      ) {
        asrConfig.liveVoiceBackend = asr.liveVoiceBackend;
      } else {
        errors.push(
          "config.asr.liveVoiceBackend: expected yuwp, grok-voice, fish-realtime, or openrouter",
        );
      }
    }
    const fishEndpoint =
      typeof asr.fishRealtimeEndpoint === "string" ? asr.fishRealtimeEndpoint.trim() : undefined;
    if (fishEndpoint && isWebSocketUrl(fishEndpoint)) {
      asrConfig.fishRealtimeEndpoint = fishEndpoint;
    } else if (asr.fishRealtimeEndpoint !== undefined && fishEndpoint !== "") {
      errors.push("config.asr.fishRealtimeEndpoint: expected ws(s) URL");
      changed = true;
    }
    if (asrConfig.provider === "openai" && !asrConfig.sttEndpoint && !asrConfig.modelProvider) {
      errors.push("config.asr.sttEndpoint: required for provider openai without modelProvider");
      changed = true;
    }
    // An invalid explicit provider must not silently become the HTTP backend.
    if (
      Object.keys(asrConfig).length > 0 &&
      !endpointRejected &&
      (!("provider" in asr) || asrConfig.provider)
    ) {
      config.asr = asrConfig;
    }
  }

  // Read-aloud (TTS) config
  if ("tts" in obj) {
    if (!isRecord(rawTts)) {
      errors.push("config.tts: expected object");
      changed = true;
    } else {
      const parsed = parseReadAloudConfig(rawTts, strictUnknown);
      errors.push(...parsed.errors);
      if (parsed.changed) changed = true;
      // An invalid provider or endpoint must not silently enable another backend.
      if (parsed.config) config.tts = parsed.config;
    }
  }

  if ("providerQuotas" in obj) {
    if (!isRecord(obj.providerQuotas)) {
      errors.push("config.providerQuotas: expected object");
      changed = true;
    } else {
      const providerQuotas = obj.providerQuotas;
      if (strictUnknown) {
        for (const key of Object.keys(providerQuotas)) {
          if (key !== "openaiUseCodexPlan") {
            errors.push(`config.providerQuotas.${key}: unknown key`);
          }
        }
      }
      if ("openaiUseCodexPlan" in providerQuotas) {
        if (typeof providerQuotas.openaiUseCodexPlan === "boolean") {
          config.providerQuotas = { openaiUseCodexPlan: providerQuotas.openaiUseCodexPlan };
        } else {
          errors.push("config.providerQuotas.openaiUseCodexPlan: expected boolean");
          changed = true;
        }
      }
    }
  }

  // Image attachment preprocessing configuration
  if ("images" in obj) {
    if (!isRecord(obj.images)) {
      errors.push("config.images: expected object");
      changed = true;
    } else {
      const images = obj.images;
      const allowedImageKeys = new Set(["autoResize"]);

      if (strictUnknown) {
        for (const key of Object.keys(images)) {
          if (!allowedImageKeys.has(key)) {
            errors.push(`config.images.${key}: unknown key`);
          }
        }
      }

      const imageConfig: NonNullable<ServerConfig["images"]> = {};
      if ("autoResize" in images) {
        if (typeof images.autoResize === "boolean") {
          imageConfig.autoResize = images.autoResize;
        } else {
          errors.push("config.images.autoResize: expected boolean");
          changed = true;
        }
      }

      config.images = {
        ...(config.images ?? {}),
        ...imageConfig,
      };
    }
  }

  if ("fileEditing" in obj) {
    if (!isRecord(obj.fileEditing)) {
      errors.push("config.fileEditing: expected object");
      changed = true;
    } else {
      const fileEditing = obj.fileEditing;
      if (strictUnknown) {
        for (const key of Object.keys(fileEditing)) {
          if (key !== "hostFiles") errors.push(`config.fileEditing.${key}: unknown key`);
        }
      }
      if ("hostFiles" in fileEditing) {
        if (typeof fileEditing.hostFiles === "boolean") {
          config.fileEditing = { hostFiles: fileEditing.hostFiles };
        } else {
          errors.push("config.fileEditing.hostFiles: expected boolean");
          changed = true;
        }
      }
    }
  }

  if ("terminal" in obj) {
    if (!isRecord(obj.terminal)) {
      errors.push("config.terminal: expected object");
      changed = true;
    } else {
      const terminal = obj.terminal;
      if (strictUnknown) {
        for (const key of Object.keys(terminal)) {
          if (key !== "hostShell") errors.push(`config.terminal.${key}: unknown key`);
        }
      }
      if ("hostShell" in terminal) {
        if (typeof terminal.hostShell === "boolean") {
          config.terminal = { hostShell: terminal.hostShell };
        } else {
          errors.push("config.terminal.hostShell: expected boolean");
          changed = true;
        }
      }
    }
  }

  if ("liveStreams" in obj) {
    const liveStreams = obj.liveStreams;
    if (!isRecord(liveStreams)) {
      errors.push("config.liveStreams: expected object");
      changed = true;
    } else {
      if (strictUnknown) {
        for (const key of Object.keys(liveStreams)) {
          if (key !== "rtmpPort") errors.push(`config.liveStreams.${key}: unknown key`);
        }
      }
      const port = liveStreams.rtmpPort;
      if (port === undefined) {
        config.liveStreams = {};
      } else if (
        typeof port === "number" &&
        Number.isInteger(port) &&
        port >= 0 &&
        port <= 65_535
      ) {
        config.liveStreams = { rtmpPort: port };
      } else {
        errors.push("config.liveStreams.rtmpPort: expected an integer from 0 to 65535");
        changed = true;
      }
    }
  }

  if ("uploadStore" in obj) {
    if (!isRecord(obj.uploadStore)) {
      errors.push("config.uploadStore: expected object");
      changed = true;
    } else {
      const upload = obj.uploadStore;
      const allowedUploadKeys = new Set([
        "mode",
        "path",
        "maxFileBytes",
        "maxTurnBytes",
        "unusedTtlMs",
        "retainedTtlMs",
        "allowedMimeTypes",
      ]);

      if (strictUnknown) {
        for (const key of Object.keys(upload)) {
          if (!allowedUploadKeys.has(key)) {
            errors.push(`config.uploadStore.${key}: unknown key`);
          }
        }
      }

      const uploadConfig: NonNullable<ServerConfig["uploadStore"]> = {};
      if ("mode" in upload) {
        if (upload.mode === "local") {
          uploadConfig.mode = "local";
        } else {
          errors.push("config.uploadStore.mode: expected local");
          changed = true;
        }
      }

      const readOptionalUploadString = (key: "path"): void => {
        if (!(key in upload)) {
          return;
        }
        if (typeof upload[key] === "string" && upload[key].trim().length > 0) {
          uploadConfig[key] = upload[key].trim();
          return;
        }
        errors.push(`config.uploadStore.${key}: expected non-empty string`);
        changed = true;
      };

      const readOptionalUploadInt = (
        key: "maxFileBytes" | "maxTurnBytes" | "unusedTtlMs" | "retainedTtlMs",
      ): void => {
        if (!(key in upload) || upload[key] === undefined) {
          return;
        }
        if (typeof upload[key] === "number" && Number.isInteger(upload[key]) && upload[key] >= 1) {
          uploadConfig[key] = upload[key];
          return;
        }
        errors.push(`config.uploadStore.${key}: expected positive integer`);
        changed = true;
      };

      readOptionalUploadString("path");
      readOptionalUploadInt("maxFileBytes");
      readOptionalUploadInt("maxTurnBytes");
      // Before uploads were limited only by free disk space, every new config was written
      // with 50 MiB and 100 MiB caps. Those exact values are that old default, not an
      // owner's choice: drop them so the file falls back to no cap.
      if (uploadConfig.maxFileBytes === RETIRED_DEFAULT_MAX_FILE_BYTES) {
        delete uploadConfig.maxFileBytes;
        changed = true;
      }
      if (uploadConfig.maxTurnBytes === RETIRED_DEFAULT_MAX_TURN_BYTES) {
        delete uploadConfig.maxTurnBytes;
        changed = true;
      }
      readOptionalUploadInt("unusedTtlMs");
      readOptionalUploadInt("retainedTtlMs");

      if ("allowedMimeTypes" in upload) {
        if (
          Array.isArray(upload.allowedMimeTypes) &&
          upload.allowedMimeTypes.every(
            (value) => typeof value === "string" && value.trim().length > 0,
          )
        ) {
          uploadConfig.allowedMimeTypes = upload.allowedMimeTypes.map((value) => value.trim());
        } else {
          errors.push("config.uploadStore.allowedMimeTypes: expected array of non-empty strings");
          changed = true;
        }
      }

      config.uploadStore = {
        ...(config.uploadStore ?? {}),
        ...uploadConfig,
      };
    }
  }

  return { valid: errors.length === 0, errors, warnings, config, changed, invalidTls };
}

function isLivePid(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

function configLockPidPath(lockDir: string): string {
  return join(lockDir, "pid");
}

function configLockHeldByLiveProcess(lockDir: string): boolean {
  try {
    if (!existsSync(lockDir)) return false;
    const pidPath = configLockPidPath(lockDir);
    if (!existsSync(pidPath)) {
      // mkdir succeeded but pid is not written yet. Do not rmdir a fresh empty dir.
      return Date.now() - statSync(lockDir).mtimeMs <= 1_000;
    }
    const parsed = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);
    if (Number.isInteger(parsed) && parsed > 0) return isLivePid(parsed);
    return Date.now() - statSync(lockDir).mtimeMs <= 1_000;
  } catch {
    return false;
  }
}

function staleConfigLockError(lockDir: string, pid: number): Error {
  return new Error(
    `Stale config lock: ${lockDir} (pid ${pid} is dead). Remove that directory and retry.`,
  );
}

/** Recover only an empty lock dir. Never unlink a pid file we did not write. */
function tryRecoverEmptyConfigLock(lockDir: string): void {
  if (existsSync(configLockPidPath(lockDir))) return;
  try {
    rmdirSync(lockDir);
  } catch {
    // ENOTEMPTY if a replacement holder already wrote a pid file.
  }
}

function releaseConfigLock(lockDir: string, ownerPid: number): void {
  const pidPath = configLockPidPath(lockDir);
  try {
    const parsed = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);
    if (parsed !== ownerPid) return;
    unlinkSync(pidPath);
  } catch {
    return;
  }
  try {
    rmdirSync(lockDir);
  } catch {
    // Another process is in the directory.
  }
}

export class ConfigStore {
  private readonly dataDir: string;
  private readonly configPath: string;
  private readonly workspacesDir: string;
  private config: ServerConfig;
  private invalidTlsOnDisk: unknown;
  /** Whether the load found invalid fields in config.json, which it reads as defaults. */
  private loadFoundFieldErrors = false;

  constructor(dataDir: string = DEFAULT_DATA_DIR) {
    this.dataDir = dataDir;
    this.configPath = join(this.dataDir, "config.json");
    this.workspacesDir = join(this.dataDir, "workspaces");

    this.ensureDirectories();
    // Before the load, which drops the `autoTitle` key this step backs up and carries over. Under
    // the config lock like every other config write, and only when there is something to do, so
    // a read-only command never waits on a lock.
    if (hasAutoTitle(this.dataDir)) this.withLock(() => extractAutoTitle(this.dataDir));
    this.config = this.loadConfig();
    carryOverLegacyMobileOutputGuide(this.dataDir, this.loadFoundFieldErrors, (mutator) =>
      this.mutate(mutator),
    );
  }

  /**
   * Explanation when config.json holds a `tls` block that failed validation.
   * Loading falls back to the `disabled` default for it; startup must say why
   * TLS is off instead of reporting only "TLS disabled".
   */
  describeInvalidTlsConfig(): string | null {
    const result = ConfigStore.validateConfigFile(this.configPath, this.dataDir, false);
    const tlsErrors = result.errors.filter((error) => error.includes("config.tls"));
    if (tlsErrors.length === 0) return null;
    return (
      `${tlsErrors.join("; ")}. The invalid tls block loads as tls.mode=disabled, so the server ` +
      "will not start. Fix it with `oppi config set tls.mode self-signed` " +
      "(or tailscale, manual, disabled)."
    );
  }

  private ensureDirectories(): void {
    for (const dir of [this.dataDir, this.workspacesDir]) {
      if (!existsSync(dir)) {
        mkdirSync(dir, { recursive: true, mode: 0o700 });
      }
    }
  }

  static getDefaultConfig(dataDir: string = DEFAULT_DATA_DIR): ServerConfig {
    return createDefaultConfig(dataDir);
  }

  static validateConfig(
    raw: unknown,
    dataDir: string = DEFAULT_DATA_DIR,
    strictUnknown: boolean = true,
  ): ConfigValidationResult {
    const result = normalizeConfig(raw, dataDir, strictUnknown);
    return {
      valid: result.valid,
      errors: result.errors,
      warnings: result.warnings,
      config: result.config,
    };
  }

  static validateConfigFile(
    configPath: string,
    dataDir: string = dirname(configPath),
    strictUnknown: boolean = true,
  ): ConfigValidationResult {
    if (!existsSync(configPath)) {
      return {
        valid: false,
        errors: [`${configPath}: file not found`],
        warnings: [],
      };
    }

    let raw: unknown;
    try {
      raw = JSON.parse(readFileSync(configPath, "utf-8"));
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      return {
        valid: false,
        errors: [`${configPath}: invalid JSON (${message})`],
        warnings: [],
      };
    }

    const result = ConfigStore.validateConfig(raw, dataDir, strictUnknown);
    if (result.errors.length > 0) {
      result.errors = result.errors.map((err) => `${configPath}: ${err}`);
      result.valid = false;
    }
    return result;
  }

  private loadConfig(): ServerConfig {
    if (existsSync(this.configPath)) {
      let normalized: ReturnType<typeof normalizeConfig>;
      try {
        const loadedRaw = JSON.parse(readFileSync(this.configPath, "utf-8")) as unknown;
        normalized = normalizeConfig(loadedRaw, this.dataDir, false);
      } catch (err: unknown) {
        const message = err instanceof Error ? err.message : String(err);
        log.warn("config_store.config_parse.failed", {
          configPath: this.configPath,
          error: message,
        });
        throw new Error(`${this.configPath}: invalid JSON (${message})`, { cause: err });
      }

      this.invalidTlsOnDisk = normalized.invalidTls;
      this.loadFoundFieldErrors = normalized.errors.length > 0;
      for (const err of normalized.errors) {
        log.warn("config_store.field.invalid", {
          issue: err,
          action: "using_default_for_invalid_field",
        });
      }
      for (const warning of normalized.warnings) {
        log.warn("config_store.validation.warning", {
          warning,
        });
      }

      // Safe rewrite only when the normalized config is fully valid.
      // This backfills new defaults (v2 security schema) without
      // accidentally masking invalid user-provided values.
      if (normalized.changed && normalized.errors.length === 0) {
        return this.rewriteLoadedConfig(normalized.config);
      }

      return normalized.config;
    }

    return this.persistAuthoritativeConfig({ createIfMissing: true });
  }

  /**
   * Persist a constructor snapshot that needs a disk rewrite. Tests wrap this
   * to interleave a live rotation after the first read and before the locked
   * re-read; the passed snapshot is never written.
   */
  private rewriteLoadedConfig(_stale: ServerConfig): ServerConfig {
    return this.persistAuthoritativeConfig({ createIfMissing: false });
  }

  private persistAuthoritativeConfig(options: { createIfMissing: boolean }): ServerConfig {
    return this.withLock(() => {
      if (existsSync(this.configPath)) {
        const normalized = this.readAuthoritativeConfig();
        if (normalized.changed && normalized.errors.length === 0) {
          this.saveConfig(normalized.config);
        }
        this.config = normalized.config;
        this.invalidTlsOnDisk = normalized.invalidTls;
        return this.config;
      }
      if (!options.createIfMissing) {
        throw new Error(`${this.configPath}: missing during locked rewrite`);
      }
      const defaults = ConfigStore.getDefaultConfig(this.dataDir);
      this.saveConfig(defaults);
      this.config = defaults;
      return defaults;
    });
  }

  private readAuthoritativeConfig(): ReturnType<typeof normalizeConfig> {
    try {
      const loadedRaw = JSON.parse(readFileSync(this.configPath, "utf-8")) as unknown;
      return normalizeConfig(loadedRaw, this.dataDir, false);
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      throw new Error(`${this.configPath}: failed to read authoritative config (${message})`, {
        cause: err,
      });
    }
  }

  private saveConfig(config: Omit<ServerConfig, "tls"> & { tls?: unknown }): void {
    // Durable: auth tokens and every setting live here; a crash must not lose or empty them.
    writeFileAtomic(this.configPath, JSON.stringify(config, null, 2), { durable: true });
  }

  getConfig(): ServerConfig {
    return this.config;
  }

  getConfigPath(): string {
    return this.configPath;
  }

  /**
   * Voice settings as saved on disk now. `oppi config set` writes the file from another
   * process, and a Live Voice call reads them when it starts, so a changed voice backend,
   * ASR endpoint, or TTS voice applies to the next call without a server restart. Falls back
   * to the loaded settings when the file cannot be read or parsed.
   */
  readVoiceConfig(): Pick<ServerConfig, "asr" | "tts"> {
    try {
      const raw = JSON.parse(readFileSync(this.configPath, "utf-8")) as unknown;
      const { config } = normalizeConfig(raw, this.dataDir, false);
      return { asr: config.asr, tts: config.tts };
    } catch (error) {
      log.warn("config_store.voice_config_read.failed", {
        configPath: this.configPath,
        error: error instanceof Error ? error.message : String(error),
      });
      return { asr: this.config.asr, tts: this.config.tts };
    }
  }

  getDataDir(): string {
    return this.dataDir;
  }

  getWorkspacesDir(): string {
    return this.workspacesDir;
  }

  /**
   * Locked read/merge/write against the latest disk snapshot. Callers that
   * compute arrays from current auth state must use `mutate` so they do not
   * write a stale in-memory copy over a concurrent rotation.
   */
  mutate(mutator: (latest: ServerConfig) => Partial<ServerConfig>): ServerConfig {
    return this.withLock(() => {
      this.reloadFromDisk();
      const updates = mutator(this.config);
      if (Object.keys(updates).length === 0) {
        return this.config;
      }
      return this.commitUpdates(updates);
    });
  }

  updateConfig(updates: Partial<ServerConfig>): void {
    this.mutate(() => updates);
  }

  private reloadFromDisk(): void {
    if (!existsSync(this.configPath)) return;
    const normalized = this.readAuthoritativeConfig();
    this.config = normalized.config;
    this.invalidTlsOnDisk = normalized.invalidTls;
  }

  private commitUpdates(updates: Partial<ServerConfig>): ServerConfig {
    const merged: ServerConfig = {
      ...this.config,
      ...updates,
    };

    const normalized = normalizeConfig(merged, this.dataDir, true);
    if (!normalized.valid) {
      throw new Error(`Invalid config update: ${normalized.errors.join("; ")}`);
    }
    // An unrelated write must not erase the operator's block or startup diagnostic.
    if (this.invalidTlsOnDisk !== undefined && !("tls" in updates)) {
      this.saveConfig({ ...normalized.config, tls: this.invalidTlsOnDisk });
    } else {
      this.saveConfig(normalized.config);
      this.invalidTlsOnDisk = undefined;
    }
    this.config = normalized.config;
    return this.config;
  }

  private withLock<T>(fn: () => T): T {
    const lockDir = `${this.configPath}.lock`;
    const pidPath = configLockPidPath(lockDir);
    const deadline = Date.now() + 5_000;
    let fileDescriptor: number | undefined;
    for (;;) {
      try {
        mkdirSync(lockDir);
        fileDescriptor = openSync(
          pidPath,
          constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY,
          0o600,
        );
        writeFileSync(fileDescriptor, `${process.pid}\n`);
        break;
      } catch (error) {
        if (fileDescriptor !== undefined) {
          try {
            closeSync(fileDescriptor);
          } catch {
            // already closed
          }
          fileDescriptor = undefined;
        }
        const code = (error as NodeJS.ErrnoException).code;
        if (code === "EEXIST") {
          if (configLockHeldByLiveProcess(lockDir)) {
            if (Date.now() > deadline) {
              throw new Error(`Timed out waiting for config lock: ${lockDir}`, { cause: error });
            }
          } else {
            if (existsSync(pidPath)) {
              const parsed = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);
              throw staleConfigLockError(lockDir, parsed);
            }
            tryRecoverEmptyConfigLock(lockDir);
          }
        } else {
          throw error;
        }
        if (Date.now() > deadline + 2_000) {
          throw new Error(`Timed out waiting for config lock: ${lockDir}`, { cause: error });
        }
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10);
      }
    }
    try {
      return fn();
    } finally {
      if (fileDescriptor !== undefined) {
        try {
          closeSync(fileDescriptor);
        } catch {
          // already closed
        }
      }
      releaseConfigLock(lockDir, process.pid);
    }
  }
}
