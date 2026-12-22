#!/usr/bin/env node
/**
 * The model lane every model-backed E2E run uses. By default DeepSeek V4.1
 * Flash through OpenCode Go, with the developer's existing Pi credential;
 * `E2E_MODEL=<provider>/<model>` picks another model the developer's Pi agent
 * dir can serve.
 *
 * The isolated E2E Pi agent dir gets only that one provider:
 * - A provider the source `models.json` defines gets its entry copied as
 *   written. An `apiKey` there stays as written too, so a `!command` key is
 *   resolved by the E2E server at request time and never read or copied here.
 * - A provider whose key lives in the source login (a built-in API-key provider
 *   such as OpenCode Go, or a `models.json` entry without an `apiKey`) gets that
 *   one API key in `auth.json`, read through `ModelRuntime`. A provider whose
 *   stored login is OAuth is refused: its access token is no API key, and
 *   copying it would hand the lane the developer's subscription login.
 * The lane links no Pi extension and copies no OAuth login, so nothing in the
 * isolated dir can rotate the developer's own login. enabledModels scopes new
 * sessions to the lane model without starring a Pi default.
 *
 * Anthropic Claude Haiku was the lane before. An Anthropic subscription token
 * sent through Pi's built-in provider bills as extra usage, so that lane needed
 * a Pi login plus a provider extension and failed with "You're out of extra
 * usage" whenever the extension link was missing.
 *
 * Shell callers (`clients/apple/scripts/e2e.sh`) run:
 *   node server/e2e/model-lane.ts write <pi-agent-dir>
 * which prints the model ref on success, then
 *   node server/e2e/model-lane.ts check <pi-agent-dir>
 * which fails unless the lane model answers one request: many UI cases check only that a turn
 * ended, so against a dead model they pass without a reply.
 */

import { randomUUID } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { ModelRuntime } from "@earendil-works/pi-coding-agent";

export const DEFAULT_E2E_MODEL = "opencode-go/deepseek-v4.1-flash";

/** Split a `<provider>/<model>` ref; the model id may itself contain slashes. */
export function parseE2EModel(ref: string): { provider: string; modelId: string } {
  const slash = ref.indexOf("/");
  if (slash <= 0 || slash === ref.length - 1) {
    throw new Error(`[e2e] E2E_MODEL must be <provider>/<model>, got "${ref}"`);
  }
  return { provider: ref.slice(0, slash), modelId: ref.slice(slash + 1) };
}

export const E2E_MODEL = process.env.E2E_MODEL || DEFAULT_E2E_MODEL;

/** The developer's Pi agent dir, which owns the lane provider. */
export function sourcePiAgentDir(env: NodeJS.ProcessEnv = process.env): string {
  return resolve(env.E2E_SOURCE_PI_AGENT_DIR || join(homedir(), ".pi", "agent"));
}

/** The files the isolated agent dir gets for one lane model. */
export interface E2EModelLane {
  model: string;
  /** The provider's source `models.json` entry, copied as written. */
  providerConfig?: Record<string, unknown>;
  /** The provider's API key from the source login. Never logged. */
  apiKey?: string;
}

/** Resolve the lane for `model` from the source Pi agent dir, or throw naming what is missing. */
export async function resolveE2EModelLane(
  sourceDir: string = sourcePiAgentDir(),
  model: string = E2E_MODEL,
): Promise<E2EModelLane> {
  const { provider, modelId } = parseE2EModel(model);
  const modelsPath = join(sourceDir, "models.json");
  const runtime = await ModelRuntime.create({
    authPath: join(sourceDir, "auth.json"),
    modelsPath,
    refreshOnCreate: false,
  });
  if (!runtime.getModel(provider, modelId)) {
    throw new Error(
      `[e2e] Model ${model} not found: neither Pi's built-in providers nor ${modelsPath} define it.`,
    );
  }

  const providerConfig = existsSync(modelsPath)
    ? (
        JSON.parse(readFileSync(modelsPath, "utf8")) as {
          providers?: Record<string, Record<string, unknown>>;
        }
      ).providers?.[provider]
    : undefined;
  if (providerConfig?.apiKey) return { model, providerConfig };

  const stored = (await runtime.listCredentials()).find((entry) => entry.providerId === provider);
  if (stored?.type === "oauth") {
    throw new Error(
      `[e2e] ${provider} is signed in with OAuth; the E2E lane takes only an API key`,
    );
  }
  const apiKey = (await runtime.getAuth(provider))?.auth?.apiKey?.trim();
  if (!apiKey) {
    throw new Error(
      `[e2e] No ${provider} API key in ${join(sourceDir, "auth.json")}. Run \`pi\` and /login to ${provider} (or export its API key), then retry.`,
    );
  }
  return { model, providerConfig, apiKey };
}

/** Write the isolated E2E Pi agent dir for the lane model. */
export async function writeE2EModelLane(
  piAgentDir: string,
  sourceDir: string = sourcePiAgentDir(),
  model: string = E2E_MODEL,
): Promise<E2EModelLane> {
  const lane = await resolveE2EModelLane(sourceDir, model);
  writeE2EModelLaneFiles(piAgentDir, lane);
  return lane;
}

/** Write an already resolved lane into the isolated E2E Pi agent dir. */
export function writeE2EModelLaneFiles(piAgentDir: string, lane: E2EModelLane): void {
  const { model } = lane;
  const { provider } = parseE2EModel(model);
  mkdirSync(piAgentDir, { recursive: true });

  const writePrivate = (name: string, value: unknown) => {
    const path = join(piAgentDir, name);
    writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
    chmodSync(path, 0o600);
  };
  if (lane.providerConfig)
    writePrivate("models.json", { providers: { [provider]: lane.providerConfig } });
  if (lane.apiKey) writePrivate("auth.json", { [provider]: { type: "api_key", key: lane.apiKey } });

  writeFileSync(
    join(piAgentDir, "settings.json"),
    `${JSON.stringify({ enabledModels: [model] }, null, 2)}\n`,
  );
}

/** A cold local model may load for a minute before its first token. */
const CHECK_TIMEOUT_MS = 180_000;

/** Send the lane model one request from the isolated agent dir; throws with the provider's error. */
export async function checkE2EModelLane(
  piAgentDir: string,
  model: string = E2E_MODEL,
): Promise<void> {
  const { provider, modelId } = parseE2EModel(model);
  const runtime = await ModelRuntime.create({
    authPath: join(piAgentDir, "auth.json"),
    modelsPath: join(piAgentDir, "models.json"),
    refreshOnCreate: false,
  });
  const laneModel = runtime.getModel(provider, modelId);
  if (!laneModel) throw new Error(`[e2e] Model ${model} is not in ${piAgentDir}`);
  const reply = await runtime.completeSimple(
    laneModel,
    { messages: [{ role: "user", content: "Reply with OK.", timestamp: Date.now() }] },
    // OpenCode Go refuses a request without a session id.
    { signal: AbortSignal.timeout(CHECK_TIMEOUT_MS), sessionId: randomUUID() },
  );
  if (
    reply.stopReason === "error" ||
    reply.stopReason === "aborted" ||
    reply.content.length === 0
  ) {
    throw new Error(
      `[e2e] error: the E2E model ${model} does not answer: ${reply.errorMessage ?? "empty reply"}`,
    );
  }
}

/** Real path of a path, or the resolved path when it does not exist. */
function realPathOrSelf(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

/**
 * True when this module is the script node was asked to run. Both sides go
 * through realpath: a checkout reached through a symlink (`/tmp` on macOS) has
 * `argv[1]` in the symlinked spelling and `import.meta.url` in the real one, and
 * a lexical compare would skip `main` — silently writing no auth and exiting 0.
 */
export function isEntrypoint(
  argvPath: string | undefined = process.argv[1],
  moduleLocation: string = import.meta.url,
): boolean {
  if (!argvPath) return false;
  const modulePath = moduleLocation.startsWith("file:")
    ? fileURLToPath(moduleLocation)
    : moduleLocation;
  return realPathOrSelf(argvPath) === realPathOrSelf(modulePath);
}

async function main(argv: string[]): Promise<void> {
  const [command, dir] = argv;
  if ((command !== "write" && command !== "check") || !dir) {
    throw new Error("usage: model-lane.ts write|check <pi-agent-dir>");
  }
  if (command === "check") return checkE2EModelLane(resolve(dir));
  await writeE2EModelLane(resolve(dir));
  console.log(E2E_MODEL);
}

if (isEntrypoint()) {
  main(process.argv.slice(2)).catch((err: unknown) => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
