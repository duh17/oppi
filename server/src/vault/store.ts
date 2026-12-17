import { execFileSync } from "node:child_process";
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import {
  closeSync,
  existsSync,
  fsyncSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  writeSync,
  chmodSync,
} from "node:fs";
import { join } from "node:path";
import type { Credential } from "@earendil-works/pi-ai";
import { isLoopbackHostname } from "../request-trust.js";
import { VaultError } from "./errors.js";
import {
  assertLiteralCredential,
  carriesEnvironment,
  makePlaceholderRecord,
  placeholderCredential,
  secretFieldValues,
  type PlaceholderRecord,
} from "./placeholders.js";
import type { VaultPaths } from "./paths.js";
import { defaultOAuthRefresh } from "./refresh.js";
import { validateRouteOrigin } from "./routes.js";
import type { VaultCredentialSummary, VaultMigrationState, VaultRoute } from "./types.js";

interface StoreRecord {
  credential: Credential;
  placeholder: string;
  refreshPlaceholder?: string;
  updatedAt: number;
  /**
   * Migration journal: hash of the auth.json entry the migration put here. A later put drops it;
   * a refresh keeps it, since the auth.json copy is still the one this record came from.
   */
  migratedSourceHash?: string;
}

interface EncryptedRecord {
  iv: string;
  tag: string;
  data: string;
}

interface EncryptedFile {
  version: 1;
  records: Record<string, EncryptedRecord>;
  /** Set once the auth.json migration finished for `migratedKnownProviders`. */
  migrationCompletedAt?: number;
  /** Sorted known-provider ids the broker had when migration completed. */
  migratedKnownProviders?: string[];
}

export interface VaultStoreOptions {
  now?: () => number;
  oauthRefresh?: (providerId: string, credential: Credential) => Promise<Credential>;
  onNotice?: (notice: { type: "put" | "delete"; providerId: string }) => void;
}

function atomicWriteFile(path: string, content: Buffer | string, mode: number): void {
  const temp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  const fd = openSync(temp, "w", mode);
  try {
    writeSync(fd, typeof content === "string" ? Buffer.from(content, "utf8") : content);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
  renameSync(temp, path);
  try {
    chmodSync(path, mode);
  } catch {
    /* keep existing permissions when chmod is not permitted */
  }
  try {
    const dirFd = openSync(join(path, ".."), "r");
    try {
      fsyncSync(dirFd);
    } finally {
      closeSync(dirFd);
    }
  } catch {
    /* directory fsync is best effort on macOS */
  }
}

function loadOrCreateKey(path: string, mode: VaultPaths["mode"]): Buffer {
  if (existsSync(path)) {
    const key = readFileSync(path);
    if (key.length !== 32) throw new Error("Vault key has the wrong length");
    return key;
  }
  mkdirSync(join(path, ".."), { recursive: true, mode: 0o700 });
  const key = randomBytes(32);
  atomicWriteFile(path, key, 0o600);
  if (mode === "production" && process.platform === "darwin" && existsSync("/usr/bin/tmutil")) {
    try {
      execFileSync("/usr/bin/tmutil", ["addexclusion", path], {
        stdio: "ignore",
        timeout: 5_000,
      });
    } catch {
      /* best-effort Time Machine exclusion */
    }
  }
  return key;
}

function decodeKey(path: string): Buffer {
  const key = readFileSync(path);
  if (key.length !== 32) throw new Error("Vault key has the wrong length");
  return key;
}

function encryptRecord(key: Buffer, providerId: string, record: StoreRecord): EncryptedRecord {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(Buffer.from(providerId, "utf8"));
  const data = Buffer.concat([cipher.update(JSON.stringify(record), "utf8"), cipher.final()]);
  return {
    iv: iv.toString("base64"),
    tag: cipher.getAuthTag().toString("base64"),
    data: data.toString("base64"),
  };
}

function decryptRecord(key: Buffer, providerId: string, record: EncryptedRecord): StoreRecord {
  const decipher = createDecipheriv("aes-256-gcm", key, Buffer.from(record.iv, "base64"));
  decipher.setAAD(Buffer.from(providerId, "utf8"));
  decipher.setAuthTag(Buffer.from(record.tag, "base64"));
  const plain = Buffer.concat([
    decipher.update(Buffer.from(record.data, "base64")),
    decipher.final(),
  ]);
  return JSON.parse(plain.toString("utf8")) as StoreRecord;
}

/** Read the encrypted store key and records directly (admin opt-out restore; never a socket call). */
export function readVaultStoreCredentials(paths: VaultPaths): Map<string, Credential> {
  const credentials = new Map<string, Credential>();
  if (!existsSync(paths.storePath) || !existsSync(paths.keyPath)) return credentials;
  const key = decodeKey(paths.keyPath);
  const file = JSON.parse(readFileSync(paths.storePath, "utf8")) as EncryptedFile;
  for (const [providerId, encrypted] of Object.entries(file.records ?? {})) {
    credentials.set(providerId, decryptRecord(key, providerId, encrypted).credential);
  }
  return credentials;
}

export class VaultStore {
  private readonly records = new Map<string, StoreRecord>();
  private readonly allPlaceholders = new Set<string>();
  private readonly refreshInFlight = new Map<string, Promise<void>>();
  private key: Buffer | undefined;
  private loaded = false;
  private migrationCompletedAt: number | undefined;
  private migratedKnownProviders: string[] = [];
  private writeChain: Promise<void> = Promise.resolve();
  private readonly now: () => number;
  private readonly oauthRefresh: (
    providerId: string,
    credential: Credential,
  ) => Promise<Credential>;
  private readonly onNotice: VaultStoreOptions["onNotice"];

  constructor(
    private readonly paths: VaultPaths,
    private readonly options: VaultStoreOptions = {},
  ) {
    this.now = options.now ?? Date.now;
    this.oauthRefresh = options.oauthRefresh ?? defaultOAuthRefresh;
    this.onNotice = options.onNotice;
  }

  async load(): Promise<void> {
    if (this.loaded) return;
    mkdirSync(this.paths.storeDir, { recursive: true, mode: 0o700 });
    try {
      chmodSync(this.paths.storeDir, 0o700);
    } catch {
      /* test directories can share a temp folder */
    }
    this.key = loadOrCreateKey(this.paths.keyPath, this.paths.mode);
    if (existsSync(this.paths.storePath)) {
      const file = JSON.parse(readFileSync(this.paths.storePath, "utf8")) as EncryptedFile;
      if (file.version !== 1) throw new Error("Unsupported vault store version");
      this.migrationCompletedAt = file.migrationCompletedAt;
      this.migratedKnownProviders = Array.isArray(file.migratedKnownProviders)
        ? [...new Set(file.migratedKnownProviders)].sort()
        : [];
      for (const [providerId, encrypted] of Object.entries(file.records ?? {})) {
        const record = decryptRecord(this.key, providerId, encrypted);
        this.records.set(providerId, record);
        this.allPlaceholders.add(record.placeholder);
        if (record.refreshPlaceholder) this.allPlaceholders.add(record.refreshPlaceholder);
      }
    }
    this.loaded = true;
  }

  private ensureLoaded(): void {
    if (!this.loaded || !this.key) throw new Error("Vault store is not loaded");
  }

  private async persistSnapshot(
    snapshot: ReadonlyMap<string, StoreRecord>,
    migrationCompletedAt = this.migrationCompletedAt,
    migratedKnownProviders = this.migratedKnownProviders,
  ): Promise<void> {
    this.ensureLoaded();
    const key = this.key;
    if (!key) throw new Error("Vault store is not loaded");
    const file: EncryptedFile = {
      version: 1,
      records: {},
      ...(migrationCompletedAt !== undefined ? { migrationCompletedAt } : {}),
      ...(migratedKnownProviders.length > 0 ? { migratedKnownProviders } : {}),
    };
    for (const [providerId, record] of snapshot) {
      file.records[providerId] = encryptRecord(key, providerId, record);
    }
    const path = this.paths.storePath;
    const payload = `${JSON.stringify(file)}\n`;
    const nextWrite = this.writeChain.then(() => {
      atomicWriteFile(path, payload, 0o600);
    });
    // Keep the chain alive even if one write fails so subsequent writes aren't wedged.
    this.writeChain = nextWrite.catch(() => undefined);
    await nextWrite;
  }

  /** The migration's completion flag, completed known-provider list, and journal. */
  migrationState(): VaultMigrationState {
    this.ensureLoaded();
    const journal: Record<string, string> = {};
    for (const [providerId, record] of this.records) {
      if (record.migratedSourceHash) journal[providerId] = record.migratedSourceHash;
    }
    return {
      completed: this.migrationCompletedAt !== undefined,
      completedProviders: [...this.migratedKnownProviders],
      journal,
    };
  }

  /** Mark the migration done for `knownProviders` and drop its journal. */
  async completeMigration(knownProviders: readonly string[] = []): Promise<void> {
    this.ensureLoaded();
    const nextProviders = [...new Set([...this.migratedKnownProviders, ...knownProviders])].sort();
    const hasJournal = [...this.records.values()].some(
      (record) => record.migratedSourceHash !== undefined,
    );
    const sameProviders =
      nextProviders.length === this.migratedKnownProviders.length &&
      nextProviders.every((id, index) => id === this.migratedKnownProviders[index]);
    if (this.migrationCompletedAt !== undefined && sameProviders && !hasJournal) return;
    const completedAt = this.migrationCompletedAt ?? this.now();
    const nextRecords = new Map<string, StoreRecord>();
    for (const [providerId, { migratedSourceHash: _hash, ...record }] of this.records) {
      nextRecords.set(providerId, record);
    }
    await this.persistSnapshot(nextRecords, completedAt, nextProviders);
    this.migrationCompletedAt = completedAt;
    this.migratedKnownProviders = nextProviders;
    for (const [providerId, record] of nextRecords) this.records.set(providerId, record);
  }

  async put(
    providerId: string,
    credential: Credential,
    options: { migratedSourceHash?: string } = {},
  ): Promise<void> {
    this.ensureLoaded();
    if (typeof providerId !== "string" || !/^[a-z0-9][a-z0-9._-]{0,79}$/i.test(providerId)) {
      throw new VaultError("bad_request", "Invalid provider id");
    }
    try {
      assertLiteralCredential(credential);
    } catch (error) {
      throw new VaultError(
        "refused",
        error instanceof Error ? error.message : "Credential is not a literal value",
      );
    }
    if (carriesEnvironment(credential)) {
      throw new VaultError(
        "refused",
        "API keys with environment settings stay in auth.json: placeholders cannot carry them",
      );
    }
    for (const value of secretFieldValues(credential)) {
      if (this.allPlaceholders.has(value)) {
        throw new VaultError("refused", "Refusing to store a placeholder as a credential");
      }
    }
    const existing = this.records.get(providerId);
    const existingPlaceholders: PlaceholderRecord | undefined = existing
      ? {
          placeholder: existing.placeholder,
          ...(existing.refreshPlaceholder
            ? { refreshPlaceholder: existing.refreshPlaceholder }
            : {}),
        }
      : undefined;
    const placeholders = makePlaceholderRecord(
      credential,
      existingPlaceholders,
      existing?.credential,
    );
    if (
      existingPlaceholders?.placeholder !== placeholders.placeholder &&
      placeholders.placeholder.length > 0 &&
      this.allPlaceholders.has(placeholders.placeholder)
    ) {
      let fresh = makePlaceholderRecord({ ...credential }, undefined).placeholder;
      while (this.allPlaceholders.has(fresh)) {
        fresh = makePlaceholderRecord({ ...credential }, undefined).placeholder;
      }
      placeholders.placeholder = fresh;
    }
    if (
      placeholders.refreshPlaceholder &&
      existingPlaceholders?.refreshPlaceholder !== placeholders.refreshPlaceholder &&
      this.allPlaceholders.has(placeholders.refreshPlaceholder)
    ) {
      let fresh = makePlaceholderRecord({ ...credential }, undefined).placeholder;
      while (this.allPlaceholders.has(fresh) || fresh === placeholders.placeholder) {
        fresh = makePlaceholderRecord({ ...credential }, undefined).placeholder;
      }
      placeholders.refreshPlaceholder = fresh;
    }
    const nextRecord: StoreRecord = {
      credential: structuredClone(credential),
      placeholder: placeholders.placeholder,
      ...(placeholders.refreshPlaceholder
        ? { refreshPlaceholder: placeholders.refreshPlaceholder }
        : {}),
      updatedAt: this.now(),
      ...(options.migratedSourceHash ? { migratedSourceHash: options.migratedSourceHash } : {}),
    };
    const nextRecords = new Map(this.records);
    nextRecords.set(providerId, nextRecord);
    await this.persistSnapshot(nextRecords);
    if (placeholders.placeholder.length > 0) this.allPlaceholders.add(placeholders.placeholder);
    if (placeholders.refreshPlaceholder) this.allPlaceholders.add(placeholders.refreshPlaceholder);
    this.records.set(providerId, nextRecord);
    this.onNotice?.({ type: "put", providerId });
  }

  async delete(providerId: string): Promise<void> {
    this.ensureLoaded();
    if (!this.records.has(providerId)) return;
    const nextRecords = new Map(this.records);
    nextRecords.delete(providerId);
    await this.persistSnapshot(nextRecords);
    this.records.delete(providerId);
    this.onNotice?.({ type: "delete", providerId });
  }

  list(): VaultCredentialSummary[] {
    this.ensureLoaded();
    return [...this.records.entries()]
      .sort(([left], [right]) => left.localeCompare(right))
      .map(([providerId, record]) => ({
        providerId,
        type: record.credential.type,
        ...(record.credential.type === "oauth" ? { expiresAt: record.credential.expires } : {}),
      }));
  }

  has(providerId: string): boolean {
    this.ensureLoaded();
    return this.records.has(providerId);
  }

  /** Real credential, broker-internal only: never returned over a socket. */
  realCredential(providerId: string): Credential | undefined {
    this.ensureLoaded();
    const record = this.records.get(providerId);
    return record ? structuredClone(record.credential) : undefined;
  }

  /** Every active request capability placeholder; never serialized to a socket. */
  activePlaceholders(): Array<{ providerId: string; placeholder: string }> {
    this.ensureLoaded();
    return [...this.records.entries()]
      .filter(([, record]) => record.placeholder.length > 0)
      .map(([providerId, record]) => ({
        providerId,
        placeholder: record.placeholder,
      }));
  }

  realSecretForPlaceholder(
    placeholder: string,
  ): { providerId: string; secret: string } | undefined {
    this.ensureLoaded();
    for (const [providerId, record] of this.records) {
      if (record.placeholder === placeholder) {
        const secret = secretFieldValues(record.credential)[0];
        if (secret === undefined) return undefined;
        return { providerId, secret };
      }
    }
    return undefined;
  }

  private needsRefresh(credential: Credential, minValidityMs: number): boolean {
    if (credential.type !== "oauth") return false;
    if (credential.refresh.length === 0) return false;
    const minimum = Math.max(5 * 60_000, minValidityMs);
    return this.now() + minimum >= credential.expires;
  }

  async ensureFresh(providerId: string, minValidityMs = 0): Promise<Credential | undefined> {
    this.ensureLoaded();
    let pending = this.refreshInFlight.get(providerId);
    while (pending) {
      await pending;
      pending = this.refreshInFlight.get(providerId);
    }
    const record = this.records.get(providerId);
    if (!record) return undefined;
    if (this.needsRefresh(record.credential, minValidityMs)) {
      const refreshTask = (async () => {
        const current = this.records.get(providerId);
        if (!current || !this.needsRefresh(current.credential, minValidityMs)) return;
        const refreshed = await this.oauthRefresh(providerId, structuredClone(current.credential));
        assertLiteralCredential(refreshed);
        for (const value of secretFieldValues(refreshed)) {
          if (this.allPlaceholders.has(value)) {
            throw new VaultError("refused", "Refusing to store a placeholder as a credential");
          }
        }
        const nextRecord: StoreRecord = {
          ...current,
          credential: structuredClone(refreshed),
          updatedAt: this.now(),
        };
        const nextRecords = new Map(this.records);
        nextRecords.set(providerId, nextRecord);
        await this.persistSnapshot(nextRecords);
        this.records.set(providerId, nextRecord);
      })();
      this.refreshInFlight.set(providerId, refreshTask);
      try {
        await refreshTask;
      } finally {
        if (this.refreshInFlight.get(providerId) === refreshTask) {
          this.refreshInFlight.delete(providerId);
        }
      }
    }
    const latest = this.records.get(providerId);
    if (!latest) return undefined;
    return placeholderCredential(latest.credential, {
      placeholder: latest.placeholder,
      ...(latest.refreshPlaceholder ? { refreshPlaceholder: latest.refreshPlaceholder } : {}),
    });
  }

  /** GitHub Copilot's enterprise/business endpoint comes from the token itself, never a file. */
  derivedCopilotRoutes(): VaultRoute[] {
    this.ensureLoaded();
    const routes = new Map<string, VaultRoute>();
    const record = this.records.get("github-copilot");
    if (!record || record.credential.type !== "oauth") return [];
    const match = /proxy-ep=([^;]+)/.exec(record.credential.access);
    const rawHost = match?.[1];
    if (!rawHost) return [];
    const host = rawHost
      .trim()
      .replace(/^proxy\./, "api.")
      .toLowerCase();
    if (
      isLoopbackHostname(host) ||
      host.endsWith(".localhost") ||
      host.endsWith(".local") ||
      host.endsWith(".internal")
    ) {
      return [];
    }
    let origin: string;
    try {
      origin = validateRouteOrigin(`https://${host}`);
    } catch {
      return [];
    }
    for (const [pathPrefix, methods] of [
      ["/chat/completions", ["POST"]],
      ["/responses", ["POST"]],
      ["/v1/messages", ["POST"]],
      ["/models", ["GET", "POST"]],
      ["/v1/decisions", ["POST"]],
      ["/v1/systemone", ["POST"]],
    ] as const) {
      const route: VaultRoute = {
        providerId: "github-copilot",
        origin,
        pathPrefix,
        methods: [...methods],
        reason: "GitHub Copilot endpoint derived from the token's proxy-ep",
        channel: "copilot-token",
        credentialHeaders: ["authorization"],
      };
      routes.set(`${origin}|${pathPrefix}|${methods.join(",")}`, route);
    }
    return [...routes.values()];
  }
}
