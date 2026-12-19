// The Models page: each job a model does on this host, read from and written to that job's own
// home file (Pi's `settings.json`, the plugins' `auto-name.json` and `composer-suggestions.json`).
// Choices are the connected models only, and a save is checked against the same choices.
//
// Jobs are rows of `MODEL_JOBS`, grouped by `MODEL_JOB_SECTIONS`: a new job (or section) is one
// more row with its own `build` and, when it can be written, `save`.

import { mkdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { join } from "node:path";

import { CONFIG_FILE as AUTO_NAME_FILE, readConfig } from "../plugins/auto-name/core.js";
import { CONFIG_FILE as SUGGESTIONS_FILE } from "../plugins/composer-suggestions/contract.js";
import { HttpStatusError } from "./http-status-error.js";
import { createLogger } from "./logger.js";
import { modelMatchesEnabledPattern, stripModelThinkingLevel } from "./model-resolution.js";
import { destinationForProvider, prettifyProviderName } from "./provider-destination.js";
import type { PiGlobalSettings, ServerResourceService } from "./server-resource-service.js";
import { writeFileAtomic } from "./storage/atomic-file.js";
import { isThinkingLevel, THINKING_LEVELS, type ThinkingLevel } from "./thinking-levels.js";
import type {
  ModelDestination,
  ModelInfo,
  ModelJob,
  ModelJobOption,
  ModelJobSection,
  ModelJobsResponse,
} from "./types/protocol.js";

const log = createLogger({ base: { component: "model_jobs" } });

/** Model kinds agents call per request, which the Agent Tools section lists. */
export type AgentToolModelType = "image" | "classifier";

/** A non-chat model Pi lists as available (`ModelRuntime.getAvailableOfType`). */
export interface TypedModelRef {
  id: string;
  name: string;
  provider: string;
  baseUrl?: string;
}

/** What the jobs read and write on this host. */
export interface ModelJobsHost {
  /** Pi's global settings and Pi's agent directory, where the plugins' files live too. */
  pi: Pick<
    ServerResourceService,
    "agentDir" | "getPiGlobalSettings" | "editPiGlobalSettings" | "setPiDefaultModel"
  >;
  /** How a model on this host's loopback is worded as a destination ("On this Mac"). */
  localDestination: string;
  /** A provider's display name, as `GET /provider-auth/status` names it. */
  providerName(providerId: string): string;
  /** Chat models the session picker offers (`GET /models`), after `enabledModels`. */
  pickerModels(): readonly ModelInfo[];
  /** Every connected chat model, before `enabledModels` scopes the picker. */
  connectedModels(): readonly ModelInfo[];
  modelsOfType(type: AgentToolModelType): Promise<readonly TypedModelRef[]>;
}

/** A job's row without what `MODEL_JOBS` says of every row: its id and whether it saves. */
type JobRow = Omit<ModelJob, "id" | "writable">;

interface ModelJobDefinition {
  id: string;
  section: (typeof MODEL_JOB_SECTIONS)[number]["id"];
  build(reads: JobReads): JobRow | Promise<JobRow>;
  /** Saves a value already checked against the row's options. Absent: the job is read-only. */
  save?(host: ModelJobsHost, value: string | string[]): Promise<void>;
}

/** One request's reads, each made once however many jobs use it. */
class JobReads {
  private piSettings?: PiGlobalSettings;
  private connected?: ModelJobOption[];

  constructor(readonly host: ModelJobsHost) {}

  pi(): PiGlobalSettings {
    return (this.piSettings ??= this.host.pi.getPiGlobalSettings());
  }

  connectedOptions(): ModelJobOption[] {
    return (this.connected ??= this.host
      .connectedModels()
      .map((model) => chatModelOption(this.host, model)));
  }
}

// ─── Wording ───

/**
 * Where a model sends data, worded for a row: this host, a network host, or the provider's cloud
 * service, with the model's own host after a service that forwards to it ("OpenRouter → Google").
 * `modelId` is the provider's own id of the model.
 */
function destinationLabel(
  host: ModelJobsHost,
  destination: ModelDestination,
  provider: string,
  modelId: string,
): string {
  if (destination.kind === "host") return host.localDestination;
  if (destination.kind === "network") return destination.name;
  const service = host.providerName(provider);
  if (destination.forwardsTo !== "modelHost") return service;
  const slash = modelId.indexOf("/");
  // The forwarded-to host is the model vendor its id names, not a provider of this server.
  return slash > 0 ? `${service} → ${prettifyProviderName(modelId.slice(0, slash))}` : service;
}

/** A model id without its `provider/` prefix. */
function providerModelId(model: Pick<ModelInfo, "id" | "provider">): string {
  return model.id.startsWith(`${model.provider}/`)
    ? model.id.slice(model.provider.length + 1)
    : model.id;
}

function chatModelOption(host: ModelJobsHost, model: ModelInfo): ModelJobOption {
  return {
    value: model.id,
    title: model.name,
    group: host.providerName(model.provider),
    ...(model.destination
      ? {
          destination: destinationLabel(
            host,
            model.destination,
            model.provider,
            providerModelId(model),
          ),
        }
      : {}),
  };
}

function plural(count: number, one: string, many: string): string {
  return count === 1 ? `1 ${one}` : `${count} ${many}`;
}

function countLabel(count: number, none: string): string {
  if (count === 0) return none;
  return count === 1 ? "1 model" : `${count} models`;
}

const NOT_CONNECTED_NOTE = "This model is not connected: connect its provider or choose another.";

/** The row of a single choice: the option's title and destination, or the stored value as it is. */
function chosen(
  options: readonly ModelJobOption[],
  value: string,
): Pick<JobRow, "value" | "valueLabel" | "destination" | "note"> {
  const option = options.find((candidate) => candidate.value === value);
  if (!option) return { value, valueLabel: value, note: NOT_CONNECTED_NOTE };
  return {
    value,
    valueLabel: option.title,
    ...(option.destination ? { destination: option.destination } : {}),
  };
}

// ─── Titles & Suggestions files ───

/** The Titles & Suggestions option that leaves both files without a model. */
const AUTOMATIC = "automatic";

/** A plugin file's JSON object, `{}` when the file does not exist; refuses one it cannot keep. */
function readSettingFile(dir: string, file: string): Record<string, unknown> | undefined {
  let raw: string;
  try {
    raw = readFileSync(join(dir, file), "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
    throw error;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    parsed = undefined;
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new HttpStatusError(
      409,
      `${file} in Pi's agent folder is not a JSON object, so saving would lose it. Fix or remove it, then try again.`,
    );
  }
  return parsed as Record<string, unknown>;
}

/**
 * Sets or removes `model` in each file, keeping their other keys; checks every file first. An
 * existing file is written where its symlink points, keeping its mode.
 */
function writeModelSetting(dir: string, files: readonly string[], model: string | undefined): void {
  const current = files.map((file) => ({ file, body: readSettingFile(dir, file) }));
  for (const { file, body } of current) {
    if (model === undefined && (body === undefined || !("model" in body))) continue;
    const next = { ...body };
    if (model === undefined) delete next.model;
    else next.model = model;
    const data = `${JSON.stringify(next, null, 2)}\n`;
    if (body === undefined) {
      mkdirSync(dir, { recursive: true });
      writeFileAtomic(join(dir, file), data, { durable: true });
      continue;
    }
    const target = realpathSync(join(dir, file));
    writeFileAtomic(target, data, { durable: true, mode: statSync(target).mode & 0o7777 });
  }
}

// ─── Jobs ───

const THINKING_TITLES = {
  off: "Off",
  minimal: "Minimal",
  low: "Low",
  medium: "Medium",
  high: "High",
  xhigh: "Extra High",
  max: "Max",
} satisfies Record<ThinkingLevel, string>;

/** Model jobs by section, in page order. */
const MODEL_JOB_SECTIONS = [
  { id: "sessions", title: "Sessions" },
  { id: "background", title: "Background" },
  { id: "agentTools", title: "Agent Tools" },
] as const;

function agentToolJob(
  id: string,
  type: AgentToolModelType,
  title: string,
  detail: string,
): ModelJobDefinition {
  return {
    id,
    section: "agentTools",
    async build(reads) {
      const host = reads.host;
      const row = { title, detail, kind: "info" as const, value: null };
      let models: readonly TypedModelRef[];
      try {
        models = await host.modelsOfType(type);
      } catch (error) {
        log.warn("model_jobs.models_of_type_failed", {
          type,
          error: error instanceof Error ? error.message : String(error),
        });
        return {
          ...row,
          valueLabel: "Unavailable",
          note: "These models could not be listed right now. Check the server log, then reload.",
          options: [],
        };
      }
      const options = models.map((model): ModelJobOption => ({
        value: `${model.provider}/${model.id}`,
        title: model.name || model.id,
        group: host.providerName(model.provider),
        destination: destinationLabel(
          host,
          destinationForProvider(model.provider, { baseUrl: model.baseUrl }),
          model.provider,
          model.id,
        ),
      }));
      return { ...row, valueLabel: countLabel(options.length, "None available"), options };
    },
  };
}

const MODEL_JOBS: readonly ModelJobDefinition[] = [
  {
    id: "defaultModel",
    section: "sessions",
    build(reads) {
      const options = reads.host.pickerModels().map((model) => chatModelOption(reads.host, model));
      const row = {
        title: "Default Model",
        detail: "The model a new session starts on.",
        kind: "single" as const,
        options,
      };
      const { defaultProvider, defaultModel } = reads.pi();
      const provider = defaultProvider?.trim();
      const modelId = defaultModel?.trim();
      if (!provider || !modelId) return { ...row, value: null, valueLabel: "Not set" };
      // Pi's `defaultModel` is the provider's own id; an older write may hold the full id.
      const current = reads.host
        .connectedModels()
        .find(
          (model) =>
            model.provider === provider &&
            (model.id === `${provider}/${modelId}` || model.id === modelId),
        );
      const value = current?.id ?? `${provider}/${modelId}`;
      const shown = chosen(reads.connectedOptions(), value);
      // Connected, but Shown in Picker leaves it out, so it is not one of this row's choices.
      if (current && !options.some((option) => option.value === value)) {
        shown.note = "Shown in Picker leaves this model out of the session picker.";
      }
      return { ...row, ...shown };
    },
    async save(host, value) {
      const model = host.pickerModels().find((candidate) => candidate.id === value);
      if (!model) throw new HttpStatusError(409, `${String(value)} is no longer connected.`);
      await host.pi.setPiDefaultModel(model.provider, providerModelId(model));
    },
  },
  {
    id: "defaultThinking",
    section: "sessions",
    build(reads) {
      const level = reads.pi().defaultThinkingLevel;
      return {
        title: "Default Thinking",
        detail:
          "How hard a new session's model thinks; a model that cannot uses its closest level.",
        kind: "single",
        options: THINKING_LEVELS.map((value) => ({ value, title: THINKING_TITLES[value] })),
        ...(level && isThinkingLevel(level)
          ? { value: level, valueLabel: THINKING_TITLES[level] }
          : { value: null, valueLabel: "Pi's default" }),
      };
    },
    async save(host, value) {
      await host.pi.editPiGlobalSettings((settings) =>
        settings.setDefaultThinkingLevel(value as ThinkingLevel),
      );
    },
  },
  {
    id: "pickerModels",
    section: "sessions",
    build(reads) {
      const options = reads.connectedOptions();
      const patterns = enabledPatterns(reads.pi().enabledModels);
      const models = reads.host.connectedModels();
      const value = models
        .filter((model) => patterns.some((pattern) => matchesPattern(model, pattern)))
        .map((model) => model.id);
      const stale = patterns.filter(
        (pattern) => !models.some((model) => matchesPattern(model, pattern)),
      );
      return {
        title: "Shown in Picker",
        detail:
          "The models the session picker offers. None chosen offers every connected model, and a provider with none chosen offers all of its models.",
        kind: "multi",
        value,
        valueLabel: countLabel(
          value.length,
          patterns.length === 0 ? "All models" : "No connected models",
        ),
        ...(stale.length > 0
          ? {
              note: `${plural(stale.length, "saved entry matches", "saved entries match")} no connected model: ${stale.join(", ")}.`,
            }
          : {}),
        options,
      };
    },
    async save(host, value) {
      const connected = host.connectedModels();
      await host.pi.editPiGlobalSettings((settings) => {
        const patterns = enabledPatterns(settings.getGlobalSettings().enabledModels);
        const next = editEnabledModels(patterns, connected, value as string[]);
        // An unchanged list is not written, so the file keeps how it says it.
        if (next === undefined ? patterns.length === 0 : sameList(next, patterns)) return;
        settings.setEnabledModels(next);
      });
    },
  },
  {
    id: "titlesAndSuggestions",
    section: "background",
    build(reads) {
      const dir = reads.host.pi.agentDir;
      const options: ModelJobOption[] = [
        {
          value: AUTOMATIC,
          title: "Automatic",
          subtitle: "A small model of each session's own provider",
        },
        ...reads.connectedOptions(),
      ];
      const row = {
        title: "Titles & Suggestions",
        detail: "The model that names sessions and suggests what to type next.",
        kind: "single" as const,
        options,
      };
      const titles = readConfig(dir, AUTO_NAME_FILE).model ?? AUTOMATIC;
      const suggestions = readConfig(dir, SUGGESTIONS_FILE).model ?? AUTOMATIC;
      if (titles !== suggestions) {
        const label = (value: string): string =>
          options.find((option) => option.value === value)?.title ?? value;
        return {
          ...row,
          value: null,
          valueLabel: "Mixed",
          note: `Titles use ${label(titles)}; suggestions use ${label(suggestions)}. Choose one for both.`,
        };
      }
      return { ...row, ...chosen(options, titles) };
    },
    async save(host, value) {
      writeModelSetting(
        host.pi.agentDir,
        [AUTO_NAME_FILE, SUGGESTIONS_FILE],
        value === AUTOMATIC ? undefined : (value as string),
      );
    },
  },
  agentToolJob(
    "imageGeneration",
    "image",
    "Image Generation",
    "Image models agents can call. Each call names its model; there is no default.",
  ),
  agentToolJob(
    "classifier",
    "classifier",
    "Classifier",
    "Classifier models agents can call. Each call names its model; there is no default.",
  ),
];

// ─── Shown in Picker: Pi's `enabledModels` ───

function enabledPatterns(patterns: readonly string[] | undefined): string[] {
  return (patterns ?? []).map((pattern) => pattern.trim()).filter(Boolean);
}

function matchesPattern(model: ModelInfo, pattern: string): boolean {
  return modelMatchesEnabledPattern(
    { canonicalId: model.id, modelId: providerModelId(model) },
    pattern,
  );
}

function sameList(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((item, index) => item === b[index]);
}

/**
 * `enabledModels` edited to select exactly `selected` of the `connected` models, or undefined to
 * remove it when nothing is selected. A pattern is kept as written (glob and thinking suffix
 * included) when it matches no connected model or only selected ones. A pattern that matches a
 * deselected model is replaced, at its position, by the selected models it covered that no
 * earlier entry covers, with its thinking suffix: Pi takes the first matching entry's thinking
 * level. A selected model no entry covers is added by id.
 */
export function editEnabledModels(
  patterns: readonly string[],
  connected: readonly ModelInfo[],
  selected: readonly string[],
): string[] | undefined {
  if (selected.length === 0) return undefined;
  const chosen = new Set(selected);
  const covered = (pattern: string): ModelInfo[] =>
    connected.filter((model) => matchesPattern(model, pattern));
  const kept = patterns.filter((pattern) =>
    covered(pattern).every((model) => chosen.has(model.id)),
  );
  const isKept = new Set(kept);
  // Models matched by an entry already in `next`.
  const coveredSoFar = new Set<string>();
  const next: string[] = [];
  const add = (entry: string): void => {
    if (!next.includes(entry)) next.push(entry);
  };
  for (const pattern of patterns) {
    if (isKept.has(pattern)) {
      next.push(pattern);
      for (const model of covered(pattern)) coveredSoFar.add(model.id);
      continue;
    }
    const { thinkingLevel } = stripModelThinkingLevel(pattern);
    for (const model of covered(pattern)) {
      if (!chosen.has(model.id) || coveredSoFar.has(model.id)) continue;
      coveredSoFar.add(model.id);
      add(thinkingLevel ? `${model.id}:${thinkingLevel}` : model.id);
    }
  }
  for (const id of selected) {
    if (coveredSoFar.has(id)) continue;
    coveredSoFar.add(id);
    add(id);
  }
  return next;
}

async function buildJob(definition: ModelJobDefinition, reads: JobReads): Promise<ModelJob> {
  const row = await definition.build(reads);
  return { id: definition.id, ...row, writable: definition.save !== undefined };
}

/** `GET /model-jobs`. */
export async function listModelJobs(host: ModelJobsHost): Promise<ModelJobsResponse> {
  const reads = new JobReads(host);
  const jobs = await Promise.all(MODEL_JOBS.map((definition) => buildJob(definition, reads)));
  const sections: ModelJobSection[] = [];
  for (const section of MODEL_JOB_SECTIONS) {
    const inSection = jobs.filter((_, index) => MODEL_JOBS[index].section === section.id);
    if (inSection.length > 0) sections.push({ ...section, jobs: inSection });
  }
  return { sections };
}

/** `value` when it is one of `job`'s options (a list of them for `multi`); refuses anything else. */
function acceptedValue(job: ModelJob, value: unknown): string | string[] {
  const allowed = new Set(job.options.map((option) => option.value));
  const refuse = (choice: string): HttpStatusError =>
    new HttpStatusError(
      409,
      `"${choice}" is not one of the choices for ${job.title}. Only the listed options, from connected providers, can be saved.`,
    );
  if (job.kind === "multi") {
    if (!Array.isArray(value) || !value.every((item) => typeof item === "string")) {
      throw new HttpStatusError(400, "Request body must be exactly { value: string[] }");
    }
    const unique = [...new Set(value as string[])];
    const outside = unique.find((item) => !allowed.has(item));
    if (outside !== undefined) throw refuse(outside);
    return unique;
  }
  if (typeof value !== "string") {
    throw new HttpStatusError(400, "Request body must be exactly { value: string }");
  }
  if (!allowed.has(value)) throw refuse(value);
  return value;
}

/**
 * `PUT /model-jobs/{id}`: checks `value` against the job's options as they are now, saves it to
 * the job's home file, then answers the job as `refresh` leaves it.
 */
export async function saveModelJob(
  host: ModelJobsHost,
  id: string,
  value: unknown,
  refresh: () => Promise<void>,
): Promise<ModelJob> {
  const definition = MODEL_JOBS.find((candidate) => candidate.id === id);
  if (!definition) throw new HttpStatusError(404, `No model job "${id}"`);
  const job = await buildJob(definition, new JobReads(host));
  if (!definition.save) throw new HttpStatusError(409, `${job.title} cannot be changed here.`);
  const accepted = acceptedValue(job, value);
  // A single choice already held writes nothing; a `multi` save edits its list and skips an
  // unchanged one itself.
  if (accepted === job.value) return job;
  await definition.save(host, accepted);
  await refresh();
  return buildJob(definition, new JobReads(host));
}
