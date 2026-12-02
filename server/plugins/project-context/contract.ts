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
 * The immutable base prompt sections of a conversation, written at creation/spawn and carried
 * across forks (`fork: "current"`). Kept separate from `ProjectContextDoc` so existing
 * conversations' `oppi.project-context` document semantics (`fork: "initial"`) stay unchanged.
 */
export const BasePromptDoc = defineDoc<Partial<Record<BasePromptField, string>>>({
  kind: "oppi.base-prompt",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({}),
  checkpointWhen: () => false,
});

/**
 * The `project-context` sections synced on attach and reload, in prompt order: each section's key,
 * the `ProjectContextDoc` field holding its body (unset omits the section), and whether it renders
 * tagged.
 *
 * - `project_context`: the AGENTS files.
 * - `skills`: the model-visible Skills.
 * - `oppi_append`: Oppi's appends to the system prompt, in the order `oppiAppendSystemPrompt`
 *   gives them (the docs hint, the `oppi` CLI hint, the workspace prompt, the Mobile Output
 *   Guide), wrapped in `<oppi_append>` so every top-level section uses consistent XML framing.
 */
export const PROJECT_CONTEXT_SECTIONS = [
  { key: "project_context", field: "projectContext", tag: true },
  { key: "skills", field: "skills", tag: true },
  { key: "oppi_append", field: "oppiAppend", tag: true },
] as const;

export type ProjectContextField = (typeof PROJECT_CONTEXT_SECTIONS)[number]["field"];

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
