import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { dirname, resolve } from "node:path";
import { getShellConfig, SHELL_COMMAND_ENV_VAR } from "@earendil-works/pi-coding-agent";
import type {
  AuthOperationOptions,
  Credential,
  CredentialInfo,
  CredentialStore,
} from "@earendil-works/pi-ai";
import { properLockfile } from "../pi-lockfile.js";

const AUTH_FILE_WRITE_OPTIONS = { encoding: "utf-8" as const, mode: 0o600 };
const LOCK_OPTIONS = {
  retries: 5,
  stale: 30_000,
  update: 1_000,
  onCompromised: () => undefined,
};
const ENV_VAR_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ENV_VAR_NAME_PREFIX = /^[A-Za-z_][A-Za-z0-9_]*/;
const commandCache = new Map<string, string | undefined>();

type TemplatePart = { type: "literal"; value: string } | { type: "env"; name: string };

function parseConfigTemplate(config: string): TemplatePart[] {
  const parts: TemplatePart[] = [];
  const appendLiteral = (value: string): void => {
    if (!value) return;
    const previous = parts[parts.length - 1];
    if (previous?.type === "literal") previous.value += value;
    else parts.push({ type: "literal", value });
  };
  let index = 0;
  while (index < config.length) {
    const dollar = config.indexOf("$", index);
    if (dollar < 0) {
      appendLiteral(config.slice(index));
      break;
    }
    appendLiteral(config.slice(index, dollar));
    const next = config[dollar + 1];
    if (next === "$" || next === "!") {
      appendLiteral(next);
      index = dollar + 2;
      continue;
    }
    if (next === "{") {
      const end = config.indexOf("}", dollar + 2);
      if (end < 0) {
        appendLiteral("$");
        index = dollar + 1;
        continue;
      }
      const name = config.slice(dollar + 2, end);
      if (ENV_VAR_NAME.test(name)) parts.push({ type: "env", name });
      else appendLiteral(config.slice(dollar, end + 1));
      index = end + 1;
      continue;
    }
    const match = config.slice(dollar + 1).match(ENV_VAR_NAME_PREFIX);
    if (match) {
      parts.push({ type: "env", name: match[0] });
      index = dollar + 1 + match[0].length;
      continue;
    }
    appendLiteral("$");
    index = dollar + 1;
  }
  return parts;
}

function executeCommand(commandConfig: string): string | undefined {
  if (commandCache.has(commandConfig)) return commandCache.get(commandConfig);
  let value: string | undefined;
  try {
    const { shell, args, commandTransport } = getShellConfig();
    const transport = commandTransport ?? "argv";
    const fromStdin = transport === "stdin";
    const result = spawnSync(shell, transport === "argv" ? [...args, commandConfig] : args, {
      encoding: "utf-8",
      env:
        transport === "env"
          ? { ...process.env, [SHELL_COMMAND_ENV_VAR]: commandConfig }
          : undefined,
      input: fromStdin ? commandConfig : undefined,
      timeout: 10_000,
      stdio: [fromStdin ? "pipe" : "ignore", "pipe", "ignore"],
      shell: false,
      windowsHide: true,
    });
    if (!result.error && result.status === 0) {
      const output = (result.stdout ?? "").trim();
      value = output || undefined;
    }
  } catch {
    value = undefined;
  }
  commandCache.set(commandConfig, value);
  return value;
}

function resolveConfigValue(config: string, env?: Record<string, string>): string | undefined {
  if (config.startsWith("!")) return executeCommand(config.slice(1));
  let resolved = "";
  for (const part of parseConfigTemplate(config)) {
    if (part.type === "literal") {
      resolved += part.value;
      continue;
    }
    const value = env?.[part.name] || process.env[part.name];
    if (value === undefined) return undefined;
    resolved += value;
  }
  return resolved;
}

function parseAuthContent(content: string): Record<string, Credential> {
  const stripped = content.charCodeAt(0) === 0xfeff ? content.slice(1) : content;
  if (!stripped.trim()) return {};
  const parsed: unknown = JSON.parse(stripped);
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error("Invalid auth.json: expected an object");
  }
  return parsed as Record<string, Credential>;
}

function atomicWriteAuthJson(authPath: string, data: Record<string, Credential>): void {
  const temp = `${authPath}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(data, null, 2)}\n`, AUTH_FILE_WRITE_OPTIONS);
  try {
    chmodSync(temp, 0o600);
  } catch {
    /* keep existing mode */
  }
  renameSync(temp, authPath);
}

/**
 * CredentialStore over auth.json for providers the vault broker does not manage (extension
 * providers, and command/template keys left in auth.json as managed elsewhere). Mirrors
 * pi-coding-agent's AuthStorage behavior without reaching into its unexported modules.
 */
export class AuthJsonCredentialStore implements CredentialStore {
  readonly authPath: string;

  constructor(authPath: string) {
    this.authPath = resolve(authPath);
  }

  private ensureFile(): string {
    const dir = dirname(this.authPath);
    if (!existsSync(dir)) mkdirSync(dir, { recursive: true, mode: 0o700 });
    if (!existsSync(this.authPath)) {
      writeFileSync(this.authPath, "{}\n", AUTH_FILE_WRITE_OPTIONS);
    }
    return realpathSync(this.authPath);
  }

  private readFile(): Record<string, Credential> {
    if (!existsSync(this.authPath)) return {};
    return parseAuthContent(readFileSync(this.authPath, "utf8"));
  }

  rawCredential(providerId: string): unknown {
    return this.readFile()[providerId];
  }

  async read(providerId: string, options?: AuthOperationOptions): Promise<Credential | undefined> {
    options?.signal?.throwIfAborted();
    const credential = this.readFile()[providerId];
    options?.signal?.throwIfAborted();
    if (!credential || typeof credential !== "object") return undefined;
    if (credential.type !== "api_key") return structuredClone(credential);
    if (typeof credential.key !== "string") return structuredClone(credential);
    const key = resolveConfigValue(credential.key, credential.env);
    return { ...structuredClone(credential), key };
  }

  async list(options?: AuthOperationOptions): Promise<readonly CredentialInfo[]> {
    options?.signal?.throwIfAborted();
    const entries = Object.entries(this.readFile()).flatMap(([providerId, credential]) =>
      credential && typeof credential === "object" && typeof credential.type === "string"
        ? [{ providerId, type: credential.type }]
        : [],
    );
    options?.signal?.throwIfAborted();
    return entries.sort((left, right) => left.providerId.localeCompare(right.providerId));
  }

  async modify(
    providerId: string,
    fn: (current: Credential | undefined) => Promise<Credential | undefined>,
    options?: AuthOperationOptions,
  ): Promise<Credential | undefined> {
    options?.signal?.throwIfAborted();
    const authPath = this.ensureFile();
    const release = await properLockfile.lock(authPath, LOCK_OPTIONS);
    try {
      options?.signal?.throwIfAborted();
      const currentData = parseAuthContent(
        existsSync(authPath) ? readFileSync(authPath, "utf8") : "{}",
      );
      const current = currentData[providerId];
      const next = await fn(current ? structuredClone(current) : undefined);
      if (next === undefined) return current;
      options?.signal?.throwIfAborted();
      const updated = { ...currentData, [providerId]: next };
      atomicWriteAuthJson(authPath, updated);
      if (
        current?.type === "api_key" &&
        typeof current.key === "string" &&
        current.key.startsWith("!")
      ) {
        commandCache.delete(current.key.slice(1));
      }
      if (next.type === "api_key" && typeof next.key === "string" && next.key.startsWith("!")) {
        commandCache.delete(next.key.slice(1));
      }
      return next;
    } finally {
      await release().catch(() => undefined);
    }
  }

  async delete(providerId: string, options?: AuthOperationOptions): Promise<void> {
    options?.signal?.throwIfAborted();
    if (!existsSync(this.authPath)) return;
    const authPath = this.ensureFile();
    const release = await properLockfile.lock(authPath, LOCK_OPTIONS);
    try {
      options?.signal?.throwIfAborted();
      const currentData = parseAuthContent(readFileSync(authPath, "utf8"));
      if (!(providerId in currentData)) return;
      const previous = currentData[providerId];
      delete currentData[providerId];
      atomicWriteAuthJson(authPath, currentData);
      if (
        previous?.type === "api_key" &&
        typeof previous.key === "string" &&
        previous.key.startsWith("!")
      ) {
        commandCache.delete(previous.key.slice(1));
      }
    } finally {
      await release().catch(() => undefined);
    }
  }
}
