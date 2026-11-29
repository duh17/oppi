/**
 * Data sources for `check-view.ts`: a `datasource:` data path names a read the running Oppi
 * server answers (`GET /data-sources/{source}/{file}`), and `GET /data-sources` describes every
 * enabled data source with its parameters and columns (what `oppi datasource list` prints). The
 * checker asks the server once per document, over the owner's local socket with the owner token,
 * as the `oppi` CLI does, and checks a block against the answers. `protocol/live-documents.json` is the grammar; the server owns the reads
 * (`server/src/source-reads.ts`).
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

/** `protocol/live-documents.json`, the parts the checker reads. */
export interface LiveDocuments {
  path: { scheme: string; namePattern: string; paramPattern: string; defaultPrefix: string };
  formats: Record<string, { extension: string; contentType: string }>;
  reasons: { unknownDataSource: string };
  /** What a document may say beyond its paths: the live and headline marks, its controls, stats. */
  document: {
    live: { usermetaKey: string; key: string; class: string };
    headline: { key: string; keys: string[] };
    controls: {
      key: string;
      max: number;
      namePattern: string;
      durationPattern: string;
      types: Record<"range" | "period" | "pick", { keys: string[] }>;
      pickOptions: number;
    };
    stats: { class: string; columns: string[]; tones: string[] };
    /** The front matter a document's controls are read from, and the cases the readers share. */
    frontMatter: {
      maxBytes: number;
      problems: { outside: string; inline: string; twice: string; keyTwice: string };
      cases: FrontMatterCase[];
    };
  };
}

/** One document's front matter and what both the app and the checker read from it. */
export interface FrontMatterCase {
  name: string;
  /** The YAML between the `---` lines. */
  yaml: string;
  /** Null for a document that is not a live document. */
  reads: null | {
    controls: {
      name: string;
      type: string;
      /** What it opens at; null sends nothing. */
      default: string | null;
      /** The values it offers, as written; a picker's `all` and its source's rows are not among them. */
      options: string[];
      from?: string;
      all?: string;
    }[];
    problems: string[];
  };
}

export const LIVE_DOCUMENTS_PATH = join(import.meta.dir, "..", "..", "protocol", "live-documents.json");

export function loadLiveDocuments(path = LIVE_DOCUMENTS_PATH): LiveDocuments {
  return JSON.parse(readFileSync(path, "utf8")) as LiveDocuments;
}

/** One data source as `GET /data-sources` describes it. */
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
  /** The answer for a path as written (`datasource:metrics/series.csv?range=7d`). */
  answers: Map<string, SourceAnswer>;
}

const grammar = loadLiveDocuments();
const sourceName = new RegExp(grammar.path.namePattern);
const paramName = new RegExp(grammar.path.paramPattern);
const extensions = Object.values(grammar.formats).map((format) => format.extension);
/** A track's extension: an audio card plays it, and no chart, table or map reads it. */
const trackExtension = grammar.formats.audio?.extension;

/** The app's words for a track's path where a chart, table or map would read it; else undefined. */
function trackProblem(url: string): string | undefined {
  const trimmed = url.replace(/^[ \t]+|[ \t]+$/g, "");
  const file = trimmed.split(/[?#]/)[0] ?? "";
  return trackExtension && file.endsWith(`.${trackExtension}`)
    ? `${trimmed} is audio; a chart, table or map reads .csv or .geojson`
    : undefined;
}

/** The keys a path's own query sets, as written. */
const ownKeys = (query: string): string[] =>
  query
    .split("&")
    .filter(Boolean)
    .map((pair) => pair.split("=")[0] ?? "");

/**
 * A `datasource:` path as the app reads it (`LiveDocumentSourcePath`): its name and extension, or
 * why the app refuses it, in the app's words.
 */
export function readSourcePath(url: string): { problem: string } | { name: string; extension: string } {
  const trimmed = url.replace(/^[ \t]+|[ \t]+$/g, "");
  if (!trimmed.startsWith(grammar.path.scheme)) return { problem: `${url} is not a data source path` };
  const rest = trimmed.slice(grammar.path.scheme.length);
  if (rest.includes("#")) return { problem: `${trimmed} has a # part; a data source path takes none` };
  const question = rest.indexOf("?");
  const file = question === -1 ? rest : rest.slice(0, question);
  const dot = file.lastIndexOf(".");
  const extension = file.slice(dot + 1);
  if (dot === -1 || !extensions.includes(extension))
    return { problem: `${trimmed} must end in .csv for a table, .geojson for a map or .audio for a track` };
  const track = trackProblem(trimmed);
  if (track) return { problem: track };
  const name = file.slice(0, dot);
  if (!sourceName.test(name))
    return { problem: `${trimmed} names no data source; write datasource:<source>/<dataset>.${extension}` };
  const bad = ownKeys(question === -1 ? "" : rest.slice(question + 1)).find((key) => !paramName.test(key));
  if (bad !== undefined)
    return { problem: `${trimmed} has a parameter ${bad}; a parameter is a lowercase name` };
  return { name, extension };
}

export const isSourcePath = (url: string): boolean => url.startsWith(grammar.path.scheme);

/**
 * The `datasource:` path's name (`metrics/series`) and the route it reads. A name outside the grammar
 * has no route, and its name is the path as written: it names no source, and sent as written the
 * URL parser would resolve its `..` segments into another owner route
 * (`datasource:../../host/contents/…`), read with the owner token.
 *
 * `defaults` are the document's control values: each travels as `default.<name>` unless the path
 * sets that parameter itself, as the app sends them. A path takes no `#` part (a URL would drop
 * it without a word), and each key of its own query is a parameter name (`default.range=7d`
 * written into a path would be read as a control's value): either is `problem`, as the app
 * refuses it.
 */
export function sourceRequest(
  url: string,
  defaults: Readonly<Record<string, string>> = {},
): { name: string; route?: string; problem?: string } {
  const rest = url.slice(grammar.path.scheme.length);
  const hash = rest.indexOf("#");
  if (hash !== -1)
    return { name: rest.slice(0, hash), problem: `${url} has a # part; a data source path takes none` };
  const question = rest.indexOf("?");
  const file = question === -1 ? rest : rest.slice(0, question);
  const dot = file.lastIndexOf(".");
  const name = dot === -1 ? file : file.slice(0, dot);
  if (!sourceName.test(name)) return { name: file };
  const extension = dot === -1 ? "" : `.${encodeURIComponent(file.slice(dot + 1))}`;
  const own = question === -1 ? "" : rest.slice(question + 1);
  const bad = ownKeys(own).find((key) => !paramName.test(key));
  if (bad !== undefined)
    return { name, problem: `${url} has a parameter ${bad}; a parameter is a lowercase name` };
  const set = new Set(ownKeys(own));
  const sent = Object.keys(defaults)
    .filter((key) => !set.has(key))
    .sort()
    .map((key) => `${encodeURIComponent(grammar.path.defaultPrefix + key)}=${encodeURIComponent(defaults[key] ?? "")}`);
  const query = [own, ...sent].filter(Boolean).join("&");
  return { name, route: `/data-sources/${name}${extension}${query ? `?${query}` : ""}` };
}

/**
 * Asks the running server for its sources and for each path in `paths`, with the owner token
 * from the server's config (`OPPI_DATA_DIR`, else `~/.config/oppi`) over its local socket.
 * `defaults` are the document's control values at their defaults (`controls.ts`).
 */
export async function askServer(
  paths: readonly string[],
  defaults: Readonly<Record<string, string>> = {},
): Promise<SourceProbe> {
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
    const list = await get("/data-sources");
    if (list.status !== 200) throw new Error(`GET /data-sources answered ${list.status}`);
    probe.catalog = (JSON.parse(list.body) as { dataSources: SourceDescription[] }).dataSources;
  } catch (error) {
    probe.unavailable = `the Oppi server was not reached (${(error as Error).message})`;
    return probe;
  }
  await Promise.all(
    [...new Set(paths)].map(async (path) => {
      const { name, route, problem } = sourceRequest(path, defaults);
      // A track's bytes are a recording: never read one to check a chart.
      const track = trackProblem(path);
      if (track) {
        probe.answers.set(path, {
          status: 406,
          body: JSON.stringify({ error: { code: "wrong_format", message: track } }),
        });
        return;
      }
      if (!route) {
        // The server's own answer for such a name, without sending it.
        const message = problem ?? grammar.reasons.unknownDataSource.replaceAll("{source}", name);
        probe.answers.set(path, {
          status: 404,
          body: JSON.stringify({ error: { code: "unknown_data_source", message } }),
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
