/**
 * The Context panel's prompt rows: a session's system prompt, one row per section in prompt
 * order, each with where it comes from, which the panel lists under what adds it. The stats (`contextComposition.promptSections`) carry a
 * row's key, size and source; its text is read on demand (`get_prompt_section`), so the stats stay
 * light. A session without an Agent shows what it got: Pi's prompt, the user's Pi settings, the
 * workspace, and the plugins and servers it selected.
 *
 * A provider an extension streams itself rewrites the prompt where Oppi cannot see it. Such an
 * extension reports what it sends through `EXTENSION_PROVIDER_PROMPT_CHANNEL`, and the reported
 * sections stand in for the rows Pi built: they are the prompt the model got, in wire order.
 */
import { randomUUID } from "node:crypto";

import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import type { EventBus, ModelRuntime } from "@earendil-works/pi-coding-agent";

import { DURABLE_MCP_EXTENSION_PREFIX } from "./durable-mcp.js";
import { asRecord } from "./json-shape.js";
import type { OppiAppend } from "./oppi-docs.js";

export type PromptSectionSourceKind =
  | "pi"
  | "oppi"
  | "plugin"
  | "mcp"
  | "skills"
  | "agents"
  | "agent"
  | "workspace"
  | "extensions"
  | "provider";

export interface PromptSectionSource {
  kind: PromptSectionSourceKind;
  /** The plugin's extension, the Agent, Oppi's text, the provider; empty when the kind says it all. */
  name: string;
}

/**
 * The panel group a reported section belongs to: the panel lists it beside the sections that add
 * that part of the prompt, not all of them under the provider's. `base` is the base prompt, where a
 * provider's rewrite of Pi's own text goes.
 */
export type PromptSectionGroup = "base" | "oppi" | "agents" | "skills" | "extensions";

const PROMPT_SECTION_GROUPS: ReadonlySet<string> = new Set([
  "base",
  "oppi",
  "agents",
  "skills",
  "extensions",
]);

/** One prompt row, as the stats send it. */
export interface PromptSectionSnapshot {
  key: string;
  /**
   * Characters of its text. An `extensions` row's is what extensions' edits added (negative when
   * they cut). None for a `provider` row that says the provider's extension rewrote the prompt
   * without reporting what it sent.
   */
  chars?: number;
  /** The panel group a provider's reported row belongs to; absent on every other row. */
  group?: PromptSectionGroup;
  source: PromptSectionSource;
}

/** A row with its text, which only `get_prompt_section` sends. */
export interface PromptSection extends PromptSectionSnapshot {
  text?: string;
}

/** A piece of a section that joins several texts, as `splitJoined` matches it. */
export interface PromptPart {
  name: string;
  text: string;
  source: PromptSectionSource;
}

/** Where a classic session's `preamble` and `addendum` come from, kept by its backend. */
export interface ClassicPromptSources {
  preamble: PromptSectionSource;
  /** What Pi joins into `addendum`, in order, as the loader last built it. */
  appends: PromptPart[];
}

function row(
  key: string,
  text: string,
  source: PromptSectionSource,
  group?: PromptSectionGroup,
): PromptSection {
  return { key, chars: text.length, ...(group === undefined ? {} : { group }), source, text };
}

export function promptSectionSnapshots(
  sections: readonly PromptSection[],
): PromptSectionSnapshot[] {
  return sections.map(({ key, chars, group, source }) => ({
    key,
    ...(chars === undefined ? {} : { chars }),
    ...(group === undefined ? {} : { group }),
    source,
  }));
}

/** The row `key`'s text; fails for a key the session has no text for. */
export function promptSectionText(
  sections: readonly PromptSection[],
  key: string,
): { key: string; text: string } {
  const text = sections.find((section) => section.key === key)?.text;
  if (text === undefined) throw new Error(`This session's prompt has no section "${key}"`);
  return { key, text };
}

const OPPI_APPEND_NAMES: Record<OppiAppend["part"], string> = {
  "host-tools": "Host tools",
  "docs-hint": "Oppi Docs Hint",
  "cli-hint": "Oppi CLI Hint",
  workspace: "",
  "output-guide": "Mobile Output Guide",
};

/** One of Oppi's appends as a part: the workspace prompt is the workspace's, the rest Oppi's texts. */
function oppiAppendPart(append: OppiAppend): PromptPart {
  return {
    name: append.part,
    text: append.text,
    source: {
      kind: append.part === "workspace" ? "workspace" : "oppi",
      name: OPPI_APPEND_NAMES[append.part],
    },
  };
}

/**
 * A section that joins `parts` with blank lines (Pi's classic appends, the durable `oppi_append`
 * section), as one row per part named `<key>/<part>`. When the text is not exactly that join, tag
 * included (a setting changed since the section was sent), it stays one row of `whole`'s.
 *
 * The rows' texts joined with blank lines are the section's text, as the panel's Whole prompt joins
 * them: a tagged section's first part carries its opening tag line and its last part the closing.
 */
function splitJoined(
  key: string,
  text: string,
  parts: readonly PromptPart[],
  whole: PromptSectionSource,
): PromptSection[] {
  const joined = parts.map((part) => part.text).join("\n\n");
  const keys = parts.map((part) => `${key}/${part.name}`);
  const [open, close] = [`<${key}>\n`, `\n</${key}>`];
  const tagged = text === `${open}${joined}${close}`;
  if (parts.length === 0 || !(tagged || text === joined) || new Set(keys).size !== keys.length)
    return [row(key, text, whole)];
  const last = parts.length - 1;
  return parts.map((part, index) =>
    row(
      `${key}/${part.name}`,
      tagged ? `${index === 0 ? open : ""}${part.text}${index === last ? close : ""}` : part.text,
      part.source,
    ),
  );
}

/**
 * The channel an extension emits on, as it loads, to say what prompt the provider it streams
 * really sends (`ProviderPromptReporter`).
 */
export const EXTENSION_PROVIDER_PROMPT_CHANNEL = "oppi:provider-prompt:v1";

/** One section of the prompt an extension sends a provider, as that extension reports it. */
export interface ExtensionPromptSection {
  /** The row's name in the panel; unique within one report. */
  key: string;
  /**
   * The panel group it belongs to, so the panel lists it with the sections that add that part of the
   * prompt: `agents`, `skills`, `oppi` and `extensions` join those groups, and everything else, the
   * base prompt included, is `base`. Absent is `base`.
   */
  group?: PromptSectionGroup;
  /** Where the text comes from, in a word or two (`AGENTS`, `skills`); the extension's name when absent. */
  source?: string;
  text: string;
}

/**
 * A provider whose requests an extension streams itself, declared through
 * `EXTENSION_PROVIDER_PROMPT_CHANNEL`. The extension's stream code keeps the sections of the last
 * request it sent; `sections` reads them, paying nothing per request beyond that assignment.
 */
export interface ProviderPromptReporter {
  /** The provider this extension registered with its own `streamSimple`. */
  providerId: string;
  /** What the panel calls the extension; its provider id when the declaration names none. */
  name: string;
  /**
   * The last request's sections in wire order, or nothing before the extension sent one. Called
   * when a client reads the session's prompt: read a value kept by the stream code, do no work.
   */
  sections(sessionId: string | undefined): readonly ExtensionPromptSection[] | null | undefined;
}

/** Rows one report may hold: a prompt laid out in tiers, not one row per token. */
const MAX_REPORTED_SECTIONS = 64;

/** A provider id, as Oppi and Pi namespace them. */
const PROVIDER_ID = /^[a-z0-9][a-z0-9._-]{0,79}$/;

/** A string a row or a declaration shows, bounded so one row cannot become a page. */
function boundedText(value: unknown, max = 80): string | undefined {
  return typeof value === "string" && value.trim() !== "" && value.length <= max
    ? value
    : undefined;
}

/** Rebuild a declaration an extension emitted, or nothing when it is not one Oppi can call. */
export function parseProviderPromptReporter(value: unknown): ProviderPromptReporter | undefined {
  try {
    const declaration = asRecord(value);
    const providerId = declaration?.providerId;
    const sections = declaration?.sections;
    if (typeof providerId !== "string" || !PROVIDER_ID.test(providerId)) return undefined;
    if (typeof sections !== "function") return undefined;
    return {
      providerId,
      name: boundedText(declaration?.name) ?? providerId,
      sections: sections.bind(value) as ProviderPromptReporter["sections"],
    };
  } catch {
    // A throwing getter is an invalid declaration, not a failed read.
    return undefined;
  }
}

/**
 * What a declaration belongs to: one classic session's extension load, or the server's provider
 * catalog. A reload replaces its own load's declaration and leaves other sessions', which is what
 * actually goes stale; the same extension in two sessions keeps one each.
 */
export interface ProviderPromptSource {
  /** Stable for the life of the load that emitted it. */
  readonly id: string;
}

interface DeclaredProviderPrompt {
  reporter: ProviderPromptReporter;
  source: ProviderPromptSource;
}

/**
 * The reporters extensions declared in this server process, by provider id, newest first. A session
 * reads the first declaration whose reporter has rows for it, so two sessions streaming one
 * provider each see their own.
 */
const reporters = new Map<string, DeclaredProviderPrompt[]>();

/** Declarations one provider keeps: one per live load, plus room for the catalog's. */
const MAX_DECLARATIONS_PER_PROVIDER = 16;

/** A source no load reuses: one per extension load (a session's runtime, a catalog sync). */
export function providerPromptSource(id: string = randomUUID()): ProviderPromptSource {
  return { id };
}

/** Forget a load's declarations: its runtime is gone, so its report can never arrive again. */
export function dropProviderPromptSource(source: ProviderPromptSource): void {
  for (const [providerId, declarations] of reporters) {
    const kept = declarations.filter((each) => each.source !== source);
    if (kept.length === 0) reporters.delete(providerId);
    else reporters.set(providerId, kept);
  }
}

/**
 * Keep a declaration for its provider, newest first. A later declaration from the same load is that
 * load reloading its extension, so the earlier one goes; another load's stays.
 */
export function declareProviderPromptReporter(
  reporter: ProviderPromptReporter,
  source: ProviderPromptSource = providerPromptSource(),
): void {
  const kept = (reporters.get(reporter.providerId) ?? []).filter((each) => each.source !== source);
  reporters.set(
    reporter.providerId,
    [{ reporter, source }, ...kept].slice(0, MAX_DECLARATIONS_PER_PROVIDER),
  );
}

/**
 * Listen on the bus one load's extensions load on for the reporters they declare, and hand back the
 * source to forget when that load is gone.
 */
export function trackProviderPromptReporters(bus: Pick<EventBus, "on">): ProviderPromptSource {
  const source = providerPromptSource();
  bus.on(EXTENSION_PROVIDER_PROMPT_CHANNEL, (data) => {
    const reporter = parseProviderPromptReporter(data);
    if (reporter) declareProviderPromptReporter(reporter, source);
  });
  return source;
}

/**
 * A report as rows: nothing when the extension has sent no request yet (or its rows are unusable),
 * which reads as the same not-reported row. The rows are the extension's own, so they are rebuilt
 * into Oppi's shape and never forwarded as sent.
 */
function reportedSections(value: unknown): ExtensionPromptSection[] | undefined {
  if (!Array.isArray(value) || value.length === 0 || value.length > MAX_REPORTED_SECTIONS)
    return undefined;
  const keys = new Set<string>();
  const sections: ExtensionPromptSection[] = [];
  for (const item of value) {
    const section = asRecord(item);
    const key = boundedText(section?.key, 120);
    const text = section?.text;
    const source = section?.source === undefined ? undefined : boundedText(section.source, 120);
    const group = section?.group === undefined ? "base" : section.group;
    if (key === undefined || keys.has(key) || typeof text !== "string") return undefined;
    if (section?.source !== undefined && source === undefined) return undefined;
    if (typeof group !== "string" || !PROMPT_SECTION_GROUPS.has(group)) return undefined;
    keys.add(key);
    sections.push({
      key,
      group: group as PromptSectionGroup,
      ...(source === undefined ? {} : { source }),
      text,
    });
  }
  return sections;
}

/** What `read` reports, or nothing when the extension's own code throws. */
function safeReport<T>(read: () => T): T | undefined {
  try {
    return read();
  } catch {
    // A reporter that throws what it cannot report shows the not-reported row, never a failed read.
    return undefined;
  }
}

/**
 * The rows of a provider that streams requests itself: the sections the extension reports, in wire
 * order, else one row saying the prompt was rewritten and not reported. `replacesPrompt` marks the
 * reported rows as the whole prompt the model got, so Pi's sections are not listed beside them.
 */
export function providerPromptSections(input: {
  models: Pick<ModelRuntime, "getRegisteredProviderConfig">;
  provider: string | undefined;
  /** The session's Pi identity, the one the provider's stream code sees as `sessionId`. */
  sessionId: string | undefined;
}): { sections: PromptSection[]; replacesPrompt: boolean; chars?: number } {
  const provider = input.provider;
  if (provider === undefined) return { sections: [], replacesPrompt: false };
  if (input.models.getRegisteredProviderConfig(provider)?.streamSimple === undefined)
    return { sections: [], replacesPrompt: false };
  const declared = reporters.get(provider) ?? [];
  for (const { reporter } of declared) {
    const reported = safeReport(() => reportedSections(reporter.sections(input.sessionId)));
    if (reported === undefined) continue;
    return {
      sections: reported.map((section) =>
        row(
          section.key,
          section.text,
          { kind: "provider", name: section.source ?? reporter.name },
          section.group ?? "base",
        ),
      ),
      replacesPrompt: true,
      chars: reported.reduce((total, section) => total + section.text.length, 0),
    };
  }
  // Nothing reported for this session yet. Name the extension only when one load declared one;
  // with several, Oppi cannot tell which one streams this session, so it names the provider.
  const name =
    declared.length === 1 ? (declared[0] as DeclaredProviderPrompt).reporter.name : provider;
  return {
    sections: [{ key: "provider-overlay", source: { kind: "provider", name } }],
    replacesPrompt: false,
  };
}

/**
 * The session's prompt rows, with what a provider that streams itself reports standing in for Pi's
 * sections: the prompt the model got, not the one Pi built before the provider rewrote it.
 */
export function providerPromptRows(
  built: readonly PromptSection[],
  provider: { sections: PromptSection[]; replacesPrompt: boolean },
): PromptSection[] {
  return provider.replacesPrompt ? provider.sections : [...built, ...provider.sections];
}

/**
 * A durable session's rows: its replayed `pi.system` sections, each attributed to the extension
 * that declares its key. The `project-context` plugin's sections are Pi's base prompt (or a
 * `replace` Agent's), the AGENTS files, the `addendum` (Pi's `APPEND_SYSTEM.md`, then the Agent's
 * text; one row each), the Skills, and Oppi's appends (one row each); `instructions` name the
 * working directory.
 */
export function durablePromptSections(input: {
  /** The replayed sections, in prompt order; Pi's replay holds no `null` (removed) ones. */
  sections: Readonly<Record<string, string | null>>;
  extensions: readonly { name: string; sections?: readonly { key: string }[] }[];
  appends: readonly OppiAppend[];
  /** What the `addendum` joins, in order (`addendumParts`, without Oppi's appends). */
  addendum: readonly PromptPart[];
  agentName?: string;
  replacePrompt?: boolean;
}): PromptSection[] {
  const owners = new Map<string, string>();
  for (const extension of input.extensions)
    for (const section of extension.sections ?? [])
      if (!owners.has(section.key)) owners.set(section.key, extension.name);
  return Object.entries(input.sections).flatMap(([key, text]) => {
    if (text === null) return [];
    switch (key) {
      case "preamble":
        return [
          row(
            key,
            text,
            input.replacePrompt && input.agentName
              ? { kind: "agent", name: input.agentName }
              : { kind: "pi", name: "" },
          ),
        ];
      case "tools":
      case "rules":
      case "docs":
      case "instructions":
        return [row(key, text, { kind: "pi", name: "" })];
      case "addendum":
        // Sent before its parts last changed, it stays one row: the Agent's when it appends text.
        return splitJoined(
          key,
          text,
          input.addendum,
          input.addendum.find((part) => part.source.kind === "agent")?.source ?? {
            kind: "pi",
            name: "APPEND_SYSTEM.md",
          },
        );
      case "oppi_append":
        return splitJoined(key, text, input.appends.map(oppiAppendPart), {
          kind: "oppi",
          name: "",
        });
      case "project_context":
        return [row(key, text, { kind: "agents", name: "" })];
      case "skills":
        return [row(key, text, { kind: "skills", name: "" })];
    }
    const owner = owners.get(key) ?? "";
    if (owner === CODEMODE_TOOL_NAME) return [row(key, text, { kind: "pi", name: owner })];
    if (owner.startsWith(DURABLE_MCP_EXTENSION_PREFIX))
      return [row(key, text, { kind: "mcp", name: "" })];
    return [row(key, text, { kind: "plugin", name: owner })];
  });
}

/**
 * A classic session's rows: the sections Pi builds (`buildSystemPromptSections`), with its
 * `addendum` split into the appends it joins. A `before_agent_start` handler edits the prompt per
 * run, after those are built, so its edits show as one `extensions` row: the size it added, and
 * as text the prompt the model last got. Between a `/reload` that changed the prompt and the
 * next request, that row also shows the change the next request sends.
 */
export function classicPromptSections(input: {
  /** Pi's sections, in prompt order, before any extension edits. */
  sections: Readonly<Record<string, string>>;
  /** `sections` rendered as the transcript renders them. */
  text: string;
  /** The prompt the transcript last recorded; none before the first request. */
  recorded: string | undefined;
  preamble: PromptSectionSource;
  /** What Pi joins into `addendum`, in order. */
  appends: readonly PromptPart[];
}): PromptSection[] {
  const rows = Object.entries(input.sections).flatMap(([key, text]) => {
    switch (key) {
      case "preamble":
        return [row(key, text, input.preamble)];
      case "addendum":
        return splitJoined(key, text, input.appends, { kind: "oppi", name: "" });
      case "project_context":
        return [row(key, text, { kind: "agents", name: "" })];
      case "skills":
        return [row(key, text, { kind: "skills", name: "" })];
      default:
        return [row(key, text, { kind: "pi", name: "" })];
    }
  });
  if (input.recorded === undefined || input.recorded === input.text) return rows;
  return [
    ...rows,
    {
      key: "before_agent_start",
      chars: input.recorded.length - input.text.length,
      source: { kind: "extensions", name: "" },
      text: input.recorded,
    },
  ];
}

/**
 * The parts of a session's `addendum`, in the order they join: `APPEND_SYSTEM.md`, the saved
 * Agent's text, then Oppi's appends. Pi places a classic session's whole `addendum` itself, after
 * `docs` and before `project_context`; a durable session's holds no Oppi appends, which follow it
 * as `oppi_append`.
 */
export function addendumParts(input: {
  /** Pi's discovered `APPEND_SYSTEM.md` texts. */
  base: readonly string[];
  oppi: readonly OppiAppend[];
  /** The saved Agent's appended instructions, and its name. */
  agent?: { name: string; text: string };
}): PromptPart[] {
  return [
    ...input.base.map((text) => ({
      name: "APPEND_SYSTEM.md",
      text,
      source: { kind: "pi" as const, name: "APPEND_SYSTEM.md" },
    })),
    ...(input.agent
      ? [
          {
            name: "agent",
            text: input.agent.text,
            source: { kind: "agent" as const, name: input.agent.name },
          },
        ]
      : []),
    ...input.oppi.map(oppiAppendPart),
  ];
}
