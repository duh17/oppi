import * as c from "../ansi.js";
import {
  exactModelIdsForDisplay,
  formatAvailableModels,
  modelCandidatesFromModelInfo,
  modelUnavailableMessage,
  resolveModelRequest,
  type ModelResolutionInfo,
} from "../model-resolution.js";
import type { ThinkingLevel } from "../thinking-levels.js";
import { VaultUnavailableError } from "../vault/errors.js";
import { localApiRequest, type LocalApiConnection } from "./local-api-client.js";
import { writeHumanLine } from "./output.js";

export type ResolvedCliModelFlag = {
  canonicalId: string;
  thinkingLevel?: ThinkingLevel;
};

export class CliModelResolutionError extends Error {
  readonly availableModels: string[];

  constructor(message: string, availableModels: string[]) {
    super(message);
    this.name = "CliModelResolutionError";
    this.availableModels = availableModels;
  }
}

export function isCliModelResolutionError(error: unknown): error is CliModelResolutionError {
  return error instanceof CliModelResolutionError;
}

function isModelInfo(value: unknown): value is ModelResolutionInfo {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const record = value as Record<string, unknown>;
  return typeof record.id === "string";
}

export async function resolveModelFlagForCli(
  storage: LocalApiConnection,
  requestedModel: string | undefined,
): Promise<ResolvedCliModelFlag | undefined> {
  const trimmed = requestedModel?.trim();
  if (!trimmed) return undefined;

  const result = await localApiRequest<{
    models?: unknown[];
    vaultUnavailable?: boolean;
    vaultError?: string;
  }>(storage, "/models");
  const models = (Array.isArray(result.models) ? result.models : []).filter(isModelInfo);
  const candidates = modelCandidatesFromModelInfo(models);
  const resolution = resolveModelRequest(trimmed, candidates);
  if (!resolution) {
    if (result.vaultUnavailable) {
      throw new VaultUnavailableError(
        typeof result.vaultError === "string" && result.vaultError.trim()
          ? result.vaultError.trim()
          : undefined,
      );
    }
    throw new CliModelResolutionError(
      modelUnavailableMessage(trimmed, candidates),
      exactModelIdsForDisplay(candidates),
    );
  }

  return {
    canonicalId: resolution.candidate.canonicalId,
    ...(resolution.thinkingLevel ? { thinkingLevel: resolution.thinkingLevel } : {}),
  };
}

export function modelResolutionErrorEnvelope(error: CliModelResolutionError): {
  message: string;
  available_models: string[];
} {
  return {
    message: error.message,
    available_models: error.availableModels,
  };
}

export function printModelResolutionError(error: CliModelResolutionError): void {
  writeHumanLine(c.red(`  Error: ${error.message}`));
  if (error.availableModels.length > 0) {
    writeHumanLine("");
    writeHumanLine(c.bold("  Available models:"));
    writeHumanLine("");
    for (const model of error.availableModels) {
      writeHumanLine(`    ${model}`);
    }
  } else {
    writeHumanLine(c.dim(`  Available models: ${formatAvailableModels([])}`));
  }
}
