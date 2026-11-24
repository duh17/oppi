import { existsSync, readFileSync, rmSync } from "node:fs";
import { isAbsolute, join } from "node:path";

import { OPPI_CLI_SYSTEM_PROMPT_HINT } from "./oppi-cli-prompt.js";
import { buildOppiSystemPromptAppend, MOBILE_OUTPUT_GUIDE } from "./oppi-docs.js";

/**
 * The texts Oppi adds to a session's prompt, each the owner's to change: Oppi's default until a
 * file in the data directory (`prompts/<name>.md`) replaces it, as `SYSTEM.md` replaces Pi's
 * prompt. The editor writes the file through `/files/current?origin=oppi`, which this allowlist
 * bounds; Reset deletes it. Whether a session gets a text is its setting's (`mobileOutputGuide`,
 * `oppiDocsPrompt`, `oppiCliPrompt`), not this file's.
 */
export const OPPI_PROMPT_TEXT_NAMES = ["output-guide", "docs-hint", "cli-hint"] as const;
export type OppiPromptTextName = (typeof OPPI_PROMPT_TEXT_NAMES)[number];

/** The folder of the data directory the texts live in. */
export const OPPI_PROMPTS_DIRECTORY = "prompts";

/** One text as sessions get it now. */
export interface OppiPromptText {
  name: OppiPromptTextName;
  /** Data-directory-relative. */
  path: string;
  source: "default" | "file";
  content: string;
}

export function isOppiPromptTextName(name: string): name is OppiPromptTextName {
  return (OPPI_PROMPT_TEXT_NAMES as readonly string[]).includes(name);
}

function relativePath(name: OppiPromptTextName): string {
  return `${OPPI_PROMPTS_DIRECTORY}/${name}.md`;
}

/** Oppi's own text for `name`; the docs hint is empty where the server has no docs folder. */
function defaultText(name: OppiPromptTextName): string {
  switch (name) {
    case "output-guide":
      return MOBILE_OUTPUT_GUIDE;
    case "docs-hint":
      return buildOppiSystemPromptAppend() ?? "";
    case "cli-hint":
      return OPPI_CLI_SYSTEM_PROMPT_HINT;
  }
}

/** The text sessions get for `name`: the owner's file, else Oppi's default. */
export function readOppiPromptText(dataDir: string, name: OppiPromptTextName): OppiPromptText {
  const path = relativePath(name);
  const file = join(dataDir, path);
  if (existsSync(file))
    return {
      name,
      path,
      source: "file",
      content: readFileSync(file, "utf8").replace(/^\uFEFF/, ""),
    };
  return { name, path, source: "default", content: defaultText(name) };
}

/** Deletes the owner's file for `name`, so sessions get Oppi's default again. */
export function resetOppiPromptText(dataDir: string, name: OppiPromptTextName): OppiPromptText {
  rmSync(join(dataDir, relativePath(name)), { force: true });
  return readOppiPromptText(dataDir, name);
}

/**
 * The allowlist of `origin=oppi`: a data-directory-relative path the editor may read and write,
 * or null. Lexical only; the editor asks again about the canonical path (`allowsCanonical`).
 */
export function oppiPromptEditablePath(requestedPath: string): string | null {
  if (!requestedPath || requestedPath.includes("\0") || isAbsolute(requestedPath)) return null;
  const normalized = requestedPath.replaceAll("\\", "/");
  return OPPI_PROMPT_TEXT_NAMES.some((name) => relativePath(name) === normalized)
    ? normalized
    : null;
}
