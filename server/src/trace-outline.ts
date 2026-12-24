import { createHash } from "node:crypto";
import { createReadStream, statSync } from "node:fs";
import { createInterface } from "node:readline";
import { performance } from "node:perf_hooks";
import { projectCustomEntry, type LiveEntryRendererSet, type SessionEntry } from "./trace.js";
import type { MobileRendererRegistry } from "./shared/mobile-renderer.js";
import {
  type OutlineSourceEntry,
  type TraceOutlineEntry,
  TraceOutlineRows,
} from "./shared/trace-outline-rows.js";

export interface TraceOutlineSnapshot {
  traceVersion: string;
  entries: TraceOutlineEntry[];
  itemCount: number;
  sourceCount: number;
  jsonlBytes: number;
}

export interface TraceOutlineMetrics {
  rawEntryCount: number;
  outlineEntryCount: number;
  jsonlBytes: number;
  readMs: number;
  parseMs: number;
  projectMs: number;
}

export interface TraceOutlineResult {
  outline: TraceOutlineSnapshot;
  metrics: TraceOutlineMetrics;
}

interface TraceOutlineSource {
  path: string;
  size: number;
  mtimeMs: number;
}

interface TraceOutlineOptions {
  mobileRenderers: MobileRendererRegistry;
  entryRenderers?: LiveEntryRendererSet | null;
}

function outlineRows({ mobileRenderers, entryRenderers }: TraceOutlineOptions): TraceOutlineRows {
  return new TraceOutlineRows({
    mobileRenderers,
    customTitle: (entry) => {
      const projected = projectCustomEntry(entry, entryRenderers);
      return projected?.presentation?.title ?? projected?.text;
    },
  });
}

export async function readSessionTraceOutlineFromFiles(
  jsonlPaths: string[],
  options: TraceOutlineOptions,
): Promise<TraceOutlineResult> {
  const sources = traceOutlineSources(jsonlPaths);
  const jsonlBytes = sources.reduce((sum, source) => sum + source.size, 0);
  const sessionEntries: OutlineSourceEntry[] = [];
  // One for all branches, whose results' details are cut as they are read.
  const rows = outlineRows(options);
  const { entries } = rows;
  let rawEntryCount = 0;
  let readMs = 0;
  let parseMs = 0;
  let projectMs = 0;

  for (const source of sources) {
    const readStart = performance.now();
    const rl = createInterface({
      input: createReadStream(source.path, { encoding: "utf8" }),
      crlfDelay: Infinity,
    });

    for await (const line of rl) {
      const trimmed = line.trim();
      if (!trimmed) {
        continue;
      }

      const parseStart = performance.now();
      const entry = parseOutlineEntryLine(trimmed, rows);
      parseMs += elapsed(parseStart);
      if (!entry) {
        continue;
      }
      rawEntryCount += 1;
      sessionEntries.push(entry);
    }
    readMs += elapsed(readStart);
  }

  const projectStart = performance.now();
  for (const entry of currentSessionEntryPath(sessionEntries)) rows.add(entry);
  projectMs += elapsed(projectStart);

  return {
    outline: {
      traceVersion: appendRendererVersion(
        traceVersionFor(sources),
        options.entryRenderers?.version ?? "",
      ),
      entries,
      itemCount: entries.length,
      sourceCount: sources.length,
      jsonlBytes,
    },
    metrics: {
      rawEntryCount,
      outlineEntryCount: entries.length,
      jsonlBytes,
      readMs,
      parseMs,
      projectMs,
    },
  };
}

/** Reuse the outline row projector and its metadata budgets for non-JSONL storage. */
export function readSessionTraceOutlineFromEntries(
  sessionEntries: SessionEntry[],
  traceVersion: string,
  options: TraceOutlineOptions,
): TraceOutlineResult {
  const start = performance.now();
  const rows = outlineRows(options);
  for (const entry of sessionEntries) rows.add(entry);
  const { entries } = rows;
  return {
    outline: {
      traceVersion: appendRendererVersion(traceVersion, options.entryRenderers?.version ?? ""),
      entries,
      itemCount: entries.length,
      sourceCount: 1,
      jsonlBytes: 0,
    },
    metrics: {
      rawEntryCount: sessionEntries.length,
      outlineEntryCount: entries.length,
      jsonlBytes: 0,
      readMs: 0,
      parseMs: 0,
      projectMs: elapsed(start),
    },
  };
}

function elapsed(startMs: number): number {
  return Math.round((performance.now() - startMs) * 100) / 100;
}

function traceOutlineSources(jsonlPaths: string[]): TraceOutlineSource[] {
  return Array.from(new Set(jsonlPaths))
    .sort()
    .flatMap((path) => {
      try {
        const stats = statSync(path);
        if (!stats.isFile()) return [];
        return [{ path, size: stats.size, mtimeMs: stats.mtimeMs }];
      } catch {
        return [];
      }
    });
}

function traceVersionFor(sources: TraceOutlineSource[]): string {
  if (sources.length === 0) return "";
  const totalBytes = sources.reduce((sum, source) => sum + source.size, 0);
  const latestMtime = Math.max(...sources.map((source) => Math.trunc(source.mtimeMs)));
  const identity = createHash("sha256")
    .update(
      sources
        .map((source) => `${source.path}:${source.size}:${Math.trunc(source.mtimeMs)}`)
        .join("|"),
    )
    .digest("base64url")
    .slice(0, 12);
  return `${sources.length}:${totalBytes}:${latestMtime}:${identity}`;
}

function appendRendererVersion(base: string, rendererVersion: string): string {
  if (!rendererVersion) return base;
  return base ? `${base}:r${rendererVersion}` : `r${rendererVersion}`;
}

function parseOutlineEntryLine(line: string, rows: TraceOutlineRows): OutlineSourceEntry | null {
  if (line.includes('"role":"toolResult"')) {
    const toolCallId = readJsonStringField(line, "toolCallId");
    if (!toolCallId) return null;
    return rows.retained({
      type: "message",
      id: readJsonStringField(line, "id") ?? `result-${toolCallId}`,
      parentId: readJsonNullableStringField(line, "parentId"),
      timestamp: readJsonStringField(line, "timestamp"),
      message: {
        role: "toolResult",
        content: "",
        toolCallId,
        toolName: readJsonStringField(line, "toolName"),
        isError: line.includes('"isError":true'),
        details: readObjectField(line, "details"),
      },
    });
  }

  try {
    const entry = JSON.parse(line) as OutlineSourceEntry;
    // Noncompact JSONL takes the general parser. Apply the same retained-detail
    // budget here; whitespace must not bypass the lightweight outline contract.
    return entry.message?.role === "toolResult" ? rows.retained(entry) : entry;
  } catch {
    return null;
  }
}

// Decode details separately, never the potentially megabytes-long result text.
// Details are temporary: derive semantic hints, then retain only budgeted fields.
function readObjectField(line: string, field: string): Record<string, unknown> | undefined {
  const match = new RegExp(`"${field}"\\s*:\\s*\\{`).exec(line);
  if (!match) return undefined;
  const start = match.index + match[0].lastIndexOf("{");
  let depth = 0,
    inString = false,
    escaped = false;
  for (let index = start; index < line.length; index++) {
    const ch = line[index];
    if (inString) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === '"') inString = false;
    } else if (ch === '"') inString = true;
    else if (ch === "{") depth++;
    else if (ch === "}" && --depth === 0) {
      try {
        return JSON.parse(line.slice(start, index + 1)) as Record<string, unknown>;
      } catch {
        return undefined;
      }
    }
  }
  return undefined;
}

function readJsonStringField(line: string, field: string): string | undefined {
  const match = new RegExp(`"${field}":"((?:\\\\.|[^"\\\\])*)"`).exec(line);
  if (!match?.[1]) return undefined;
  return unescapeJsonString(match[1]);
}

function readJsonNullableStringField(line: string, field: string): string | null | undefined {
  if (line.includes(`"${field}":null`)) return null;
  return readJsonStringField(line, field);
}

function unescapeJsonString(value: string): string {
  if (!value.includes("\\")) return value;
  try {
    return JSON.parse(`"${value}"`) as string;
  } catch {
    return value;
  }
}

function currentSessionEntryPath(entries: OutlineSourceEntry[]): OutlineSourceEntry[] {
  if (entries.length === 0) return [];

  const byId = new Map<string, OutlineSourceEntry>();
  for (const entry of entries) {
    if (entry.id) {
      byId.set(entry.id, entry);
    }
  }

  let leaf: OutlineSourceEntry | undefined;
  for (let index = entries.length - 1; index >= 0; index -= 1) {
    const entry = entries[index];
    if (entry?.type !== "session" && entry?.id) {
      leaf = entry;
      break;
    }
  }
  if (!leaf) return [];

  const path: OutlineSourceEntry[] = [];
  const seen = new Set<string>();
  let current: OutlineSourceEntry | undefined = leaf;
  while (current) {
    if (seen.has(current.id)) break;
    seen.add(current.id);
    path.unshift(current);
    current = current.parentId ? byId.get(current.parentId) : undefined;
  }
  return path;
}
