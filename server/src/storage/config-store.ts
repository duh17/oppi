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
import { dirname, join } from "node:path";
import { createLogger } from "../logger.js";
import type { ServerConfig } from "../types.js";
import { writeFileAtomic } from "./atomic-file.js";
import { extractAutoTitle, hasAutoTitle } from "./auto-title-extension-migration.js";
import {
  createDefaultConfig,
  normalizeConfig,
  type ConfigValidationResult,
} from "./config-validation.js";
import { carryOverLegacyMobileOutputGuide } from "./mobile-output-guide-migration.js";

export const DEFAULT_DATA_DIR = join(homedir(), ".config", "oppi");

const log = createLogger({ base: { component: "config_store" } });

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
