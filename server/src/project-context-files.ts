// Pi's AGENTS files as one workspace root presents them. Free of Node: the device runtime bundle
// (clients/apple/PiDeviceKit) runs this module too.

/** One AGENTS file as presented to the model: its path in the session's view, and its text. */
export type ContextFile = { path: string; content: string };

/**
 * Pi's `loadContextFileFromDir` names, in its order: a session that reads only its workspace root
 * (a sandbox, This iPhone) uses the first one it can read.
 */
export const CONTEXT_FILE_NAMES = [
  "AGENTS.override.md",
  "AGENTS.md",
  "AGENTS.MD",
  "CLAUDE.md",
  "CLAUDE.MD",
] as const;

/** Pi's `project_context` section body. */
export function renderProjectContext(contextFiles: readonly ContextFile[]): string | undefined {
  if (contextFiles.length === 0) return undefined;
  return [
    "Project-specific instructions and guidelines:",
    ...contextFiles.map(
      ({ path, content }) =>
        `<project_instructions path="${path}">\n${content}\n</project_instructions>`,
    ),
  ].join("\n\n");
}
