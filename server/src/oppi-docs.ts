import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { stableBuildPath } from "./build-paths.js";
import { OPPI_CLI_SYSTEM_PROMPT_HINT } from "./oppi-cli-prompt.js";
import type { ServerConfig } from "./types.js";

const REQUIRED_OPPI_DOCS = ["index.md", "extensions/index.md"] as const;

export const MOBILE_OUTPUT_GUIDE = [
  "You are running in Oppi: your Markdown renders in a native iPhone/iPad app.",
  "",
  "- Link files and folders the user may want to open (ones you made, changed or cite): [[path|label]] or [[path#L12-L18|label]]. Backticked paths, `file.ts:12` and [[file#Heading]] stay plain text. A target without an extension opens the file, then its `.md` note, then the folder.",
  "- Show a local file in place with ![[path]] or ![alt](path): images, audio, video, 3D models (USDZ, USD, STL, OBJ, PLY), CSV/TSV tables and GeoJSON/TopoJSON maps; [[path]] only links. Remote https images load on tap. A file beside the note is `./data/x.csv` for an embed and for a chart's `data.url` alike; `~/…` for anything elsewhere.",
  "- Relative paths resolve from this session's checkout root (its worktree, if any), not the shell's cwd. Use ~/ or absolute paths for anything else, including paths another session, subagent or tool reports; in a sandbox, use sandbox paths. Check that a file exists before you link or embed it.",
  "- Show a live stream of this server in place with ![label](stream:<name>) (`oppi stream list` names them); [label](stream:<name>) only links.",
  // Every oppi:// link here is a protocol/links.json vector (oppi-docs.test.ts), which Apple's
  // PaneLinkCodecTests decodes, so the guide never teaches a link the app cannot open.
  "- Link a session as [label](oppi://session/<full-session-id>), never as history://, agent:// or proc://.",
  "- ```mermaid renders only flowchart/graph, sequence, class, state, ER, gantt, pie, timeline, mindmap, xychart, journey, quadrantChart, gitGraph, sankey and kanban.",
  "- ```geojson and ```topojson render a map.",
  "- ```vega-lite draws a native chart (Altair `chart.to_json()` works) from `data.url` (a workspace CSV/TSV/JSON) or `data.values`. Charts, tables and maps in one message link through shared column names.",
  "- A ::: {layout-ncol=2} line, the blocks, then a ::: line put those blocks side by side; they stack on a phone.",
  "- Inline and display math render, with align, gather, cases, matrices, \\color, \\overset, \\substack and \\tag; \\newcommand, array, multline, \\cancel, \\not and \\textbf show as source.",
  "- Inline HTML renders only <b> <strong> <i> <em> <code> <s> <del> <strike> <u> <ins> <sub> <sup> <kbd> <mark> <a href>, <br> (tables too), <hr>, <ul> <ol> <li> lists (in table cells too), and hidden <!-- comments -->. Other HTML, footnotes and callouts show as text.",
  "- Linked CSV, HTML, Org, .mmd, GeoJSON and PDF files open in viewers.",
  "- HTML pages run in a sandbox that reads only their own folder (no dot files) with no direct internet by default: prefer bare `three` / `three/addons/…` (bundled offline); for other libraries, pin exact `x.y.z` versions on unpkg.com, cdn.jsdelivr.net, esm.sh, or cdnjs.cloudflare.com (cached on device after first load; unpinned URLs and other hosts are blocked unless the user turns on Allow Internet in the … menu).",
  "- Never link, embed or quote secrets, credentials or private runtime state.",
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
  // Node resolves this module to its real path, so a server running from a versioned build
  // (`dist/.builds/<stamp>/`, `build-paths.ts`) finds the docs inside that build. Sessions name
  // the folder in their system prompt, which is paid for once per cached prefix: through the
  // build's `current` link the same sentence survives the next build, byte for byte.
  const candidates = [
    // Packaged/bundled server build: server/dist/src/oppi-docs.js -> server/dist/docs/oppi
    resolve(dir, "../docs/oppi"),
    // Source development: server/src/oppi-docs.ts -> docs
    resolve(dir, "../../docs"),
    // Built source checkout without copied docs: server/dist/src/oppi-docs.js -> docs
    resolve(dir, "../../../docs"),
  ];

  const docs = candidates.find(isOppiDocsDir);
  return docs === undefined ? undefined : stableBuildPath(docs);
}

export function buildOppiSystemPromptAppend(docsPath = getOppiDocsPath()): string | undefined {
  if (!docsPath) {
    return undefined;
  }

  // Paid on every request, so it names the folder once and the index, which lists the pages.
  return [
    `Oppi's docs, for questions about Oppi itself, are in ${docsPath}:`,
    "- index.md: lists every page",
    "- extensions/: extension authoring",
    "Before you change anything about Oppi, read the whole page and the .md pages it links.",
  ].join("\n");
}

/**
 * Oppi's appends to a session's system prompt, in the one order both engines send them: the docs
 * hint, the `oppi` CLI hint, the workspace prompt, then the Mobile Output Guide. Classic sessions
 * append them through Pi's resource loader; durable sessions render them as one `project-context`
 * section, ahead of their instructions.
 *
 * - The docs and CLI hints reach host sessions only: a sandbox prompt never names host paths.
 *   Both are opt-in (`oppiDocsPrompt`, `oppiCliPrompt`): only a saved `enabled: true` adds one.
 * - The guide follows its setting in every managed session, but never after a saved Agent's
 *   replacement prompt. A terminal-owned session gets only the workspace
 *   prompt.
 * - A sandbox session that offers host-side tools (an opted-in host extension's) is told first
 *   which of its tools run on the host.
 *
 * Each append is named, so the Context panel can say which part of the prompt is which.
 */
export function oppiAppendSystemPrompt(options: {
  target: "host" | "sandbox" | "terminal";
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
}): OppiAppend[] {
  const { target, promptHints, workspacePrompt } = options;
  const prompts: OppiAppend[] = [];
  if (target === "sandbox" && options.hostTools?.length)
    prompts.push({ part: "host-tools", text: sandboxHostToolsNote(options.hostTools) });
  const docs =
    target === "host" && promptHints?.oppiDocsPrompt?.enabled === true
      ? (options.promptText?.("docs-hint") ?? buildOppiSystemPromptAppend())
      : undefined;
  if (docs) prompts.push({ part: "docs-hint", text: docs });
  if (target === "host" && promptHints?.oppiCliPrompt?.enabled === true) {
    const cli = options.promptText?.("cli-hint") ?? OPPI_CLI_SYSTEM_PROMPT_HINT;
    if (cli) prompts.push({ part: "cli-hint", text: cli });
  }
  if (workspacePrompt) prompts.push({ part: "workspace", text: workspacePrompt });
  if (options.mobileOutputGuide && target !== "terminal" && !options.replace) {
    const guide = options.promptText?.("output-guide") ?? buildMobileOutputGuide();
    if (guide) prompts.push({ part: "output-guide", text: guide });
  }
  return prompts;
}

/** One of Oppi's appends: which it is, and its text. */
export interface OppiAppend {
  part: "host-tools" | "docs-hint" | "cli-hint" | "workspace" | "output-guide";
  text: string;
}

function sandboxHostToolsNote(tools: readonly string[]): string {
  const names = [...new Set(tools)].map((tool) => `\`${tool}\``).join(", ");
  return [
    "## Host tools",
    `These tools run on the server host, outside this sandbox VM: ${names}. The VM's workspace mount and Allowed Hosts do not limit them.`,
  ].join("\n");
}
