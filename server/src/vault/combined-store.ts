import type {
  AuthOperationOptions,
  Credential,
  CredentialInfo,
  CredentialStore,
} from "@earendil-works/pi-ai";
import { VaultError, VaultUnavailableError } from "./errors.js";
import {
  registerVaultPlaceholder,
  unregisterVaultPlaceholdersForOwner,
  type VaultProxyTarget,
} from "./placeholder-registry.js";
import {
  assertLiteralCredential,
  carriesEnvironment,
  findNonLiteralField,
} from "./placeholders.js";
import type { VaultBrokerClient } from "./client.js";
import type { VaultCredentialSummary } from "./types.js";

export type VaultBrokerPort = Pick<
  VaultBrokerClient,
  "request" | "put" | "delete" | "list" | "ensureFresh" | "status"
>;

export interface VaultCredentialStoreOptions {
  broker: VaultBrokerPort;
  authJson: CredentialStore & { rawCredential(providerId: string): unknown };
  /** Set when the vault marker is present but its installed config cannot be trusted. */
  configError?: string;
  /** Broker proxy target for process-wide placeholder routing. */
  proxyTarget?: VaultProxyTarget;
}

function managedElsewhere(raw: unknown): boolean {
  return typeof raw === "object" && raw !== null && findNonLiteralField(raw) !== undefined;
}

/**
 * True when an extension re-registered a built-in provider id with a custom credential shape
 * that the broker's literal api_key/oauth schema cannot represent. Per spec §3a, those entries
 * stay in auth.json and are reported as not_protected.
 */
function incompatibleExtensionFormat(raw: unknown): boolean {
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return false;
  if (managedElsewhere(raw)) return false;
  const type = (raw as { type?: unknown }).type;
  if (type !== "api_key" && type !== "oauth") return true;
  try {
    assertLiteralCredential(raw as Credential);
    return false;
  } catch {
    return true;
  }
}

/** A credential the vault does not hold: an extension's own shape, or an API key with `env`. */
function staysInAuthJson(raw: unknown): boolean {
  return incompatibleExtensionFormat(raw) || (!managedElsewhere(raw) && carriesEnvironment(raw));
}

/**
 * Combined store for opt-in vault mode. Providers the broker knows go to the broker and hold
 * only placeholders in the server; any other provider stays in auth.json. The broker's list comes
 * from its own pi-ai copy, which may be older than the server's. A known provider's
 * command/template key stays in auth.json and is reported as managed elsewhere (never a literal
 * fallback). Every operation fails closed with "Credential vault unavailable" when the broker
 * is unreachable, because the installed marker says the vault owns credentials.
 */
export class VaultCredentialStore implements CredentialStore {
  private readonly broker: VaultBrokerPort;
  private readonly authJson: CredentialStore & { rawCredential(providerId: string): unknown };
  /** The broker's provider list, asked once; a failed ask is retried on the next call. */
  private knownProvidersPromise: Promise<ReadonlySet<string>> | undefined;
  private readonly configError: string | undefined;
  private readonly proxyTarget: VaultProxyTarget | undefined;
  /** Placeholder capability -> provider id, learned from every credential read returned. */
  private readonly placeholderProviders = new Map<string, string>();
  /** Latest placeholder credential per provider, for the pi mcp child's auth.json. */
  private readonly placeholderCredentials = new Map<string, Credential>();

  constructor(options: VaultCredentialStoreOptions) {
    this.broker = options.broker;
    this.authJson = options.authJson;
    this.configError = options.configError;
    this.proxyTarget = options.proxyTarget;
  }

  private assertConfigured(): void {
    if (this.configError) throw new VaultUnavailableError(this.configError);
  }

  private rememberPlaceholders(providerId: string, credential: Credential | undefined): void {
    if (!credential) return;
    this.placeholderCredentials.set(providerId, structuredClone(credential));
    const values =
      credential.type === "api_key"
        ? credential.key !== undefined
          ? [credential.key]
          : []
        : [credential.access, credential.refresh];
    for (const value of values) {
      if (value.length > 0) {
        this.placeholderProviders.set(value, providerId);
        if (this.proxyTarget) {
          registerVaultPlaceholder(value, {
            target: this.proxyTarget,
            providerId,
            owner: this,
          });
        }
      }
    }
  }

  /** Register all already-known placeholders with a proxy target (used when gateway installs). */
  registerPlaceholdersWithTarget(target: VaultProxyTarget): void {
    for (const [placeholder, providerId] of this.placeholderProviders) {
      registerVaultPlaceholder(placeholder, { target, providerId, owner: this });
    }
  }

  /** Placeholder-only credentials, safe to write into a child agent folder's auth.json. */
  placeholderAuthJson(): Record<string, Credential> {
    return Object.fromEntries(
      [...this.placeholderCredentials.entries()].map(([providerId, credential]) => [
        providerId,
        structuredClone(credential),
      ]),
    );
  }

  /** Provider owning any vault placeholder found in request header values, if any. */
  providerForHeaderValues(values: readonly string[]): string | undefined {
    for (const [placeholder, providerId] of this.placeholderProviders) {
      if (values.some((value) => value.includes(placeholder))) return providerId;
    }
    return undefined;
  }

  placeholderProvider(placeholder: string): string | undefined {
    return this.placeholderProviders.get(placeholder);
  }

  /** Drop placeholder mappings for a provider after logout. */
  private forgetPlaceholders(providerId: string): void {
    for (const [placeholder, owner] of this.placeholderProviders) {
      if (owner === providerId) this.placeholderProviders.delete(placeholder);
    }
    this.placeholderCredentials.delete(providerId);
    unregisterVaultPlaceholdersForOwner(this, providerId);
  }

  private async ensureBroker(): Promise<void> {
    this.assertConfigured();
    try {
      await this.broker.request<{ ok: true }>({ op: "health" });
    } catch (error) {
      this.knownProvidersPromise = undefined;
      if (error instanceof VaultError && error.code !== "unavailable") throw error;
      throw new VaultUnavailableError();
    }
  }

  private knownProviders(options: { fresh?: boolean } = {}): Promise<ReadonlySet<string>> {
    if (options.fresh) {
      this.knownProvidersPromise = undefined;
    }
    this.knownProvidersPromise ??= this.brokerCall(() => this.broker.status()).then(
      (status) => new Set(status.knownProviders),
      (error: unknown) => {
        this.knownProvidersPromise = undefined;
        throw error;
      },
    );
    return this.knownProvidersPromise;
  }

  private async brokerCall<T>(call: () => Promise<T>): Promise<T> {
    this.assertConfigured();
    try {
      return await call();
    } catch (error) {
      this.knownProvidersPromise = undefined;
      if (error instanceof VaultError) {
        if (error.code === "unavailable") throw new VaultUnavailableError(error.message);
        throw error;
      }
      throw new VaultUnavailableError();
    }
  }

  async read(providerId: string, options?: AuthOperationOptions): Promise<Credential | undefined> {
    this.assertConfigured();
    options?.signal?.throwIfAborted();
    if (!(await this.knownProviders()).has(providerId)) {
      await this.ensureBroker();
      return this.authJson.read(providerId, options);
    }
    const credential = await this.brokerCall(() => this.broker.ensureFresh(providerId));
    if (credential) {
      this.rememberPlaceholders(providerId, credential);
      return credential;
    }
    // A command/template key stays usable as managed elsewhere; an extension that re-registered
    // a built-in provider id with an incompatible credential format stays in auth.json.
    const raw = this.authJson.rawCredential(providerId);
    if (managedElsewhere(raw) || staysInAuthJson(raw)) {
      return this.authJson.read(providerId, options);
    }
    return undefined;
  }

  async list(options?: AuthOperationOptions): Promise<readonly CredentialInfo[]> {
    this.assertConfigured();
    options?.signal?.throwIfAborted();
    const brokerEntries = await this.brokerCall(() => this.broker.list());
    const knownProviders = await this.knownProviders();
    const authEntries = await this.authJson.list(options);
    const entries = new Map<string, CredentialInfo>();
    for (const entry of brokerEntries) {
      entries.set(entry.providerId, { providerId: entry.providerId, type: entry.type });
    }
    for (const entry of authEntries) {
      if (entries.has(entry.providerId)) continue;
      if (knownProviders.has(entry.providerId)) {
        const raw = this.authJson.rawCredential(entry.providerId);
        if (!managedElsewhere(raw) && !staysInAuthJson(raw)) continue;
      }
      entries.set(entry.providerId, { providerId: entry.providerId, type: entry.type });
    }
    options?.signal?.throwIfAborted();
    return [...entries.values()].sort((left, right) =>
      left.providerId.localeCompare(right.providerId),
    );
  }

  async modify(
    providerId: string,
    fn: (current: Credential | undefined) => Promise<Credential | undefined>,
    options?: AuthOperationOptions,
  ): Promise<Credential | undefined> {
    this.assertConfigured();
    options?.signal?.throwIfAborted();
    if (!(await this.knownProviders({ fresh: true })).has(providerId)) {
      await this.ensureBroker();
      return this.authJson.modify(providerId, fn, options);
    }
    let current: Credential | undefined;
    let signInAgainError: VaultError | undefined;
    try {
      current = await this.brokerCall(() => this.broker.ensureFresh(providerId));
    } catch (error) {
      if (error instanceof VaultError && error.code === "sign_in_again") {
        // Allow re-login via modify(providerId, async () => newCred) even when the stored OAuth
        // token is revoked/expired and cannot refresh.
        signInAgainError = error;
      } else {
        throw error;
      }
    }
    if (current) this.rememberPlaceholders(providerId, current);
    const next = await fn(current);
    if (next === undefined) {
      if (signInAgainError) throw signInAgainError;
      return current;
    }
    if (staysInAuthJson(next)) {
      // The vault cannot hold this shape; drop any older vault copy so reads find this one.
      if (current || signInAgainError) {
        const delResult = await this.brokerCall(() => this.broker.delete(providerId));
        if (delResult?.pendingApproval) return current;
        this.forgetPlaceholders(providerId);
      }
      return this.authJson.modify(providerId, async () => next, options);
    }
    const putResult = await this.brokerCall(() => this.broker.put(providerId, next));
    if (putResult?.pendingApproval) return current;
    const placeholder = await this.brokerCall(() => this.broker.ensureFresh(providerId));
    if (placeholder) this.rememberPlaceholders(providerId, placeholder);
    return placeholder ?? current;
  }

  async delete(providerId: string, options?: AuthOperationOptions): Promise<void> {
    this.assertConfigured();
    options?.signal?.throwIfAborted();
    if (!(await this.knownProviders({ fresh: true })).has(providerId)) {
      await this.ensureBroker();
      await this.authJson.delete(providerId, options);
      return;
    }
    const delResult = await this.brokerCall(() => this.broker.delete(providerId));
    if (delResult?.pendingApproval) return;
    this.forgetPlaceholders(providerId);
    if (this.authJson.rawCredential(providerId) !== undefined) {
      await this.authJson.delete(providerId, options);
    }
  }

  /** Summaries for the agent directory's auth.json only; broker metadata stays on the broker. */
  async authJsonEntries(): Promise<readonly VaultCredentialSummary[]> {
    const entries = await this.authJson.list();
    return entries.map((entry) => ({ providerId: entry.providerId, type: entry.type }));
  }

  async authJsonStateEntries(): Promise<
    ReadonlyArray<{
      providerId: string;
      type: Credential["type"];
      managedElsewhere: boolean;
      incompatibleFormat: boolean;
      withEnvironment: boolean;
    }>
  > {
    const entries = await this.authJson.list();
    return entries.map((entry) => {
      const raw = this.authJson.rawCredential(entry.providerId);
      return {
        providerId: entry.providerId,
        type: entry.type,
        managedElsewhere: managedElsewhere(raw),
        incompatibleFormat: incompatibleExtensionFormat(raw),
        withEnvironment: !managedElsewhere(raw) && carriesEnvironment(raw),
      };
    });
  }
}
