/**
 * The Context panel's prompt rows: a session's system prompt, one row per section in prompt
 * order, each with where it comes from, which the panel lists under what adds it. The stats (`contextComposition.promptSections`) carry a
 * row's key, size and source; its text is read on demand (`get_prompt_section`), so the stats stay
 * light. A session without an Agent shows what it got: Pi's prompt, the user's Pi settings, the
 * workspace, and the plugins and servers it selected.
 */
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";

import { DURABLE_MCP_EXTENSION_PREFIX } from "./durable-mcp.js";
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

/** One prompt row, as the stats send it. */
export interface PromptSectionSnapshot {
  key: string;
  /**
   * Characters of its text. An `extensions` row's is what extensions' edits added (negative when
   * they cut). None for a `provider` overlay, which rewrites the prompt where Oppi cannot see it.
   */
  chars?: number;
  source: PromptSectionSource;
}

/** A row with its text, which only `get_prompt_section` sends. */
export interface PromptSection extends PromptSectionSnapshot {
  text?: string;
}

/** A piece of a section that joins several texts, as `splitJoined` matches it. */
interface PromptPart {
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

function row(key: string, text: string, source: PromptSectionSource): PromptSection {
  return { key, chars: text.length, source, text };
}

export function promptSectionSnapshots(
  sections: readonly PromptSection[],
): PromptSectionSnapshot[] {
  return sections.map(({ key, chars, source }) =>
    chars === undefined ? { key, source } : { key, chars, source },
  );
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
 * The provider of the session's model when an extension registered it with its own request code
 * (a provider overlay): that code may rewrite the prompt on its way out, and Oppi never sees what
 * it sends.
 */
export function providerOverlay(
  models: Pick<ModelRuntime, "getRegisteredProviderConfig">,
  provider: string | undefined,
): PromptSection[] {
  if (!provider || models.getRegisteredProviderConfig(provider)?.streamSimple === undefined)
    return [];
  return [{ key: "provider-overlay", source: { kind: "provider", name: provider } }];
}

/**
 * A durable session's rows: its replayed `pi.system` sections, each attributed to the extension
 * that declares its key. The `project-context` plugin's sections are Oppi's appends (one row
 * each), the AGENTS files and the Skills; `instructions` is the Agent's, or Pi's base prompt.
 */
export function durablePromptSections(input: {
  /** The replayed sections, in prompt order; Pi's replay holds no `null` (removed) ones. */
  sections: Readonly<Record<string, string | null>>;
  extensions: readonly { name: string; sections?: readonly { key: string }[] }[];
  appends: readonly OppiAppend[];
  agentName?: string;
}): PromptSection[] {
  const owners = new Map<string, string>();
  for (const extension of input.extensions)
    for (const section of extension.sections ?? [])
      if (!owners.has(section.key)) owners.set(section.key, extension.name);
  return Object.entries(input.sections).flatMap(([key, text]) => {
    if (text === null) return [];
    switch (key) {
      case "instructions":
        return [
          row(
            key,
            text,
            input.agentName ? { kind: "agent", name: input.agentName } : { kind: "pi", name: "" },
          ),
        ];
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

/** The parts of a classic session's `addendum`, as `classicPromptSections` takes them. */
export function classicAppendParts(input: {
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
    ...input.oppi.map(oppiAppendPart),
    ...(input.agent
      ? [
          {
            name: "agent",
            text: input.agent.text,
            source: { kind: "agent" as const, name: input.agent.name },
          },
        ]
      : []),
  ];
}
