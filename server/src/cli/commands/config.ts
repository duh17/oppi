import * as c from "../../ansi.js";
import { redactCredentialString, redactCredentialValue } from "../../credential-redaction.js";
import type { ServerConfig } from "../../types.js";
import type { CliConfigCommandStorage } from "../connection-config.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeHumanLineRaw,
  writeJsonEnvelope,
} from "../output.js";
import { isRecord } from "../../json-shape.js";
import { forgetAutoChosenTlsMode } from "../first-run-tls.js";
import { SERVER_FEATURE_DEFAULTS, SERVER_FEATURES } from "../../server-features.js";

type ConfigValueType = "string" | "number" | "boolean" | "json";

type SettableConfigPath = {
  type: ConfigValueType;
  desc: string;
};

export const SETTABLE_CONFIG_KEYS: Record<string, SettableConfigPath> = {
  port: { type: "number", desc: "Server port" },
  host: { type: "string", desc: "Bind address" },
  maxSessionsGlobal: { type: "number", desc: "Max concurrent sessions" },
  maxSessionsPerWorkspace: { type: "number", desc: "Max sessions per workspace" },
  sessionIdleTimeoutMs: { type: "number", desc: "Session idle timeout (ms)" },
  runtimePathEntries: { type: "json", desc: "Runtime PATH entries JSON array" },
  runtimeEnv: { type: "json", desc: "Runtime env JSON object" },
  oppiDocsPrompt: { type: "json", desc: "Oppi docs prompt config JSON object" },
  "oppiDocsPrompt.enabled": {
    type: "boolean",
    desc: "Append packaged Oppi docs hint to Oppi sessions",
  },
  oppiCliPrompt: { type: "json", desc: "Oppi CLI prompt config JSON object" },
  "oppiCliPrompt.enabled": {
    type: "boolean",
    desc: "Append a concise Oppi CLI management hint to Oppi sessions",
  },
  "serverMetrics.enabled": {
    type: "boolean",
    desc: "Sample server and host CPU, memory, and disk every 30s for the Server Metrics page (opt-in, default false; restart, or toggle live in the app)",
  },
  "experimental.serverDurable": {
    type: "boolean",
    desc: "Durable Sessions: true makes new sessions that name no engine start durable, and --engine classic stays available (default false: every new session is classic; restart, or toggle live in the app's Server Settings). Existing durable sessions keep working when off",
  },
  "experimental.credentialVault": {
    type: "boolean",
    desc: "Experimental credential vault (login vault): off by default; the flag turns the experimental feature on. Once the root-owned vault marker is installed, the vault stays on and visible regardless of this flag, keeps vault mode enforced and fails closed even if this is off or removed (restart)",
  },
  "experimental.mirrorHosts": {
    type: "boolean",
    desc: "Mirror hosts: true lets a mirror bridge name the host it mirrors (such as Pi Roam), shown in place of the terminal mark; off (default false) refuses such a bridge. Terminal Pi mirrors work either way (restart)",
  },
  "experimental.localPhoneMcp": {
    type: "boolean",
    desc: "Phone tools for local MCP clients: true lets a program of yours on this Mac call your iPhone's phone tools through 'oppi mcp phone' over the owner's local socket, each call approved on the phone; off (default false) refuses it (restart)",
  },
  profile: {
    type: "string",
    desc: "Server profile: durable-only runs only durable sessions and turns off classic, Incognito, terminal Pi session import, and Oppi Mirror (default unset: everything; restart)",
  },
  features: {
    type: "json",
    desc: `Feature switches JSON object (${SERVER_FEATURES.join(", ")}; restart, or switch live in the app's Server Settings)`,
  },
  ...Object.fromEntries(
    SERVER_FEATURES.map((feature) => [
      `features.${feature}`,
      {
        type: "boolean",
        desc: `Offer ${feature} on this server (default ${SERVER_FEATURE_DEFAULTS[feature]}; restart, or switch live in the app's Server Settings)`,
      } satisfies SettableConfigPath,
    ]),
  ),
  "liveStreams.rtmpPort": {
    type: "number",
    desc: "Port of the Live Streams RTMP ingest on 127.0.0.1 (default 1935; read when the listener starts)",
  },
  tls: { type: "json", desc: "TLS config JSON object" },
  "tls.mode": { type: "string", desc: "TLS mode" },
  "tls.certPath": { type: "string", desc: "Manual TLS certificate path" },
  "tls.keyPath": { type: "string", desc: "Manual TLS private key path" },
  "tls.caPath": { type: "string", desc: "Self-signed CA certificate path" },
  "tls.allowInsecureNetworkHttp": {
    type: "boolean",
    desc: "Allow plain HTTP on non-loopback interfaces",
  },
  publicUrl: {
    type: "string",
    desc: "Phone-facing HTTPS origin (independent of listener host/port)",
  },
  proxy: { type: "json", desc: "Reverse-proxy trust config JSON object" },
  "proxy.trustedPeers": {
    type: "json",
    desc: "Immediate proxy peer IP/CIDR JSON array as Oppi sees them",
  },
  providerQuotas: { type: "json", desc: "Provider quota display config JSON object" },
  "providerQuotas.openaiUseCodexPlan": {
    type: "boolean",
    desc: "Show legacy Codex plan-wide usage on the official OpenAI row (same account/workspace; default false; restart)",
  },
  "auth.tailscalePairing": {
    type: "boolean",
    desc: "Allow same-user Tailscale pairing (POST /pair/tailscale; default true; restart)",
  },
  "auth.module": {
    type: "string",
    desc: "Absolute path to an owner auth module exporting approvePairing and/or gate (restart; a load failure makes network requests answer 503)",
  },
  push: { type: "json", desc: "Push config JSON object" },
  "push.mode": {
    type: "string",
    desc: "Push notifications: relay (default; end-to-end encrypted, sent only to phones that turn push on) or off",
  },
  "push.relays": {
    type: "json",
    desc: "Push relay origins JSON array: [primary] or [primary, standby] (default: Oppi's relay; only for self-signed app builds)",
  },
  asr: { type: "json", desc: "ASR config JSON object" },
  "asr.backend": { type: "string", desc: "STT backend: http" },
  "asr.provider": { type: "string", desc: "STT provider: http, openai, or xai" },
  "asr.modelProvider": {
    type: "string",
    desc: "Pi model provider for an openai STT backend (key and base URL)",
  },
  "asr.sttEndpoint": {
    type: "string",
    desc: "STT backend base URL (Yuwp, or an OpenAI-style URL including /v1)",
  },
  "asr.sttModel": { type: "string", desc: "STT model id" },
  "asr.language": { type: "string", desc: "BCP-47 language for openai transcription" },
  tts: { type: "json", desc: "Read-aloud (TTS) config JSON object" },
  "tts.provider": { type: "string", desc: "TTS provider: openai, yuwp, or xai" },
  "tts.modelProvider": {
    type: "string",
    desc: "Pi model provider for an openai TTS backend (key and base URL)",
  },
  "tts.endpoint": {
    type: "string",
    desc: "TTS base URL (openai: includes /v1; yuwp: Yuwp TTS)",
  },
  "tts.model": { type: "string", desc: "TTS model id (openai, yuwp)" },
  "tts.voice": { type: "string", desc: "TTS voice id" },
  "tts.language": { type: "string", desc: "TTS language for xai (BCP-47 or auto)" },
  "tts.sampleRate": {
    type: "number",
    desc: "openai PCM playback rate in Hz (default 24000, mono)",
  },
  "tts.responseFormat": {
    type: "string",
    desc: "openai response format: pcm (default, streamed) or wav (decoded with its rate)",
  },
  "asr.liveVoiceBackend": {
    type: "string",
    desc: "Live Voice media backend: yuwp, grok-voice, fish-realtime, or openrouter",
  },
  "asr.fishRealtimeEndpoint": {
    type: "string",
    desc: "Fish Realtime ws(s) socket (default ws://127.0.0.1:7939/v1/realtime)",
  },
  images: { type: "json", desc: "Image attachment preprocessing config JSON object" },
  "images.autoResize": { type: "boolean", desc: "Resize large image attachments before upload" },
  "fileEditing.hostFiles": {
    type: "boolean",
    desc: "Edit home files outside workspaces from paired devices",
  },
  terminal: { type: "json", desc: "Folder terminal config JSON object" },
  "terminal.hostShell": {
    type: "boolean",
    desc: "Whether this host has a shell devices can reach; false hides folder terminals in the app, not access (default true; restart)",
  },
  uploadStore: { type: "json", desc: "Upload store config JSON object" },
  "uploadStore.mode": { type: "string", desc: "Upload store mode" },
  "uploadStore.path": { type: "string", desc: "Upload store path" },
  "uploadStore.maxFileBytes": {
    type: "number",
    desc: "Optional cap on one attachment's size (default: free disk space)",
  },
  "uploadStore.maxTurnBytes": {
    type: "number",
    desc: "Optional cap on one turn's attachment bytes (default: none)",
  },
  "uploadStore.unusedTtlMs": { type: "number", desc: "Unused upload TTL" },
  "uploadStore.retainedTtlMs": { type: "number", desc: "Retained upload TTL" },
  "uploadStore.allowedMimeTypes": { type: "json", desc: "Allowed MIME types JSON array" },
};

export function cmdConfig(
  storage: CliConfigCommandStorage,
  action: string | undefined,
  positional: string[],
  flags: Record<string, string>,
): void {
  const mode = action || "show";
  const jsonOutput = flags.json === "true";

  try {
    if (mode === "get") {
      const key = positional[0];
      if (!key) throw new Error("Usage: oppi config get <key>");

      const config = storage.getConfig() as unknown as Record<string, unknown>;
      const value = readConfigPath(config, key);
      if (value === undefined) throw new Error(`Config key is unset: ${key}`);

      const displayValue = redactCredentialValue(value, configPathLeaf(key));
      output(jsonOutput, { key, value: displayValue }, () => {
        writeHumanLine(formatConfigValue(value, key));
      });
      return;
    }

    if (mode === "show") {
      const showDefault = flags.default === "true";
      const config = showDefault ? storage.getDefaultConfig() : storage.getConfig();
      const displayConfig = redactConfigForDisplay(config);

      output(
        jsonOutput,
        { config: displayConfig, source: showDefault ? "default" : "current" },
        () => {
          // displayConfig is already structurally redacted; line-oriented
          // re-redaction would collapse token summaries and nested objects.
          writeHumanLineRaw(`  ${c.bold(showDefault ? "Default config" : "Current config")}`);
          writeHumanLineRaw("");
          const pretty = JSON.stringify(displayConfig, null, 2)
            .split("\n")
            .map((line) => `  ${line}`)
            .join("\n");
          writeHumanLineRaw(pretty);
          writeHumanLineRaw("");
        },
      );
      return;
    }

    if (mode === "validate") {
      const target = flags["config-file"] || storage.getConfigPath();
      const result = storage.validateConfigFile(target);

      output(
        jsonOutput,
        {
          path: target,
          valid: result.valid,
          ...(result.valid ? {} : { code: "config_invalid" }),
          errors: result.errors.map((error) => redactCredentialString(error)),
          warnings: result.warnings,
        },
        () => {
          if (!result.valid) {
            writeHumanLine(c.red(`  ✗ Config validation failed: ${target}`));
            writeHumanLine("");
            for (const err of result.errors) {
              writeHumanLine(c.red(`  - ${redactCredentialString(err)}`));
            }
            writeHumanLine("");
            return;
          }

          writeHumanLine(c.green(`  ✓ Config valid: ${target}`));
          if (result.warnings.length > 0) {
            writeHumanLine("");
            for (const warning of result.warnings) {
              writeHumanLine(c.yellow(`  ! ${warning}`));
            }
          }
          writeHumanLine("");
        },
      );
      // Interactive validation keeps the failure exit code; JSON mode reports
      // validity as structured data with a clean run (ok: true, valid: false).
      if (!result.valid && !jsonOutput) fail(1);
      return;
    }

    if (mode === "set") {
      const key = positional[0];
      const value = positional[1];

      if (!key || value === undefined) {
        if (jsonOutput) {
          throw new Error(
            "Usage: oppi config set <key> <value>. Run without --json for the full supported-key list.",
          );
        }

        writeHumanLine(c.red("  Usage: oppi config set <key> <value>"));
        writeHumanLine("");
        writeHumanLine(c.bold("  Available keys:"));
        writeHumanLine("");
        const config = storage.getConfig() as unknown as Record<string, unknown>;
        for (const [k, meta] of Object.entries(SETTABLE_CONFIG_KEYS)) {
          const current = readConfigPath(config, k);
          writeHumanLine(`    ${c.cyan(k.padEnd(48))} ${c.dim(meta.desc)}`);
          if (current !== undefined) {
            writeHumanLine(
              `    ${"".padEnd(48)} ${c.dim("current:")} ${formatInlineConfigValue(current, k)}`,
            );
          }
        }
        writeHumanLine("");
        writeHumanLine(c.dim("  Dynamic keys are also supported for runtimeEnv.<NAME>."));
        writeHumanLine("");
        fail(1);
        return;
      }

      const meta = metadataForConfigPath(key);
      if (!meta) {
        throw new Error(
          `Unknown config key: ${key}. Run 'oppi config set' with no value to list supported keys.`,
        );
      }

      const coerced = coerceValue(value, meta.type);
      storage.mutateConfig((current) => setConfigPath(current, key, coerced));
      // The user chose TLS for this server; a later start must not replace it
      // with the mode its first run picked for itself.
      if (key === "tls" || key.startsWith("tls.")) {
        forgetAutoChosenTlsMode(storage.getDataDir());
      }
      const displayValue = redactCredentialValue(coerced, configPathLeaf(key));
      const restartHint = configNeedsRestart(key)
        ? "Restart the Oppi server for this change to take effect."
        : undefined;

      output(
        jsonOutput,
        {
          key,
          value: displayValue,
          path: storage.getConfigPath(),
          restartHint,
        },
        () => {
          writeHumanLine(c.green(`  ✓ ${key} = ${formatConfigValue(coerced, key)}`));
          writeHumanLine(c.dim(`    Saved to ${storage.getConfigPath()}`));
          if (restartHint) writeHumanLine(c.dim(`    ${restartHint}`));
          writeHumanLine("");
        },
      );
      return;
    }

    throw new Error("Usage: oppi config [show|get|set|validate]");
  } catch (error: unknown) {
    const message = error instanceof Error ? error.message : String(error);
    const safeMessage = redactCredentialString(message);
    if (jsonOutput) {
      writeJsonEnvelope({
        ok: false,
        error: { message: safeMessage },
      });
      captureHumanCliOutput(() => writeHumanLine(c.red(`  ✗ ${safeMessage}`)));
      fail(1);
      return;
    }
    writeHumanLine(c.red(`  ✗ ${safeMessage}`));
    writeHumanLine("");
    fail(1);
  }
}

function output(jsonOutput: boolean, data: Record<string, unknown>, human: () => void): void {
  if (jsonOutput) {
    writeJsonEnvelope({ ok: true, data });
    captureHumanCliOutput(human);
  } else {
    human();
  }
}

function fail(exitCode: number): void {
  // Under runCli capture this only updates the capture store. Outside capture it
  // sets process.exitCode for the interactive CLI process.
  setCapturedCliExitCode(exitCode);
}

function metadataForConfigPath(path: string): SettableConfigPath | undefined {
  if (SETTABLE_CONFIG_KEYS[path]) return SETTABLE_CONFIG_KEYS[path];
  if (path.startsWith("runtimeEnv.") && path.length > "runtimeEnv.".length) {
    return { type: "string", desc: "Runtime env entry" };
  }
  return undefined;
}

/** Settings the running server reads only while it starts. */
function configNeedsRestart(key: string): boolean {
  return (
    key.startsWith("asr") ||
    key === "tts" ||
    key.startsWith("tts.") ||
    key.startsWith("tls") ||
    key.startsWith("runtimeEnv.") ||
    key === "runtimeEnv" ||
    key === "port" ||
    key === "host" ||
    key === "publicUrl" ||
    key === "proxy" ||
    key.startsWith("proxy.") ||
    key.startsWith("experimental.") ||
    key === "profile" ||
    key === "features" ||
    key.startsWith("features.") ||
    key === "terminal" ||
    key.startsWith("terminal.") ||
    key.startsWith("liveStreams.") ||
    key === "push" ||
    key.startsWith("push.") ||
    key === "providerQuotas" ||
    key.startsWith("providerQuotas.")
  );
}

function coerceValue(raw: string, type: ConfigValueType): unknown {
  switch (type) {
    case "number": {
      const n = Number(raw);
      if (Number.isNaN(n)) throw new Error("Value is not a valid number");
      return n;
    }
    case "boolean": {
      const lower = raw.toLowerCase();
      if (["true", "1", "yes", "on"].includes(lower)) return true;
      if (["false", "0", "no", "off"].includes(lower)) return false;
      throw new Error("Value is not a valid boolean");
    }
    case "string":
      return raw;
    case "json": {
      try {
        return JSON.parse(raw);
      } catch {
        throw new Error("Value is not valid JSON");
      }
    }
  }
}

function splitConfigPath(path: string): string[] {
  return path.split(".").filter((part) => part.length > 0);
}

function readConfigPath(config: Record<string, unknown>, path: string): unknown {
  let cursor: unknown = config;
  for (const part of splitConfigPath(path)) {
    if (!isRecord(cursor) || !(part in cursor)) return undefined;
    cursor = cursor[part];
  }
  return cursor;
}

function cloneConfig(config: ServerConfig): Record<string, unknown> {
  return JSON.parse(JSON.stringify(config)) as Record<string, unknown>;
}

/**
 * Returns only the top-level field the path changes. Untouched fields stay out
 * of the update so the store keeps on-disk values it could not parse, such as
 * an invalid `tls` block.
 */
function setConfigPath(config: ServerConfig, path: string, value: unknown): Partial<ServerConfig> {
  const parts = splitConfigPath(path);
  const topLevel = parts[0];
  if (!topLevel) throw new Error("Config key cannot be empty");

  const next = cloneConfig(config);
  let cursor = next;
  for (const part of parts.slice(0, -1)) {
    const current = cursor[part];
    if (!isRecord(current)) {
      cursor[part] = {};
    }
    cursor = cursor[part] as Record<string, unknown>;
  }
  const lastPart = parts[parts.length - 1];
  if (!lastPart) throw new Error("Config key cannot be empty");
  cursor[lastPart] = value;
  return { [topLevel]: next[topLevel] } as Partial<ServerConfig>;
}

function configPathLeaf(path: string): string {
  return splitConfigPath(path).at(-1) ?? path;
}

function formatConfigValue(value: unknown, path?: string): string {
  const displayValue = redactCredentialValue(value, path ? configPathLeaf(path) : undefined);
  if (typeof displayValue === "object") return JSON.stringify(displayValue, null, 2);
  return String(displayValue);
}

function formatInlineConfigValue(value: unknown, path?: string): string {
  const displayValue = redactCredentialValue(value, path ? configPathLeaf(path) : undefined);
  const text =
    typeof displayValue === "object" ? JSON.stringify(displayValue) : String(displayValue);
  return text.length > 120 ? `${text.slice(0, 117)}...` : text;
}

function redactConfigForDisplay(config: ServerConfig): Record<string, unknown> {
  return redactCredentialValue(cloneConfig(config)) as Record<string, unknown>;
}
