import type { ResolveModelScopeResult } from "@earendil-works/pi-coding-agent";

import { isThinkingLevel, type ThinkingLevel } from "./shared/thinking-levels.js";

/**
 * Turn Pi enabledModels patterns such as `anthropic/*:high` into createAgentSession
 * scopedModels. Empty or missing patterns stay unset so Pi uses the full catalog.
 */
export async function resolveEnabledScopedModels(
  patterns: string[] | undefined,
  resolve: (patterns: string[]) => Promise<ResolveModelScopeResult>,
): Promise<{
  scopedModels?: ResolveModelScopeResult["scopedModels"];
  diagnostics: ResolveModelScopeResult["diagnostics"];
}> {
  if (!patterns?.length) {
    return { diagnostics: [] };
  }

  const result = await resolve(patterns);
  return {
    scopedModels: result.scopedModels.length > 0 ? result.scopedModels : undefined,
    diagnostics: result.diagnostics,
  };
}

function scopedModelId(model: { provider: string; id: string }): string {
  return `${model.provider}/${model.id}`;
}

function scopedEntryMatches(
  entry: { model: { provider: string; id: string } },
  resolvedModel: { provider: string; id: string } | undefined,
  sessionModel: string | undefined,
): boolean {
  const canonical = scopedModelId(entry.model);
  if (resolvedModel) {
    return resolvedModel.provider === entry.model.provider && resolvedModel.id === entry.model.id;
  }
  const requested = sessionModel?.trim();
  if (!requested) return false;
  return requested === canonical || requested === entry.model.id;
}

function scopedDefaultMatch<TModel extends { provider: string; id: string }>(
  scoped: ReadonlyArray<{ model: TModel; thinkingLevel?: ThinkingLevel }>,
  defaultProvider: string | undefined,
  defaultModel: string | undefined,
): { model: TModel; thinkingLevel?: ThinkingLevel } | undefined {
  const modelId = defaultModel?.trim();
  if (!modelId) return undefined;
  const provider = defaultProvider?.trim();
  const resolved = provider ? { provider, id: modelId } : undefined;
  return scoped.find((entry) => scopedEntryMatches(entry, resolved, modelId));
}

/**
 * Pi's createAgentSession calls findInitialModel with scopedModels:[] whenever
 * options.model is set, and Oppi usually passes session.model. Apply the
 * matching scoped thinking pin on new session create, and when session.model is
 * unset seed the SettingsManager default when the picker catalog lists it, else
 * the first scoped model. The catalog is the per-provider one, so the default is
 * seeded even from a provider no enabledModels pattern names, which Pi's scoped
 * set leaves out; the app shows that default, and Pi saves it when it is starred.
 *
 * Explicit session/launch thinking, required launch models, and resumed
 * transcripts stay as-is.
 */
export function resolveInitialScopedSessionPins<
  TModel extends { provider: string; id: string },
>(input: {
  scopedModels?: Array<{ model: TModel; thinkingLevel?: ThinkingLevel }>;
  /** The picker catalog (`modelCandidatesFromRegistry`). */
  catalogModels?: ReadonlyArray<{ model: TModel }>;
  resolvedModel?: TModel;
  sessionModel?: string;
  explicitThinkingLevel?: string;
  requiredLaunchModel?: boolean;
  isResume?: boolean;
  defaultProvider?: string;
  defaultModel?: string;
}): {
  model?: TModel;
  thinkingLevel?: ThinkingLevel;
} {
  const scoped = input.scopedModels ?? [];
  const explicitThinking = input.explicitThinkingLevel
    ? isThinkingLevel(input.explicitThinkingLevel)
      ? input.explicitThinkingLevel
      : undefined
    : undefined;

  let model = input.resolvedModel;
  // The scoped entry a session that names no model starts on; a catalog default from an
  // unnamed provider has none, so its thinking level stays Pi's own.
  let scopePin: { model: TModel; thinkingLevel?: ThinkingLevel } | undefined;
  if (
    !model &&
    !input.sessionModel?.trim() &&
    !input.requiredLaunchModel &&
    !input.isResume &&
    scoped.length > 0
  ) {
    scopePin =
      scopedDefaultMatch(scoped, input.defaultProvider, input.defaultModel) ??
      scopedDefaultMatch(input.catalogModels ?? [], input.defaultProvider, input.defaultModel) ??
      scoped[0];
    model = scopePin.model;
  }

  let thinkingLevel = explicitThinking;
  if (!thinkingLevel && !input.isResume && scoped.length > 0) {
    const match =
      scopePin ??
      scoped.find((entry) => scopedEntryMatches(entry, model, input.sessionModel)) ??
      (!input.sessionModel?.trim() ? scoped[0] : undefined);
    if (match?.thinkingLevel && isThinkingLevel(match.thinkingLevel)) {
      thinkingLevel = match.thinkingLevel;
    }
  }

  return { model, thinkingLevel };
}
