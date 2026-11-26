import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { OPPI_CLI_SYSTEM_PROMPT_HINT } from "./oppi-cli-prompt.js";
import type { ServerConfig } from "./types.js";

const REQUIRED_OPPI_DOCS = [
  "extensions.md",
  "extension-native-ui.md",
  "attachment-rendering.md",
  "server-configuration.md",
] as const;
const OPPI_DOCS_HINT_PREFIX =
  "Oppi documentation (read only when asked about Oppi mobile/runtime behavior):";

export const MOBILE_OUTPUT_GUIDE = [
  "You are running in Oppi: your Markdown renders in a native iPhone/iPad app.",
  "",
  "- Link files or folders the user may want to open, such as files you created, changed, or cite: [[path|label]] or [[path#L12-L18|label]]. Backticked paths, `file.ts:12`, and [[file#Heading]] stay plain text. A wiki target without an extension opens the file, then its `.md` note, then the folder of that name.",
  "- Embed images, audio, video, or USDZ you made or found: ![[path]] or ![alt](path). [[path]] only links. Only local files embed; remote https images load on tap.",
  "- Relative paths resolve from this session's workspace checkout root (its worktree, if any), not the shell's cwd. Paths a subagent, tool, or other session reports are relative to its own checkout or worktree. Use ~/ or absolute paths for those and other files on this machine, including other repos; in a sandbox, use sandbox-visible paths. Check that a file exists (e.g. `test -f`) before you link or embed it.",
  // Every oppi:// link here is a protocol/links.json vector (oppi-docs.test.ts), which Apple's
  // PaneLinkCodecTests decodes, so the guide never teaches a link the app cannot open.
  "- Session link: [label](oppi://session/<full-session-id>); never write history://, agent:// or proc:// links for the user.",
  "- ```mermaid renders only flowchart/graph, sequence, class, state, ER, gantt, pie, timeline, mindmap, xychart, journey, quadrantChart, gitGraph, sankey, and kanban.",
  "- ```geojson or ```topojson renders an interactive map.",
  '- ```vega-lite draws a native chart (Altair `chart.to_json()` works). Data: `data.url` to a workspace CSV/TSV/JSON, or `"data": {"name": "N"}` for a ```csv id=N fence in the same message.',
  "- Inline and display math render, including align, gather, cases, matrices, \\color, \\overset, \\substack, and \\tag. \\newcommand, array, multline, \\cancel, \\not, and \\textbf show as source.",
  "- Inline HTML renders only <b> <strong> <i> <em> <code> <s> <del> <strike> <u> <ins> <sub> <sup> <kbd> <mark> <a href>, <br> (also in table cells), an <hr> line, and hidden <!-- comments -->. Other HTML, footnotes, and callouts show as text.",
  "- Linked CSV, HTML, Org, .mmd, GeoJSON, and PDF files open in rendered viewers.",
  "- Never link, embed, or quote secrets, credentials, or private runtime state.",
].join("\n");

export function buildMobileOutputGuide(): string {
  return MOBILE_OUTPUT_GUIDE;
}

function moduleDir(): string {
  return dirname(fileURLToPath(import.meta.url));
}

function isOppiDocsDir(path: string): boolean {
  return REQUIRED_OPPI_DOCS.every((doc) => existsSync(join(path, doc)));
}

export function getOppiDocsPath(): string | undefined {
  const dir = moduleDir();
  const candidates = [
    // Packaged/bundled server build: server/dist/src/oppi-docs.js -> server/dist/docs/oppi
    resolve(dir, "../docs/oppi"),
    // Source development: server/src/oppi-docs.ts -> docs
    resolve(dir, "../../docs"),
    // Built source checkout without copied docs: server/dist/src/oppi-docs.js -> docs
    resolve(dir, "../../../docs"),
  ];

  return candidates.find(isOppiDocsDir);
}

export function buildOppiSystemPromptAppend(docsPath = getOppiDocsPath()): string | undefined {
  if (!docsPath) {
    return undefined;
  }

  return [
    OPPI_DOCS_HINT_PREFIX,
    `- Docs directory: ${docsPath}`,
    `- Server configuration (ASR, TTS, config CLI): ${join(docsPath, "server-configuration.md")}`,
    `- Extensions: ${join(docsPath, "extensions.md")}`,
    `- Native extension UI: ${join(docsPath, "extension-native-ui.md")}`,
    `- Attachment rendering: ${join(docsPath, "attachment-rendering.md")}`,
    "- When working on Oppi topics, read the relevant docs completely and follow .md cross-references before implementing.",
  ].join("\n");
}

/**
 * Oppi's appends to a session's system prompt, in the one order both engines send them: the docs
 * hint, the `oppi` CLI hint, the workspace prompt, then the Mobile Output Guide. Classic sessions
 * append them through Pi's resource loader; durable sessions render them as one `project-context`
 * section, ahead of their instructions.
 *
 * - The docs and CLI hints reach host sessions only: a sandbox prompt never names host paths, and
 *   an Oppi Control prompt already names both. Both are opt-in (`oppiDocsPrompt`,
 *   `oppiCliPrompt`): only a saved `enabled: true` adds one.
 * - Oppi Control sessions have no workspace prompt.
 * - The guide follows its setting in every managed session, Oppi Control included, but never
 *   after a saved Agent's replacement prompt. A terminal-owned session gets only the workspace
 *   prompt.
 * - A sandbox session that offers host-side tools (an opted-in host extension's) is told first
 *   which of its tools run on the host.
 */
export function oppiAppendSystemPrompt(options: {
  target: "host" | "sandbox" | "control" | "terminal";
  promptHints: Pick<ServerConfig, "oppiDocsPrompt" | "oppiCliPrompt"> | undefined;
  workspacePrompt: string | undefined;
  /** The Mobile Output Guide setting. */
  mobileOutputGuide: boolean;
  /** A saved Agent's instructions replace the system prompt. */
  replace: boolean;
  /** A sandbox session's tools that run on the host, outside its VM. */
  hostTools?: readonly string[];
  /**
   * The text of each of the three, as the owner may have changed it (`oppi-prompt-texts.ts`);
   * Oppi's own text without it.
   */
  promptText?: (name: "output-guide" | "docs-hint" | "cli-hint") => string;
}): string[] {
  const { target, promptHints, workspacePrompt } = options;
  const prompts: string[] = [];
  if (target === "sandbox" && options.hostTools?.length)
    prompts.push(sandboxHostToolsNote(options.hostTools));
  const docs =
    target === "host" && promptHints?.oppiDocsPrompt?.enabled === true
      ? (options.promptText?.("docs-hint") ?? buildOppiSystemPromptAppend())
      : undefined;
  if (docs) prompts.push(docs);
  if (target === "host" && promptHints?.oppiCliPrompt?.enabled === true) {
    const cli = options.promptText?.("cli-hint") ?? OPPI_CLI_SYSTEM_PROMPT_HINT;
    if (cli) prompts.push(cli);
  }
  if (workspacePrompt && target !== "control") prompts.push(workspacePrompt);
  if (options.mobileOutputGuide && target !== "terminal" && !options.replace) {
    const guide = options.promptText?.("output-guide") ?? buildMobileOutputGuide();
    if (guide) prompts.push(guide);
  }
  return prompts;
}

function sandboxHostToolsNote(tools: readonly string[]): string {
  const names = [...new Set(tools)].map((tool) => `\`${tool}\``).join(", ");
  return [
    "## Host tools",
    `These tools run on the server host, outside this sandbox VM: ${names}. The VM's workspace mount and Allowed Hosts do not limit them.`,
  ].join("\n");
}
