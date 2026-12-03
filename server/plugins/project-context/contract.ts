import { defineDoc } from "@earendil-works/pi-durable";

/**
 * The `project-context` plugin's sections in prompt order: each section's key, the document
 * holding its body (`base`: `BasePromptDoc`, `context`: `ProjectContextDoc`; unset omits the
 * section), and whether it renders tagged. The order is one hierarchy, from the most general text
 * to the most specific:
 *
 * - `preamble`, `tools`, `rules`, `docs`: Pi's base prompt (or `SYSTEM.md`, or a `replace`
 *   Agent's text). `tools`, `rules`, and `docs` already carry their XML tags from Pi's builder.
 * - `project_context`: the AGENTS files, global first.
 * - `addendum`: `APPEND_SYSTEM.md` and the saved Agent's appended instructions, as classic Pi
 *   names that text.
 * - `skills`: the model-visible Skills.
 * - `oppi_append`: Oppi's appends to the system prompt, in the order `oppiAppendSystemPrompt`
 *   gives them (the docs hint, the `oppi` CLI hint, the workspace prompt, the Mobile Output
 *   Guide).
 *
 * Other extensions' guideline sections follow, and the conversation's `instructions` close the
 * prompt with its working directory (`runtimeInstructions`).
 */
export const PROMPT_SECTIONS = [
  { key: "preamble", doc: "base", field: "preamble", tag: false },
  { key: "tools", doc: "base", field: "tools", tag: false },
  { key: "rules", doc: "base", field: "rules", tag: false },
  { key: "docs", doc: "base", field: "docs", tag: false },
  { key: "project_context", doc: "context", field: "projectContext", tag: true },
  { key: "addendum", doc: "base", field: "addendum", tag: true },
  { key: "skills", doc: "context", field: "skills", tag: true },
  { key: "oppi_append", doc: "context", field: "oppiAppend", tag: true },
] as const;

type PromptSection = (typeof PROMPT_SECTIONS)[number];

export type BasePromptField = Extract<PromptSection, { doc: "base" }>["field"];
export type ProjectContextField = Extract<PromptSection, { doc: "context" }>["field"];

/** `BasePromptDoc`'s fields. */
export const BASE_PROMPT_FIELDS = PROMPT_SECTIONS.flatMap((section) =>
  section.doc === "base" ? [section.field] : [],
);
/** `ProjectContextDoc`'s fields. */
export const PROJECT_CONTEXT_FIELDS = PROMPT_SECTIONS.flatMap((section) =>
  section.doc === "context" ? [section.field] : [],
);

/** A conversation's base prompt and addendum, as `BasePromptDoc` stores them. */
export type BasePrompt = Partial<Record<BasePromptField, string>>;

/**
 * The base prompt and addendum of a conversation, written once when it is created, spawned, or
 * laid out again from an older layout (`convergePromptLayout`), and carried across forks
 * (`fork: "current"`). Kept separate from `ProjectContextDoc` so existing conversations'
 * `oppi.project-context` document semantics (`fork: "initial"`) stay unchanged.
 */
export const BasePromptDoc = defineDoc<BasePrompt>({
  kind: "oppi.base-prompt",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({}),
  checkpointWhen: () => false,
});

/**
 * The rendered `project-context` sections of a conversation. The server writes it when a session
 * attaches or reloads; the plugin reads it. Shared by both, so it imports nothing from `oppi/v1`,
 * which only the plugin host resolves.
 */
export const ProjectContextDoc = defineDoc<Partial<Record<ProjectContextField, string>>>({
  kind: "oppi.project-context",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({}),
  // Written only when a section changes.
  checkpointWhen: () => false,
});
