import {
  ModelRegistry,
  SettingsManager,
  getAgentDir,
  resolveModelScopeWithDiagnostics,
  type ModelRuntime,
} from "@earendil-works/pi-coding-agent";
import type { ModelRef } from "@earendil-works/pi-durable";
import { createLogger } from "./logger.js";
import { modelCandidatesFromRegistry } from "./model-resolution.js";
import { importPiDist } from "./pi-private.js";
import {
  enforceLaunchModelPolicy,
  normalizeThinkingLevel,
  resolveSessionSeedModel,
} from "./sdk-backend.js";
import {
  resolveEnabledScopedModels,
  resolveInitialScopedSessionPins,
} from "./session-scoped-models.js";
import type { ThinkingLevel } from "./thinking-levels.js";
import type { Session } from "./types.js";

const log = createLogger({ base: { component: "durable-seed-model" } });

type RegistryModel = NonNullable<ReturnType<ModelRegistry["find"]>>;

/**
 * Pi's choice of a first model, which its package root does not export: the saved default
 * while its provider is signed in, else the model Pi picked for a signed-in provider
 * (`defaultModelPerProvider`), else the first one available.
 */
interface PiModelResolver {
  findInitialModel(options: {
    scopedModels: [];
    isContinuing: boolean;
    defaultProvider?: string;
    defaultModelId?: string;
    defaultThinkingLevel?: ThinkingLevel;
    modelThinkingLevels?: Record<string, ThinkingLevel>;
    modelRuntime: ModelRuntime;
  }): Promise<{ model: RegistryModel | undefined }>;
}

/** Pi's own thinking level, for settings that keep none; its package root does not export it. */
async function piDefaultThinkingLevel(): Promise<ThinkingLevel> {
  const { DEFAULT_THINKING_LEVEL } = await importPiDist("core/defaults.js", [
    "DEFAULT_THINKING_LEVEL",
  ]);
  return DEFAULT_THINKING_LEVEL as ThinkingLevel;
}

/**
 * The model and thinking level a new durable conversation starts with. Each step is the one a
 * classic session takes (`SdkBackend.create`, then Pi's `createAgentSession`), with the same
 * inputs, so the two engines start a session alike:
 *
 * - The model the session names. One that does not resolve fails a launch that requires it
 *   (`enforceLaunchModelPolicy`); any other session goes on to Pi's choice below.
 * - For a session that names none, with `enabledModels` that admit something
 *   (`resolveEnabledScopedModels`, Pi's own resolution): Pi's default when the picker catalog
 *   lists it, else the first admitted model (`resolveInitialScopedSessionPins`).
 * - Otherwise Pi's choice (`findInitialModel`, called as `createAgentSession` calls it).
 *
 * The thinking level is the session's or its launch's, else the one the model's `enabledModels`
 * pattern names (`anthropic/*:high`), else the one Pi's settings keep for the model, else Pi's
 * default: its settings', else its own (`DEFAULT_THINKING_LEVEL`). Pi then clamps a classic
 * session's level to what its model supports; a durable conversation stores the level as chosen.
 *
 * On a server where nothing resolves (no provider signed in, a new install) the session starts
 * without a model, as a classic session does; its next prompt takes one or is refused
 * (`DurableBackend.requireUsableModel`).
 */
export async function seedModel(
  models: ModelRuntime,
  hostCwd: string,
  session: Session,
): Promise<{ model?: ModelRef; thinkingLevel?: ThinkingLevel }> {
  const registry = new ModelRegistry(models);
  const settings = SettingsManager.create(hostCwd, getAgentDir(), { projectTrusted: false });
  const enabled = settings.getEnabledModels();
  const resolve = (id: string | undefined): ReturnType<typeof resolveSessionSeedModel> =>
    id ? resolveSessionSeedModel(registry, id, enabled) : undefined;
  let model = resolve(session.model);
  if (session.model) {
    // A launch that requires its model fails without it, typed as classic types it.
    enforceLaunchModelPolicy(session, model, registry.getError());
    if (!model) log.warn("durable.model_resolve_defaulted", { model: session.model });
  }
  // Pi resolves the patterns (plain ones fuzzily, in their order), not Oppi's exact matcher.
  const scoped = await resolveEnabledScopedModels(enabled, (patterns) =>
    resolveModelScopeWithDiagnostics(patterns, models),
  );
  for (const diagnostic of scoped.diagnostics)
    log.warn("durable.scoped_models.diagnostic", {
      sessionId: session.id,
      code: diagnostic.code,
      pattern: diagnostic.pattern,
      message: diagnostic.message,
    });
  const pins = resolveInitialScopedSessionPins({
    scopedModels: scoped.scopedModels,
    catalogModels: modelCandidatesFromRegistry(registry, enabled),
    resolvedModel: model,
    sessionModel: session.model,
    explicitThinkingLevel:
      normalizeThinkingLevel(session.thinkingLevel) ??
      normalizeThinkingLevel(session.launch?.thinkingLevel),
    requiredLaunchModel: session.launch?.modelPolicy === "required",
    defaultProvider: settings.getDefaultProvider(),
    defaultModel: settings.getDefaultModel(),
  });
  model = pins.model;
  if (!model) {
    const { findInitialModel } = (await importPiDist("core/model-resolver.js", [
      "findInitialModel",
    ])) as PiModelResolver;
    const initial = await findInitialModel({
      scopedModels: [],
      isContinuing: false,
      defaultProvider: settings.getDefaultProvider(),
      defaultModelId: settings.getDefaultModel(),
      defaultThinkingLevel: settings.getDefaultThinkingLevel(),
      modelThinkingLevels: settings.getAllModelThinkingLevels(),
      modelRuntime: models,
    });
    model = initial.model;
  }
  const thinkingLevel =
    pins.thinkingLevel ??
    (model ? settings.getModelThinkingLevel(model.provider, model.id) : undefined) ??
    settings.getDefaultThinkingLevel() ??
    (await piDefaultThinkingLevel());
  return {
    ...(model ? { model: { provider: model.provider, modelId: model.id } } : {}),
    ...(thinkingLevel ? { thinkingLevel } : {}),
  };
}
