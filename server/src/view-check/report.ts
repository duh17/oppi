/**
 * The report `oppi render` prints for a document: the checker's verdict per block, the
 * document's controls, link groups, layouts and path warnings, and what became of the picture.
 * Its JSON is the `report` section of `protocol/render-preview.json`, which Apple's render
 * preview code decodes, so a field renamed here is a protocol change.
 *
 * It runs in the CLI's own process, never in the server's request path: a Vega-Lite compile
 * must not block the server, paths resolve on the caller's side, and a server that is down still
 * leaves a report (data source paths unchecked, a document warning).
 */
import { spawnSync } from "node:child_process";
import { homedir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";

import type { LocalApiConnection } from "../cli/local-api-client.js";
import {
  checkViewWithLinks,
  diskProbe,
  loadSubset,
  sourcePaths,
  type BlockResult,
  type FileProbe,
  type LayoutResult,
  type PathWarning,
} from "./check-view.js";
import {
  checkControlsAgainst,
  controlDefaults,
  readControls,
  type ControlsReport,
} from "./controls.js";
import type { LinkGroup } from "./links.js";
import { answerMessage, askServer, isSourcePath, sourceRequest } from "./sources.js";

/** Why there is no picture, until a server can ask an app to draw one. */
export const NO_RENDERER_REASON = "This server cannot ask an app to draw yet.";
/** `--no-image`: the picture was never asked for. */
export const NOT_ASKED_REASON = "Not asked (--no-image).";

/** What a block draws as: a vega-lite fence is a chart, a csv or tsv a table, a geojson or topojson a map. */
export type BlockKind = "chart" | "table" | "map";

export type ReportBlock = { line: number; kind: BlockKind } & Omit<BlockResult, "line">;

export interface RenderReport {
  v: 1;
  /** The argument as given: a path, or `-` for stdin. */
  file: string;
  picture: { state: "none"; reason: string };
  renderer: null;
  approval: null;
  pages: never[];
  blocks: ReportBlock[];
  /** The front matter's controls, or null when the document has none. */
  controls: ControlsReport | null;
  links: LinkGroup[];
  layouts: LayoutResult[];
  pathWarnings: PathWarning[];
  /** Warnings about the whole document, such as a server that was not reached. */
  warnings: string[];
}

export interface DocumentToCheck {
  text: string;
  /** The argument as given: a path, or `-` for stdin. */
  file: string;
  /** The folder a relative path reads from: the document's own, or the working folder for stdin. */
  folder: string;
  /** The workspace root (`--root`): relative paths and bare wiki embeds read from it. */
  root?: string;
  /** The server that answers `datasource:` paths; asked only when the document has one. */
  connection: LocalApiConnection;
  /** Why there is no picture. */
  pictureReason: string;
  files?: FileProbe;
}

/**
 * Checks a document as the app would draw it. Paths resolve like the app resolves them: a
 * `data.url`, a Markdown embed and a `./` wiki embed from `folder` (or `root`); any other wiki
 * embed from `root`, else the document's git checkout, else its folder.
 */
export async function checkDocument(document: DocumentToCheck): Promise<RenderReport> {
  const { text, folder, root } = document;
  const base = resolve(root ?? folder);
  const workspace = resolve(root ?? checkoutRoot(folder) ?? folder);
  const subset = loadSubset();
  // A live document's controls (YAML front matter): each one's default travels with every read.
  const controls = readControls(text);
  const froms = (controls?.controls ?? []).flatMap((control) =>
    control.from ? [control.from] : [],
  );
  const paths = [...new Set([...sourcePaths(text, subset), ...froms])];
  const sources =
    paths.length > 0
      ? await askServer(document.connection, paths, controlDefaults(controls))
      : undefined;
  const warnings: string[] = [];
  if (sources?.unavailable)
    warnings.push(`${sources.unavailable}: data source paths are unchecked`);
  if (controls && sources && !sources.unavailable) {
    checkControlsAgainst(
      controls,
      paths.map((path) => sourceRequest(path).name),
      sources.catalog,
      (path) => (isSourcePath(path) ? sourceRequest(path).name : undefined),
    );
    // A picker's options are a read like any other: the server's words for a bad one.
    for (const control of controls.controls) {
      const answer = control.from ? sources.answers.get(control.from) : undefined;
      if (answer && answer.status !== 200)
        controls.errors.push(
          `control "${control.name}": from ${control.from}: ${answerMessage(answer)}`,
        );
    }
  }
  const { blocks, links, layouts, pathWarnings } = checkViewWithLinks(
    text,
    subset,
    document.files ?? diskProbe,
    from(base),
    from(workspace),
    sources,
  );
  return {
    v: 1,
    file: document.file,
    picture: { state: "none", reason: document.pictureReason },
    renderer: null,
    approval: null,
    pages: [],
    blocks: blocks.map(({ line, ...rest }) => ({ line, kind: blockKind(rest.fence), ...rest })),
    controls: controls ?? null,
    links,
    layouts,
    pathWarnings,
    warnings,
  };
}

function blockKind(fence: string | undefined): BlockKind {
  if (fence === undefined) return "chart";
  return fence === "geojson" || fence === "topojson" ? "map" : "table";
}

/** A path as the app reads it from `dir`: absolute and `~/` as written, the rest under `dir`. */
const from =
  (dir: string) =>
  (path: string): string =>
    isAbsolute(path)
      ? path
      : path.startsWith("~/")
        ? join(homedir(), path.slice(2))
        : resolve(dir, path);

/** The git checkout `dir` is in, for a wiki embed's workspace root; undefined outside one. */
function checkoutRoot(dir: string): string | undefined {
  const result = spawnSync("git", ["-C", dir, "rev-parse", "--show-toplevel"], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  });
  const top = result.status === 0 ? result.stdout.trim() : "";
  return top || undefined;
}

/** 1 when a block is a card or invalid or a control has an error; no picture is never a failure. */
export function reportExitCode(report: RenderReport): 0 | 1 {
  return report.blocks.every((block) => block.verdict === "ok" || block.verdict === "vega") &&
    (report.controls?.errors.length ?? 0) === 0
    ? 0
    : 1;
}

/** The report as text: the picture first, then a line per block and what each says. */
export function reportLines(report: RenderReport): string[] {
  const lines = [`picture: ${report.picture.state}. ${report.picture.reason}`];
  const { blocks, controls, links, layouts, pathWarnings } = report;
  const count = (verdict: BlockResult["verdict"]): number =>
    blocks.filter((block) => block.verdict === verdict).length;
  const linked = blocks.filter((block) => block.fence).length;
  lines.push(
    `${report.file}: ${blocks.length - linked} vega-lite blocks${linked > 0 ? ` and ${linked} linked` : ""} · ${count("ok")} ok · ${count("vega")} draw via Vega · ${count("card")} card · ${count("invalid")} invalid`,
  );
  for (const message of report.warnings) lines.push(`  · ${message}`);
  for (const block of blocks) {
    const label = block.embed !== undefined ? `![[${block.embed}]]` : block.fence;
    lines.push(
      `  L${block.line}${label ? ` (${label})` : ""}: ${block.verdict === "vega" ? "draws via Vega" : block.verdict}`,
    );
    for (const message of block.errors) lines.push(`    ✗ ${message}`);
    for (const message of block.card) lines.push(`    ⊘ ${message}`);
    // Why it is not native: it still draws, through the engine.
    for (const message of block.outside) lines.push(`    → ${message}`);
    for (const message of block.warnings) lines.push(`    · ${message}`);
    for (const line of block.describe ?? []) lines.push(`      ${line}`);
  }
  // The document's bar: each control's choices and what it opens at.
  if (controls) {
    lines.push("  controls:");
    for (const control of controls.controls)
      lines.push(
        `    ${control.name}: ${control.type}, opens at ${control.default ?? "nothing"}${control.from ? `, options from ${control.from}` : ` of ${control.options.join(", ")}`}`,
      );
    for (const message of controls.errors) lines.push(`    ✗ ${message}`);
    for (const message of controls.warnings) lines.push(`    · ${message}`);
  }
  // Blocks link through a column they share: a chart's x or category, or an id-like column.
  if (links.length > 0) lines.push("  links:");
  for (const group of links) lines.push(`    ${group.column}: ${group.members.join(", ")}`);
  // Side by side where each column has 280 pt, else stacked.
  if (layouts.length > 0) lines.push("  layouts:");
  for (const layout of layouts) {
    lines.push(
      layout.columns > 0
        ? `    L${layout.line}: ${layout.cells} ${layout.cells === 1 ? "cell" : "cells"} in ${layout.columns} ${layout.columns === 1 ? "column" : "columns"} (stacked where a column would be under 280 pt)`
        : `    L${layout.line}: draws plainly`,
    );
    for (const message of layout.warnings) lines.push(`      · ${message}`);
  }
  // A bare wiki path reads from the workspace root, not the note's folder the writer may mean.
  if (pathWarnings.length > 0) lines.push("  paths:");
  for (const warning of pathWarnings) lines.push(`    L${warning.line}: ${warning.message}`);
  return lines;
}
