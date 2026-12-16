/**
 * Extension provider discovery for the server-wide model catalog.
 *
 * Custom provider extensions (e.g. pi-provider-kiro, @raquezha/antigravity)
 * register models via `pi.registerProvider()` while their module loads. The
 * server-wide ModelRegistry that feeds `GET /models` is built only from
 * auth.json/models.json, so those models never reach the client picker even
 * though per-session runtimes (which load extensions) can use them.
 *
 * This module closes that gap by loading the user's global/pi-enabled
 * extensions with pi's own resource loader, harvesting the providers they
 * register, and applying them to a ModelRuntime — mirroring pi's
 * `createAgentSessionServices` registration flow. Project-local extensions are
 * excluded (project trust is forced off) so discovery only runs user/global
 * extensions, matching the "global scope" decision in the issue #19 design.
 */

import { existsSync, mkdtempSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  createEventBus,
  DefaultPackageManager,
  SettingsManager,
  discoverAndLoadExtensions,
  type EventBus,
  type LoadExtensionsResult,
  type ModelRuntime,
} from "@earendil-works/pi-coding-agent";

import { createLogger } from "./logger.js";
import {
  declareProviderPromptReporter,
  dropProviderPromptSource,
  EXTENSION_PROVIDER_PROMPT_CHANNEL,
  parseProviderPromptReporter,
  providerPromptSource,
  type ProviderPromptSource,
} from "./prompt-sections.js";
import { defaultProviderQuotaAdapters } from "./provider-quota/adapters/registry.js";
import {
  EXTENSION_PROVIDER_QUOTA_CHANNEL,
  extensionQuotaAdapter,
  parseExtensionQuotaSource,
  type ExtensionQuotaSource,
} from "./provider-quota/extension.js";
import type { ProviderQuotaAdapter } from "./provider-quota/types.js";

const log = createLogger({ base: { component: "extension_model_discovery" } });

export interface ExtensionProviderDiagnostic {
  extensionPath: string;
  message: string;
}

export interface AppliedProviderRegistrations {
  /** Provider ids successfully registered (extension name or native provider id). */
  registeredProviderIds: string[];
  /** Per-extension registration failures; one bad extension never blocks the rest. */
  diagnostics: ExtensionProviderDiagnostic[];
}

/**
 * The subset of ModelRuntime needed to apply registrations. Kept narrow so the
 * helper is unit-testable with a fake target.
 */
export type ProviderRegistrationTarget = Pick<
  ModelRuntime,
  "registerProvider" | "registerNativeProvider"
>;

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/**
 * Apply provider registrations queued during extension loading to a model
 * runtime, then clear the queues so a later runner bind does not re-apply them.
 *
 * This is the same shape as pi's `createAgentSessionServices` and the extension
 * runner's `bindCore` flush: each registration is isolated in try/catch so a
 * single broken extension only loses its own provider.
 */
export function applyPendingProviderRegistrations(
  target: ProviderRegistrationTarget,
  extensionsResult: LoadExtensionsResult,
): AppliedProviderRegistrations {
  const registeredProviderIds: string[] = [];
  const diagnostics: ExtensionProviderDiagnostic[] = [];
  const runtime = extensionsResult.runtime;

  for (const { name, config, extensionPath } of runtime.pendingProviderRegistrations) {
    try {
      target.registerProvider(name, config);
      registeredProviderIds.push(name);
    } catch (error) {
      diagnostics.push({ extensionPath, message: errorMessage(error) });
    }
  }
  runtime.pendingProviderRegistrations = [];

  for (const { provider, extensionPath } of runtime.pendingNativeProviderRegistrations) {
    try {
      target.registerNativeProvider(provider);
      registeredProviderIds.push(provider.id);
    } catch (error) {
      diagnostics.push({ extensionPath, message: errorMessage(error) });
    }
  }
  runtime.pendingNativeProviderRegistrations = [];

  return { registeredProviderIds, diagnostics };
}

export interface ExtensionProviderDiscoveryOptions {
  /** cwd used for pi settings resolution (typically the server process cwd). */
  cwd: string;
  /** pi agent dir (e.g. ~/.pi/agent) holding global extensions and packages. */
  agentDir: string;
  /** Called after a reload changed (or failed to rebuild) the registered providers. */
  onProvidersChanged?: () => void;
}

function fileStamp(path: string): string {
  try {
    const stat = statSync(path);
    return `${stat.mtimeMs}:${stat.size}`;
  } catch {
    return "missing";
  }
}

/** Stamp a directory listing. depth=1 covers `extensions/foo/index.ts`. */
function directoryStamp(dir: string, depth: number): string {
  try {
    return readdirSync(dir)
      .filter((name) => !name.startsWith("."))
      .sort()
      .map((name) => {
        const path = join(dir, name);
        if (depth > 0) {
          try {
            if (statSync(path).isDirectory()) {
              return `${name}:{${directoryStamp(path, depth - 1)}}`;
            }
          } catch {
            // Fall through to the file stamp.
          }
        }
        return `${name}:${fileStamp(path)}`;
      })
      .join(",");
  } catch {
    return existsSync(dir) ? "unreadable" : "missing";
  }
}

/**
 * Cheap source stamp for global provider discovery. Covers settings enablement,
 * top-level and one-nested-level files under `extensions/`, and npm/git package
 * metadata. Deeper package trees are picked up when settings.json changes.
 */
export function extensionDiscoveryFingerprint(agentDir: string): string {
  const settings = fileStamp(join(agentDir, "settings.json"));
  const extensions = directoryStamp(join(agentDir, "extensions"), 1);
  const npmPkg = fileStamp(join(agentDir, "npm", "package.json"));
  const npmLock = fileStamp(join(agentDir, "npm", "package-lock.json"));
  const git = directoryStamp(join(agentDir, "git"), 1);
  return `settings=${settings};extensions=${extensions};npm=${npmPkg},${npmLock};git=${git}`;
}

export interface ExtensionProviderSyncOptions {
  /** Reload even when the source fingerprint is unchanged. */
  force?: boolean;
}

export interface ExtensionProviderSyncResult extends AppliedProviderRegistrations {
  skipped: boolean;
  unregisteredProviderIds: string[];
}

export type ExtensionProviderCatalogRuntime = ProviderRegistrationTarget &
  Pick<ModelRuntime, "refresh" | "unregisterProvider">;

interface CatalogQuotaSource {
  source: ExtensionQuotaSource;
  quotaOnly: boolean;
}

/**
 * Server-wide provider catalog. Reconciles global/user extension providers onto
 * one ModelRuntime: register current ids, unregister ids this catalog applied
 * that are no longer declared. Project-local extensions stay excluded.
 */
export class ExtensionProviderCatalog {
  private lastFingerprint?: string;
  private readonly registeredIds = new Set<string>();
  private quotaSources: CatalogQuotaSource[] = [];
  private quotaGeneration = new AbortController();
  private queue: Promise<void> = Promise.resolve();
  /** Created by the first discovery, removed by dispose(). */
  private discoveryRoot?: string;
  /** This catalog's prompt declarations: a sync replaces them, dispose() forgets them. */
  private readonly promptSource: ProviderPromptSource = providerPromptSource();
  private disposed = false;

  constructor(
    private readonly modelRuntime: ExtensionProviderCatalogRuntime,
    private readonly options: ExtensionProviderDiscoveryOptions,
  ) {}

  getQuotaAdapters(
    modelRuntime: Pick<ModelRuntime, "getAuth" | "hasConfiguredAuth" | "getProvider">,
  ): ProviderQuotaAdapter[] {
    return this.quotaSources
      .filter(({ source, quotaOnly }) => !quotaOnly || modelRuntime.getProvider(source.providerId))
      .map(({ source, quotaOnly }) =>
        extensionQuotaAdapter(source, modelRuntime, this.quotaGeneration.signal, { quotaOnly }),
      );
  }

  getRegisteredProviderIds(): readonly string[] {
    return [...this.registeredIds];
  }

  async sync(options: ExtensionProviderSyncOptions = {}): Promise<ExtensionProviderSyncResult> {
    const run = this.queue.then(() => this.syncExclusive(options));
    this.queue = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  /**
   * Stop reconciling and remove the discovery root. Waits for a sync already in flight, so
   * the root is not deleted under it; later syncs change nothing. Never rejects.
   */
  async dispose(): Promise<void> {
    this.disposed = true;
    await this.queue;
    this.quotaGeneration.abort();
    this.quotaSources = [];
    dropProviderPromptSource(this.promptSource);
    const root = this.discoveryRoot;
    this.discoveryRoot = undefined;
    if (!root) return;
    try {
      rmSync(root, { recursive: true, force: true });
    } catch (error) {
      log.warn("extension_model_discovery.root_cleanup_failed", { error: errorMessage(error) });
    }
  }

  private async syncExclusive(
    options: ExtensionProviderSyncOptions,
  ): Promise<ExtensionProviderSyncResult> {
    if (this.disposed) {
      return {
        registeredProviderIds: [...this.registeredIds],
        diagnostics: [],
        skipped: true,
        unregisteredProviderIds: [],
      };
    }
    let fingerprint: string;
    try {
      fingerprint = extensionDiscoveryFingerprint(this.options.agentDir);
    } catch (error) {
      const message = errorMessage(error);
      log.warn("extension_model_discovery.fingerprint_failed", { error: message });
      return {
        registeredProviderIds: [...this.registeredIds],
        diagnostics: [{ extensionPath: this.options.agentDir, message }],
        skipped: false,
        unregisteredProviderIds: [],
      };
    }
    if (!options.force && this.lastFingerprint === fingerprint) {
      return {
        registeredProviderIds: [...this.registeredIds],
        diagnostics: [],
        skipped: true,
        unregisteredProviderIds: [],
      };
    }

    // A reload must stop callbacks before provider ownership or auth changes.
    this.quotaGeneration.abort();
    this.quotaSources = [];
    dropProviderPromptSource(this.promptSource);
    try {
      const { applied, diagnostics, removedProviderIds, quotaSources } =
        await this.loadAndReplace();
      this.quotaGeneration = new AbortController();
      this.quotaSources = quotaSources;
      this.lastFingerprint = fingerprint;
      this.options.onProvidersChanged?.();

      for (const diagnostic of diagnostics) {
        log.warn("extension_model_discovery.diagnostic", {
          extensionPath: diagnostic.extensionPath,
          message: diagnostic.message,
        });
      }
      if (applied.registeredProviderIds.length > 0 || removedProviderIds.length > 0) {
        log.info("extension_model_discovery.providers_reconciled", {
          providerCount: applied.registeredProviderIds.length,
          providers: applied.registeredProviderIds.join(","),
          unregisteredCount: removedProviderIds.length,
          unregistered: removedProviderIds.join(","),
        });
      }

      return {
        registeredProviderIds: [...this.registeredIds],
        diagnostics,
        skipped: false,
        unregisteredProviderIds: removedProviderIds,
      };
    } catch (error) {
      // Keep old callbacks revoked even if provider reconciliation failed midway.
      this.quotaSources = [];
      // Remember the stamp so a broken source is not reloaded on every GET /models.
      // force:true or a later fingerprint change still retries.
      this.lastFingerprint = fingerprint;
      this.options.onProvidersChanged?.();
      const message = errorMessage(error);
      log.warn("extension_model_discovery.sync_failed", { error: message });
      return {
        registeredProviderIds: [...this.registeredIds],
        diagnostics: [{ extensionPath: this.options.agentDir, message }],
        skipped: false,
        unregisteredProviderIds: [],
      };
    }
  }

  private async loadAndReplace(): Promise<{
    applied: AppliedProviderRegistrations;
    diagnostics: ExtensionProviderDiagnostic[];
    removedProviderIds: string[];
    quotaSources: CatalogQuotaSource[];
  }> {
    const settingsManager = SettingsManager.create(this.options.cwd, this.options.agentDir, {
      projectTrusted: false,
    });
    await settingsManager.reload();
    const packageManager = new DefaultPackageManager({
      cwd: this.options.cwd,
      agentDir: this.options.agentDir,
      settingsManager,
    });
    // Never npm-install or git-clone on a request path. Missing packages stay
    // out of the catalog until the user installs them outside this reload.
    const skippedSources: string[] = [];
    const resolved = await packageManager.resolve(async (source) => {
      skippedSources.push(source);
      return "skip";
    });
    const enabledPaths = resolved.extensions
      .filter((resource) => resource.enabled)
      .map((resource) => resource.path);
    // Unique empty root so discoverAndLoadExtensions does not also scan the
    // real cwd/.pi/extensions or agentDir/extensions. Paths already come from
    // the skip-resolve. mkdtempSync (not a fixed $TMPDIR name) owns the dir. The
    // root is the extensions' cwd for the rest of the catalog's life (a provider's
    // exec without a cwd runs there long after sync returns), so dispose() removes it.
    // Only capture declarations during global extension loading. This catalog
    // runtime never starts a session, so callbacks must not fetch until requested.
    const eventBus = createEventBus();
    const loads: Array<{
      path: string;
      result: LoadExtensionsResult;
      claims: unknown[];
      promptClaims: unknown[];
    }> = [];
    const discoveryRoot = (this.discoveryRoot ??= mkdtempSync(
      join(tmpdir(), "oppi-provider-catalog-"),
    ));
    try {
      for (const path of enabledPaths) {
        const claims: unknown[] = [];
        const promptClaims: unknown[] = [];
        // One emitter per resource gives quota and provider prompt declarations
        // the same ownership boundary as its queued Pi provider registrations.
        // Other channels still share the bus across extensions during catalog
        // discovery.
        const scopedBus: EventBus = {
          on: eventBus.on.bind(eventBus),
          emit(channel, data) {
            if (channel === EXTENSION_PROVIDER_QUOTA_CHANNEL) claims.push(data);
            else if (channel === EXTENSION_PROVIDER_PROMPT_CHANNEL) promptClaims.push(data);
            else eventBus.emit(channel, data);
          },
        };
        const result = await discoverAndLoadExtensions(
          [path],
          discoveryRoot,
          discoveryRoot,
          scopedBus,
        );
        loads.push({ path, result, claims, promptClaims });
      }
    } finally {
      eventBus.clear();
    }
    const diagnostics: ExtensionProviderDiagnostic[] = [
      ...skippedSources.map((source) => ({
        extensionPath: source,
        message: "Package is not installed; the model catalog will not install it",
      })),
      ...loads.flatMap(({ result }) =>
        result.errors.map((error) => ({
          extensionPath: error.path,
          message: error.error,
        })),
      ),
    ];

    // Unregister first so a re-registration replaces instead of merging leftover
    // fields (apiKey/headers/baseUrl) from the previous factory.
    const previousIds = [...this.registeredIds];
    for (const providerId of previousIds) {
      try {
        this.modelRuntime.unregisterProvider(providerId);
      } catch (error) {
        diagnostics.push({
          extensionPath: providerId,
          message: errorMessage(error),
        });
      }
    }
    this.registeredIds.clear();

    const applied: AppliedProviderRegistrations = { registeredProviderIds: [], diagnostics: [] };
    const quotaSources: Array<CatalogQuotaSource & { path: string }> = [];
    const quotaClaims: Array<{
      claim: unknown;
      path: string;
      validOwner: boolean;
      registeredProviderIds: string[];
    }> = [];
    const finalOwner = new Map<string, string>();
    for (const load of loads) {
      const registered = applyPendingProviderRegistrations(this.modelRuntime, load.result);
      applied.registeredProviderIds.push(...registered.registeredProviderIds);
      applied.diagnostics.push(...registered.diagnostics);
      for (const providerId of registered.registeredProviderIds) {
        this.registeredIds.add(providerId);
        finalOwner.set(providerId, load.path);
      }
      for (const claim of load.claims) {
        quotaClaims.push({
          claim,
          path: load.path,
          validOwner: load.result.extensions.length === 1,
          registeredProviderIds: registered.registeredProviderIds,
        });
      }
      // A provider an extension streams itself also says what prompt it sends. Durable
      // sessions reach that provider through this catalog's runtime, so the report is
      // declared here, beside the stream code it describes.
      for (const claim of load.promptClaims) {
        const reporter = parseProviderPromptReporter(claim);
        if (!reporter || !registered.registeredProviderIds.includes(reporter.providerId)) {
          diagnostics.push({
            extensionPath: load.path,
            message: "Invalid or unregistered provider prompt reporter",
          });
          continue;
        }
        declareProviderPromptReporter(reporter, this.promptSource);
      }
    }
    const builtinQuotaIds = new Set(
      defaultProviderQuotaAdapters.map((adapter) => adapter.providerId),
    );
    const parsedClaims: Array<{ source: ExtensionQuotaSource; path: string; owner: boolean }> = [];
    for (const { claim, path, validOwner, registeredProviderIds } of quotaClaims) {
      let source: ExtensionQuotaSource | undefined;
      try {
        source = parseExtensionQuotaSource(claim);
      } catch {
        // A throwing getter is an invalid declaration, not a failed reload.
      }
      if (!source || !validOwner) {
        diagnostics.push({
          extensionPath: path,
          message: "Invalid or unregistered quota source",
        });
        continue;
      }
      parsedClaims.push({
        source,
        path,
        owner: registeredProviderIds.includes(source.providerId),
      });
    }
    const claimsById = new Map<string, typeof parsedClaims>();
    for (const claim of parsedClaims) {
      const group = claimsById.get(claim.source.providerId) ?? [];
      group.push(claim);
      claimsById.set(claim.source.providerId, group);
    }
    const duplicateIds = new Set<string>();
    for (const [providerId, claims] of claimsById) {
      const owners = claims.filter((claim) => claim.owner);
      const quotaOnly = claims.filter((claim) => !claim.owner);
      if (owners.length > 1) {
        duplicateIds.add(providerId);
        continue;
      }
      if (quotaOnly.length > 1) duplicateIds.add(providerId);
      const owner = owners[0];
      if (owner && finalOwner.get(providerId) === owner.path) {
        quotaSources.push({ source: owner.source, path: owner.path, quotaOnly: false });
        continue;
      }
      if (owner || quotaOnly.length !== 1) continue;
      if (builtinQuotaIds.has(providerId)) continue;
      const candidate = quotaOnly[0];
      quotaSources.push({ source: candidate.source, path: candidate.path, quotaOnly: true });
    }
    diagnostics.push(...applied.diagnostics);
    for (const id of duplicateIds) {
      diagnostics.push({
        extensionPath: "provider quota",
        message: `Duplicate quota source for ${id}`,
      });
    }
    await this.modelRuntime.refresh({ allowNetwork: false });
    const nextIds = new Set(applied.registeredProviderIds);
    return {
      applied,
      diagnostics,
      removedProviderIds: previousIds.filter((providerId) => !nextIds.has(providerId)),
      quotaSources,
    };
  }
}
