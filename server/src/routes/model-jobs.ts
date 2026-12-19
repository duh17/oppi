import { listModelJobs, saveModelJob, type ModelJobsHost } from "../model-jobs.js";
import { decodePathSegment } from "../path-utils.js";
import { errorForPiConfig } from "../server-resource-failures.js";
import { ServerResourceServiceError } from "../server-resource-service.js";
import type { PutModelJobRequest } from "../types/protocol.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

const JOB_PATH = /^\/model-jobs\/([^/]+)$/;

/** `GET /model-jobs` and `PUT /model-jobs/{id}`: the Models page (`model-jobs.ts`). */
export function createModelJobRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const host: ModelJobsHost = {
    pi: ctx.serverResources,
    localDestination: process.platform === "darwin" ? "On this Mac" : "On this server",
    providerName: (providerId) => ctx.modelCatalog.getProviderName(providerId),
    pickerModels: () => ctx.getModelCatalog(),
    connectedModels: () => ctx.modelCatalog.getConnected(),
    modelsOfType: (type) => ctx.modelCatalog.getAvailableOfType(type),
    voice: {
      read: () => ctx.storage.readVoiceConfig(),
      // This server's own store, so dictation and read aloud use a save from their next request.
      write: (edit) => {
        ctx.storage.mutateConfig((latest) => {
          const { asr, tts } = edit({ asr: latest.asr, tts: latest.tts });
          return { ...(asr ? { asr } : {}), ...(tts ? { tts } : {}) };
        });
      },
      health: ctx.voiceBackendHealth,
    },
  };

  /**
   * The catalog as `GET /models` would serve it, refreshed unless the vault check just did; the
   * vault's error when it is unavailable, since the connected models would then be partial.
   */
  async function freshCatalog(): Promise<string | undefined> {
    const vaultCheck = await ctx.ensureVaultModelsFresh?.();
    if (vaultCheck?.vaultUnavailable) return vaultCheck.error ?? "Credential vault unavailable";
    if (!vaultCheck?.refreshed) await ctx.refreshModelCatalog();
    return undefined;
  }

  return async ({ method, path, req, res }) => {
    if (path === "/model-jobs" && method === "GET") {
      try {
        const vaultError = await freshCatalog();
        if (vaultError !== undefined) {
          helpers.error(res, 503, vaultError);
          return true;
        }
        helpers.json(res, await listModelJobs(host));
      } catch (error) {
        if (answerStatusError(helpers, res, error)) return true;
        if (!(error instanceof ServerResourceServiceError)) throw error;
        errorForPiConfig(res, helpers, "catalog", error);
      }
      return true;
    }
    const match = method === "PUT" ? JOB_PATH.exec(path) : null;
    if (!match) return false;
    const id = decodePathSegment(match[1]);
    if (id === undefined) {
      helpers.error(res, 404, "Model job not found");
      return true;
    }
    let body: unknown;
    try {
      body = await helpers.parseBody<unknown>(req, { maxBytes: 64 * 1024 });
    } catch {
      helpers.error(res, 400, "Request body must be valid JSON within 64 KiB");
      return true;
    }
    try {
      if (
        body === null ||
        typeof body !== "object" ||
        Array.isArray(body) ||
        Object.keys(body).join() !== "value"
      ) {
        helpers.error(res, 400, "Request body must be exactly { value }");
        return true;
      }
      const vaultError = await freshCatalog();
      if (vaultError !== undefined) {
        helpers.error(res, 503, vaultError);
        return true;
      }
      const job = await saveModelJob(host, id, (body as PutModelJobRequest).value, () =>
        ctx.refreshModelCatalog(),
      );
      helpers.json(res, job);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return true;
      if (!(error instanceof ServerResourceServiceError)) throw error;
      errorForPiConfig(res, helpers, "mutation", error);
    }
    return true;
  };
}
