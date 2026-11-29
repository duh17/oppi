/**
 * Live-document sources for `check-view.ts`: a `source:` data path names a read the running Oppi
 * server answers (`GET /sources/{source}/{file}`), and `GET /sources` describes every enabled
 * source with its parameters and columns. The checker asks the server once per document, over the
 * owner's local socket with the owner token, as the `oppi` CLI does, and checks a block against
 * the answers. `protocol/live-documents.json` is the grammar; the server owns the reads
 * (`server/src/source-reads.ts`).
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

/** `protocol/live-documents.json`, the parts the checker reads. */
export interface LiveDocuments {
  path: { scheme: string; namePattern: string };
  formats: Record<string, { extension: string; contentType: string }>;
  reasons: { unknownSource: string };
}

export const LIVE_DOCUMENTS_PATH = join(import.meta.dir, "..", "..", "protocol", "live-documents.json");

export function loadLiveDocuments(path = LIVE_DOCUMENTS_PATH): LiveDocuments {
  return JSON.parse(readFileSync(path, "utf8")) as LiveDocuments;
}

/** One source as `GET /sources` describes it. */
export interface SourceDescription {
  name: string;
  kind: string;
  description: string;
  params: { properties?: Record<string, Record<string, unknown>>; required?: string[] };
  columns: Record<string, string>;
  extension: string;
}

/** The server's answer to one read: the CSV or GeoJSON, or `{ error: { message } }`. */
export interface SourceAnswer {
  status: number;
  body: string;
}

/** What the server said about a document's sources. */
export interface SourceProbe {
  /** Why the server could not be asked; the paths are then unchecked. */
  unavailable?: string;
  catalog: SourceDescription[];
  /** The answer for a path as written (`source:metrics/series.csv?range=7d`). */
  answers: Map<string, SourceAnswer>;
}

const grammar = loadLiveDocuments();
const sourceName = new RegExp(grammar.path.namePattern);

export const isSourcePath = (url: string): boolean => url.startsWith(grammar.path.scheme);

/**
 * The `source:` path's name (`metrics/series`) and the route it reads. A name outside the grammar
 * has no route, and its name is the path as written: it names no source, and sent as written the
 * URL parser would resolve its `..` segments into another owner route
 * (`source:../../host/contents/…`), read with the owner token.
 */
export function sourceRequest(url: string): { name: string; route?: string } {
  const rest = url.slice(grammar.path.scheme.length);
  const question = rest.indexOf("?");
  const file = question === -1 ? rest : rest.slice(0, question);
  const query = question === -1 ? "" : rest.slice(question);
  const dot = file.lastIndexOf(".");
  const name = dot === -1 ? file : file.slice(0, dot);
  if (!sourceName.test(name)) return { name: file };
  const extension = dot === -1 ? "" : `.${encodeURIComponent(file.slice(dot + 1))}`;
  return { name, route: `/sources/${name}${extension}${query}` };
}

/**
 * Asks the running server for its sources and for each path in `paths`, with the owner token
 * from the server's config (`OPPI_DATA_DIR`, else `~/.config/oppi`) over its local socket.
 */
export async function askServer(paths: readonly string[]): Promise<SourceProbe> {
  const probe: SourceProbe = { catalog: [], answers: new Map() };
  let get: (route: string) => Promise<SourceAnswer>;
  try {
    // The CLI's own reading of the config and the socket path, loaded only when a document has
    // a source path, so a plain check never touches the server's files.
    const { FileCliConnectionConfig } = await import("../../server/src/cli/connection-config.ts");
    const { localApiSocketPath } = await import("../../server/src/local-api-socket.ts");
    const connection = new FileCliConnectionConfig();
    const token = connection.getToken();
    if (!token) throw new Error("no owner token in the server's config: run oppi init");
    const unix = localApiSocketPath(connection.getDataDir());
    get = async (route) => {
      const response = await fetch(`http://localhost${route}`, {
        unix,
        headers: { Authorization: `Bearer ${token}` },
        signal: AbortSignal.timeout(35_000),
      } as RequestInit);
      return { status: response.status, body: await response.text() };
    };
    const list = await get("/sources");
    if (list.status !== 200) throw new Error(`GET /sources answered ${list.status}`);
    probe.catalog = (JSON.parse(list.body) as { sources: SourceDescription[] }).sources;
  } catch (error) {
    probe.unavailable = `the Oppi server was not reached (${(error as Error).message})`;
    return probe;
  }
  await Promise.all(
    [...new Set(paths)].map(async (path) => {
      const { name, route } = sourceRequest(path);
      if (!route) {
        // The server's own answer for such a name, without sending it.
        const message = grammar.reasons.unknownSource.replaceAll("{source}", name);
        probe.answers.set(path, {
          status: 404,
          body: JSON.stringify({ error: { code: "unknown_source", message } }),
        });
        return;
      }
      try {
        probe.answers.set(path, await get(route));
      } catch (error) {
        probe.answers.set(path, {
          status: 0,
          body: JSON.stringify({ error: { message: `the read failed: ${(error as Error).message}` } }),
        });
      }
    }),
  );
  return probe;
}

/** The message of an error answer. */
export function answerMessage(answer: SourceAnswer): string {
  try {
    const parsed = JSON.parse(answer.body) as { error?: { message?: unknown } };
    if (typeof parsed.error?.message === "string") return parsed.error.message;
  } catch {
    // Not JSON: the status says enough.
  }
  return `the server answered ${answer.status}`;
}

/** A source in the lines `--sources` and an error print: its words, parameters, and columns. */
export function describeSourceLines(source: SourceDescription): string[] {
  const extension = grammar.formats[source.kind]?.extension ?? source.kind;
  const lines = [`${source.name}.${extension}: ${source.description} (extension ${source.extension})`];
  const properties = Object.entries(source.params.properties ?? {});
  if (properties.length === 0) lines.push("  params: none");
  for (const [name, schema] of properties) {
    const facts = [paramType(schema)];
    if (schema.default !== undefined) facts.push(`default ${String(schema.default)}`);
    if (source.params.required?.includes(name)) facts.push("required");
    const words = typeof schema.description === "string" ? `: ${schema.description}` : "";
    lines.push(`  ?${name}= ${facts.join(", ")}${words}`);
  }
  const columns = Object.entries(source.columns);
  if (columns.length > 0) {
    lines.push("  columns:");
    for (const [name, words] of columns) lines.push(`    ${name}: ${words}`);
  }
  return lines;
}

/** A parameter's values in words: `auto | 1m | 5m`, `whole number 1–100`, `list of text`. */
function paramType(schema: Record<string, unknown>): string {
  if (schema.type === "array") {
    const items = schema.items;
    return `comma-separated list of ${typeof items === "object" && items !== null ? paramType(items as Record<string, unknown>) : "values"}`;
  }
  if (Array.isArray(schema.enum)) return `one of ${schema.enum.map(String).join(" | ")}`;
  const bounds =
    schema.minimum !== undefined || schema.maximum !== undefined
      ? ` ${schema.minimum ?? ""}–${schema.maximum ?? ""}`
      : "";
  switch (schema.type) {
    case "integer":
      return `whole number${bounds}`;
    case "number":
      return `number${bounds}`;
    case "boolean":
      return "true | false";
    default: {
      const facts = [
        typeof schema.pattern === "string" ? `matching ${schema.pattern}` : "",
        typeof schema.maxLength === "number" ? `up to ${schema.maxLength} characters` : "",
      ].filter(Boolean);
      return `text${facts.length > 0 ? ` ${facts.join(", ")}` : ""}`;
    }
  }
}
