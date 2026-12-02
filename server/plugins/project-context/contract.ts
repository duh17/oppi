import { defineDoc } from "@earendil-works/pi-durable";

/**
 * The base prompt sections stored once when a conversation is configured, matching classic Pi's
 * top-of-prompt order (`preamble`, `tools`, `rules`, `docs`). `tools`, `rules`, and `docs` already
 * carry their XML tags from Pi's builder so they render with `tag: false`.
 */
export const BASE_PROMPT_SECTIONS = [
  { key: "preamble", field: "preamble", tag: false },
  { key: "tools", field: "tools", tag: false },
  { key: "rules", field: "rules", tag: false },
  { key: "docs", field: "docs", tag: false },
] as const;

export type BasePromptField = (typeof BASE_PROMPT_SECTIONS)[number]["field"];

/**
 * The `project-context` sections synced on attach and reload, in prompt order: each section's key,
 * the `ProjectContextDoc` field holding its body (unset omits the section), and whether it renders
 * tagged.
 *
 * - `oppi_append`: Oppi's appends to the system prompt, in the order `oppiAppendSystemPrompt`
 *   gives them (the docs hint, the `oppi` CLI hint, the workspace prompt, the Mobile Output
 *   Guide), untagged as a classic session appends them.
 * - `project_context`: the AGENTS files.
 * - `skills`: the model-visible Skills.
 */
export const PROJECT_CONTEXT_SECTIONS = [
  { key: "oppi_append", field: "oppiAppend", tag: false },
  { key: "project_context", field: "projectContext", tag: true },
  { key: "skills", field: "skills", tag: true },
] as const;

export type ProjectContextField = (typeof PROJECT_CONTEXT_SECTIONS)[number]["field"];
export type ProjectContextDocField = BasePromptField | ProjectContextField;

/**
 * The rendered base prompt and `project-context` sections of a conversation. Base prompt fields are
 * written when the conversation is configured; synced project-context fields are updated on attach
 * and reload. Shared by server and plugin, so it imports nothing from `oppi/v1`.
 */
export const ProjectContextDoc = defineDoc<Partial<Record<ProjectContextDocField, string>>>({
  kind: "oppi.project-context",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({}),
  // Written only when a section changes.
  checkpointWhen: () => false,
});
