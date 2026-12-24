import { createHash } from "node:crypto";
import { realpath } from "node:fs/promises";
import { isAbsolute } from "node:path";
import { compile, type CoercingValidator } from "@earendil-works/pi-schema";
import { sanitizeText } from "./audio-tags.js";
import { statServableFile } from "./current-file.js";
import { fileKindOfContentType } from "./file-serving-policy.js";
import { isRecord } from "./shared/json-shape.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import {
  listWords,
  SOURCE_LIMITS,
  SOURCE_NAME_PATTERN,
  DataSourceError,
  type HostedSource,
  type DataSourceAnswer,
  type DataSourceDefinition,
} from "./sources.js";
import type {
  SourceDescription,
  SourceErrorBody,
  SourceErrorCode,
  DataSourceKind,
  SourceListResponse,
} from "./types/sources.js";
import type { MediaInfo, MediaInfoTags } from "./types/workspace-files.js";

const log = createLogger({ base: { component: "sources" } });

/**
 * One read of a data source for `GET /data-sources/{source}/{file}`: find it among the enabled
 * ones, take the path's own parameters and its `default.<name>` ones (a document's controls; the own
 * value wins, and a default no parameter takes is ignored), check and coerce them against the
 * declaration, run `read` under its time limit, cap the answer, and serve CSV or GeoJSON with an
 * ETag and its freshness. Identical reads in flight share one run, and an answer is reused while
 * its `maxAge` lasts. Runs are bounded per source and in all (`ReadSlots`), whichever connection
 * asks: a read past its time limit that ignores the abort keeps its place until it settles, so
 * such reads cannot pile up. Every message a device sees is built here from `SOURCE_REASONS`; a
 * source's own words come only through `DataSourceError`, and anything else it throws stays in the
 * log.
 *
 * An `audio` source answers which file plays, not bytes: the answer is a `ServedTrack`, checked
 * here (an absolute path to an existing file of an audio type the server serves, else "did not
 * answer") and kept for its `maxAge` like any answer. The route then sends that file in ranges
 * (`sendFileBytes`), so the 2 MB cap does not apply, and its label beside it (`trackLabel`). The
 * path stays on the server: no reply carries it.
 */

/**
 * The response's status, headers and body; `body` is absent for a 304. An audio source's answer
 * is `track` instead of a body: the file the route sends.
 */
export interface SourceReply {
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  readonly body?: string;
  readonly track?: ServedTrack;
}

/** The file an audio source's read names, checked, with its words. Never sent as it is. */
export interface ServedTrack {
  /** The source's name, for the words of a refusal. */
  readonly source: string;
  /** The file's realpath: what `sendFileBytes` opens and proves is still that file. */
  readonly filePath: string;
  /** Its type, by the file the path resolves to, never by a link's name. */
  readonly contentType: string;
  readonly size: number;
  /** The answer's title, artist and album, under the tag rules: they win over the file's tags. */
  readonly words: MediaInfoTags;
}

/** HTTP status per error code. */
export const SOURCE_ERROR_STATUS: Readonly<Record<SourceErrorCode, number>> = {
  unknown_data_source: 404,
  invalid_param: 400,
  wrong_format: 406,
  refused: 422,
  too_large: 413,
  timeout: 504,
  failed: 500,
  busy: 503,
};

/** The words of every error core writes; `{name}` fills from the read. */
export const SOURCE_REASONS = {
  unknownDataSource: 'no data source "{source}" on this server',
  unknownDataSourceSuggestion:
    'no data source "{source}" on this server; did you mean "{suggestion}"?',
  wrongFormatRows: "{source} is a table; write {source}.csv",
  wrongFormatMap: "{source} is a map; write {source}.geojson",
  wrongFormatAudio: "{source} is audio; write {source}.audio",
  pathTooLong: "the path is {size} bytes (limit {cap})",
  unknownParam: '{source} takes {params}; "{param}" is not one of them',
  noParams: '{source} takes no parameters; "{param}" is not one of them',
  repeatedParam: "{source}: {param} is given twice",
  valueTooLong: "{source}: {param} is longer than {cap} characters",
  reservedValue: '{source}: {param} starts with "$", which is reserved',
  notOffered: '{source}: {param} is "{value}"; choose {choices}',
  invalidValue: '{source}: {param} is "{value}"; {problem}',
  missingParam: "{source} needs {param}",
  tooManyRows: "{source}: {rows} rows (limit {cap}); narrow its parameters",
  tooLarge: "{source}: {size} (limit {cap})",
  timeout: "{source} did not answer ({seconds} s)",
  failed: "{source} did not answer",
  busy: "{source} is busy; ask again in a moment",
} as const;

/**
 * The answer formats: the path's extension and the content type it is served as. A track is
 * served as its file's own audio type, so "now" may be MP3 one hour and M4A the next.
 */
export const SOURCE_FORMATS: Readonly<
  Record<DataSourceKind, { extension: string; contentType: string }>
> = {
  rows: { extension: "csv", contentType: "text/csv; charset=utf-8" },
  geojson: { extension: "geojson", contentType: "application/geo+json" },
  audio: { extension: "audio", contentType: "audio/*" },
};

const WRONG_FORMAT_REASON: Readonly<Record<DataSourceKind, keyof typeof SOURCE_REASONS>> = {
  rows: "wrongFormatRows",
  geojson: "wrongFormatMap",
  audio: "wrongFormatAudio",
};

/** The parameter-name prefix a document's controls arrive under. */
export const SOURCE_DEFAULT_PREFIX = "default.";

function reason(key: keyof typeof SOURCE_REASONS, values: Record<string, string | number>): string {
  let text: string = SOURCE_REASONS[key];
  for (const [name, value] of Object.entries(values))
    text = text.replaceAll(`{${name}}`, typeof value === "number" ? count(value) : value);
  return text;
}

const count = (value: number): string => value.toLocaleString("en-US");

/** Bytes as a person reads them: `2.4 MB`, `512 KB`. */
function bytesWords(size: number): string {
  if (size >= 1024 * 1024) return `${(size / 1_048_576).toFixed(1)} MB`;
  if (size >= 1024) return `${Math.floor(size / 1024)} KB`;
  return `${size} bytes`;
}

/** The description `GET /data-sources` lists. */
function describeSource(source: HostedSource): SourceDescription {
  const { definition } = source;
  return {
    name: definition.name,
    kind: definition.kind,
    description: definition.description,
    params: { ...definition.params },
    columns: { ...definition.columns },
    extension: source.extension,
  };
}

export function listSources(sources: readonly HostedSource[]): SourceListResponse {
  return {
    dataSources: [...sources]
      .sort((a, b) => a.definition.name.localeCompare(b.definition.name))
      .map(describeSource),
  };
}

export interface SourceReadRequest {
  /** The path's two segments as sent (still percent-encoded). */
  readonly source: string;
  readonly file: string;
  readonly query: URLSearchParams;
  /** Bytes of the path and query as sent. */
  readonly pathBytes: number;
  readonly ifNoneMatch?: string;
}

/** A finished answer: its bytes, or the track it names, and how long it stays fresh. */
type Answer = Served | TrackAnswer;

interface Served {
  readonly body: string;
  /** Bytes of `body`. */
  readonly size: number;
  readonly etag: string;
  readonly contentType: string;
  readonly maxAge?: number;
}

interface TrackAnswer {
  readonly track: ServedTrack;
  /** What the cache counts it as: the bytes of its description, not of the file. */
  readonly size: number;
  readonly maxAge?: number;
}

type Outcome = { readonly answer: Answer } | { readonly error: SourceErrorBody["error"] };

interface Cached {
  readonly definition: DataSourceDefinition;
  readonly answer: Answer;
  readonly expiresAt: number;
}

export class SourceReader {
  private readonly validators = new WeakMap<DataSourceDefinition, CoercingValidator>();
  private readonly flights = new Map<
    string,
    { definition: DataSourceDefinition; outcome: Promise<Outcome> }
  >();
  private readonly cache = new Map<string, Cached>();
  private cachedBytes = 0;
  private readonly slots = new ReadSlots();

  constructor(private readonly now: () => number = Date.now) {}

  async read(sources: readonly HostedSource[], request: SourceReadRequest): Promise<SourceReply> {
    if (request.pathBytes > SOURCE_LIMITS.pathBytes)
      return failure(
        "invalid_param",
        reason("pathTooLong", { size: request.pathBytes, cap: SOURCE_LIMITS.pathBytes }),
      );
    const found = findSource(sources, request.source, request.file);
    if ("error" in found) return failure(found.error.code, found.error.message);
    const { definition } = found;
    const params = this.params(definition, request.query);
    if ("error" in params)
      return failure("invalid_param", params.error.message, params.error.param);

    const key = `${definition.name}?${canonical(params.value)}`;
    const cached = this.cache.get(key);
    if (cached && cached.definition === definition && cached.expiresAt > this.now()) {
      if ("track" in cached.answer) return { status: 200, headers: {}, track: cached.answer.track };
      const remaining = Math.ceil((cached.expiresAt - this.now()) / 1000);
      return reply({ ...cached.answer, maxAge: remaining }, request.ifNoneMatch);
    }
    let flight = this.flights.get(key);
    if (!flight || flight.definition !== definition) {
      const outcome = run(definition, params.value, this.slots).finally(() => {
        if (this.flights.get(key)?.outcome === outcome) this.flights.delete(key);
      });
      flight = { definition, outcome };
      this.flights.set(key, flight);
      void outcome.then((result) => {
        if ("answer" in result && result.answer.maxAge)
          this.remember(key, definition, result.answer);
      });
    }
    const outcome = await flight.outcome;
    if ("error" in outcome) return failure(outcome.error.code, outcome.error.message);
    if ("track" in outcome.answer) return { status: 200, headers: {}, track: outcome.answer.track };
    return reply(outcome.answer, request.ifNoneMatch);
  }

  /**
   * Keeps `answer` for its `maxAge`. The cache drops what has expired, then its oldest answers
   * until it is within `cachedAnswers` and `cachedBytes`: answers are up to 2 MB each, so a
   * count alone would hold far more than any page reads.
   */
  private remember(key: string, definition: DataSourceDefinition, answer: Answer): void {
    const now = this.now();
    this.forget(key);
    for (const [kept, entry] of this.cache) if (entry.expiresAt <= now) this.forget(kept);
    this.cache.set(key, { definition, answer, expiresAt: now + (answer.maxAge ?? 0) * 1000 });
    this.cachedBytes += answer.size;
    while (
      this.cache.size > SOURCE_LIMITS.cachedAnswers ||
      this.cachedBytes > SOURCE_LIMITS.cachedBytes
    )
      this.forget(this.cache.keys().next().value as string);
  }

  private forget(key: string): void {
    const entry = this.cache.get(key);
    if (!entry) return;
    this.cache.delete(key);
    this.cachedBytes -= entry.answer.size;
  }

  /** The read's parameters, checked and coerced, with each declared default filled in. */
  private params(
    definition: DataSourceDefinition,
    query: URLSearchParams,
  ): { value: Record<string, unknown> } | { error: { message: string; param?: string } } {
    const name = definition.name;
    const properties = (
      definition.params as { properties: Record<string, Record<string, unknown>> }
    ).properties;
    const declared = Object.keys(properties);
    const own = new Map<string, string>();
    const defaults = new Map<string, string>();
    for (const [key, value] of query) {
      const isDefault = key.startsWith(SOURCE_DEFAULT_PREFIX);
      const param = isDefault ? key.slice(SOURCE_DEFAULT_PREFIX.length) : key;
      if (!Object.hasOwn(properties, param)) {
        // A control no parameter of this source takes feeds nothing.
        if (isDefault) continue;
        return {
          error: {
            param,
            message:
              declared.length === 0
                ? reason("noParams", { source: name, param })
                : reason("unknownParam", { source: name, param, params: declared.join(", ") }),
          },
        };
      }
      const into = isDefault ? defaults : own;
      if (into.has(param))
        return { error: { param, message: reason("repeatedParam", { source: name, param: key }) } };
      if (value.length > SOURCE_LIMITS.valueChars)
        return {
          error: {
            param,
            message: reason("valueTooLong", { source: name, param, cap: SOURCE_LIMITS.valueChars }),
          },
        };
      if (value.startsWith("$"))
        return { error: { param, message: reason("reservedValue", { source: name, param }) } };
      into.set(param, value);
    }

    const raw: Record<string, string> = {};
    const input: Record<string, unknown> = {};
    for (const param of declared) {
      const value = own.get(param) ?? defaults.get(param);
      const property = properties[param] ?? {};
      if (value === undefined) {
        if (property.default !== undefined) input[param] = property.default;
        continue;
      }
      raw[param] = value;
      // Coercion reads "" as 0: a number left empty is a mistake, never a zero.
      if (value === "" && (property.type === "integer" || property.type === "number"))
        return {
          error: {
            param,
            message: reason("invalidValue", {
              source: name,
              param,
              value,
              problem: problemWords("type", "", property),
            }),
          },
        };
      input[param] = property.type === "array" ? (value === "" ? [] : value.split(",")) : value;
    }
    const parsed = this.validator(definition).parse(input);
    if (parsed.ok) return { value: parsed.value as Record<string, unknown> };
    const error = parsed.errors[0] ?? { path: "", keyword: "", message: "invalid" };
    const required = (definition.params as { required?: unknown }).required;
    if (error.keyword === "required" && Array.isArray(required)) {
      const missing = required.find((param) => typeof param === "string" && !(param in input)) as
        string | undefined;
      if (missing)
        return {
          error: {
            param: missing,
            message: reason("missingParam", { source: name, param: missing }),
          },
        };
    }
    const param = error.path.split("/")[1] ?? "";
    const property = properties[param] ?? {};
    const choices = enumOf(property.type === "array" ? property.items : property);
    const value = raw[param] ?? "";
    return {
      error: {
        param,
        message: choices
          ? reason("notOffered", { source: name, param, value, choices: listWords(choices) })
          : reason("invalidValue", {
              source: name,
              param,
              value,
              problem: problemWords(error.keyword, error.message, property),
            }),
      },
    };
  }

  private validator(definition: DataSourceDefinition): CoercingValidator {
    let validator = this.validators.get(definition);
    if (!validator) {
      validator = compile(definition.params, { coerce: true });
      this.validators.set(definition, validator);
    }
    return validator;
  }
}

/** The enabled source a path names, in the format its kind answers. */
function findSource(
  sources: readonly HostedSource[],
  sourceSegment: string,
  file: string,
): HostedSource | { error: { code: SourceErrorCode; message: string } } {
  let decodedSource: string;
  let decodedFile: string;
  try {
    decodedSource = decodeURIComponent(sourceSegment);
    decodedFile = decodeURIComponent(file);
  } catch {
    decodedSource = sourceSegment;
    decodedFile = file;
  }
  const dot = decodedFile.lastIndexOf(".");
  const dataset = dot === -1 ? decodedFile : decodedFile.slice(0, dot);
  const extension = dot === -1 ? undefined : decodedFile.slice(dot + 1);
  const name = `${decodedSource}/${dataset}`;
  const shown = name.length > 80 ? `${name.slice(0, 80)}…` : name;
  // A name outside the grammar (`..`, `%2F`, a long one) can name no source: the same answer.
  const hosted = new RegExp(SOURCE_NAME_PATTERN).test(name)
    ? sources.find((source) => source.definition.name === name)
    : undefined;
  if (!hosted) {
    const suggestion = closest(
      name,
      sources.map((source) => source.definition.name),
    );
    return {
      error: {
        code: "unknown_data_source",
        message: suggestion
          ? reason("unknownDataSourceSuggestion", { source: shown, suggestion })
          : reason("unknownDataSource", { source: shown }),
      },
    };
  }
  const kind = hosted.definition.kind;
  if (extension !== SOURCE_FORMATS[kind].extension)
    return {
      error: { code: "wrong_format", message: reason(WRONG_FORMAT_REASON[kind], { source: name }) },
    };
  return hosted;
}

/**
 * Places for running reads: `readsPerSource` of one source and `reads` in all, for the whole
 * server. A read waits for a place at most its own time limit, in arrival order.
 */
class ReadSlots {
  private readonly running = new Map<string, number>();
  private total = 0;
  private waiting: { name: string; take: () => void }[] = [];

  /** A place for one read of `name`: its release, or undefined when none came free in `waitMs`. */
  acquire(name: string, waitMs: number): Promise<(() => void) | undefined> {
    if (this.isFree(name)) return Promise.resolve(this.take(name));
    return new Promise((resolve) => {
      const waiter = {
        name,
        take: () => {
          clearTimeout(timer);
          resolve(this.take(name));
        },
      };
      const timer = setTimeout(() => {
        this.waiting = this.waiting.filter((entry) => entry !== waiter);
        resolve(undefined);
      }, waitMs);
      this.waiting.push(waiter);
    });
  }

  private isFree(name: string): boolean {
    return (
      this.total < SOURCE_LIMITS.reads &&
      (this.running.get(name) ?? 0) < SOURCE_LIMITS.readsPerSource
    );
  }

  private take(name: string): () => void {
    this.total++;
    this.running.set(name, (this.running.get(name) ?? 0) + 1);
    let released = false;
    return () => {
      if (released) return;
      released = true;
      this.total--;
      const left = (this.running.get(name) ?? 1) - 1;
      if (left > 0) this.running.set(name, left);
      else this.running.delete(name);
      // The first waiter the freed place fits; one of another source may still be blocked.
      const next = this.waiting.find((entry) => this.isFree(entry.name));
      if (!next) return;
      this.waiting = this.waiting.filter((entry) => entry !== next);
      next.take();
    };
  }
}

/** Runs one read under its time limit and turns its answer into served bytes. */
async function run(
  definition: DataSourceDefinition,
  params: Record<string, unknown>,
  slots: ReadSlots,
): Promise<Outcome> {
  const name = definition.name;
  const release = await slots.acquire(name, definition.timeoutMs);
  if (!release) {
    log.warn("sources.read_busy", { source: name });
    return { error: { code: "busy", message: reason("busy", { source: name }) } };
  }
  const controller = new AbortController();
  let timer: NodeJS.Timeout | undefined;
  const timedOut = new Promise<"timeout">((resolve) => {
    timer = setTimeout(() => resolve("timeout"), definition.timeoutMs);
  });
  // The place is the read's until `read` itself settles, however long past its limit.
  const reading = (async () => definition.read(params, { signal: controller.signal }))();
  void reading.then(release, release);
  let answer: DataSourceAnswer | "timeout";
  try {
    answer = await Promise.race([reading, timedOut]);
  } catch (error) {
    if (error instanceof DataSourceError)
      return { error: { code: "refused", message: error.message } };
    log.error("sources.read_failed", { source: name, message: safeErrorMessage(error) });
    return { error: { code: "failed", message: reason("failed", { source: name }) } };
  } finally {
    clearTimeout(timer);
  }
  if (answer === "timeout") {
    controller.abort(new Error(`${name} ran past ${definition.timeoutMs} ms`));
    log.warn("sources.read_timeout", { source: name, timeoutMs: definition.timeoutMs });
    return {
      error: {
        code: "timeout",
        message: reason("timeout", { source: name, seconds: definition.timeoutMs / 1000 }),
      },
    };
  }
  try {
    return {
      answer:
        definition.kind === "audio"
          ? await serveTrack(definition, answer)
          : serve(definition, answer),
    };
  } catch (error) {
    if (error instanceof TooLarge) return { error: { code: "too_large", message: error.message } };
    // The message names what was wrong with the answer, never the file's path.
    log.error("sources.answer_invalid", { source: name, message: safeErrorMessage(error) });
    return { error: { code: "failed", message: reason("failed", { source: name }) } };
  }
}

class TooLarge extends Error {}

/**
 * The track an audio source answered, checked: an absolute path to a regular, readable file of
 * an audio type the server serves (`file-serving-policy.ts`), by the file the path resolves to.
 * The name the source gave does not decide it: a link `song.mp3 -> /etc/hosts` is not audio.
 * Throws on anything else, which the device sees as "did not answer".
 */
async function serveTrack(definition: DataSourceDefinition, answer: unknown): Promise<TrackAnswer> {
  if (!isRecord(answer) || !isRecord(answer.audio))
    throw new Error("read() answered no audio object");
  const { file, title, artist, album } = answer.audio;
  if (typeof file !== "string" || !isAbsolute(file) || file.includes("\0"))
    throw new Error("read() answered an audio.file that is not an absolute path");
  let filePath: string;
  try {
    filePath = await realpath(file);
  } catch {
    throw new Error("read() answered an audio.file that does not exist");
  }
  const servable = await statServableFile(filePath, filePath, { wholeRead: false });
  if (servable.kind !== "ok")
    throw new Error(`read() answered an audio.file the server cannot serve (${servable.kind})`);
  if (fileKindOfContentType(servable.file.contentType) !== "audio")
    throw new Error("read() answered an audio.file that is not of an audio type the server serves");
  const words: { title?: string; artist?: string; album?: string } = {};
  for (const [key, value] of [
    ["title", title],
    ["artist", artist],
    ["album", album],
  ] as const) {
    const text = typeof value === "string" ? sanitizeText(value) : undefined;
    if (text !== undefined) words[key] = text;
  }
  const track: ServedTrack = {
    source: definition.name,
    filePath,
    contentType: servable.file.contentType,
    size: servable.file.size,
    words,
  };
  return {
    track,
    size: Buffer.byteLength(JSON.stringify(track)),
    ...maxAgeOf(answer),
  };
}

/**
 * A track's label in the `MediaInfo` shape the file route answers: the file's own length, format
 * and cover, with the answer's words over its tags.
 */
export function trackLabel(track: ServedTrack, info: MediaInfo): MediaInfo {
  const label: MediaInfo = { ...info };
  const tags = { ...info.tags, ...track.words };
  if (Object.keys(tags).length > 0) label.tags = tags;
  return label;
}

/** A track whose file went away after its answer was kept: the read did not answer. */
export function trackGone(track: ServedTrack): SourceReply {
  return failure("failed", reason("failed", { source: track.source }));
}

/** The answer's bytes in its kind's format, within the caps. Throws on a malformed answer. */
function serve(definition: DataSourceDefinition, answer: unknown): Served {
  const name = definition.name;
  if (!isRecord(answer)) throw new Error("read() did not answer an object");
  let body: string;
  if (definition.kind === "rows") {
    const rows = answer.rows;
    if (!Array.isArray(rows)) throw new Error("read() answered no rows array");
    if (rows.length > SOURCE_LIMITS.rows)
      throw new TooLarge(
        reason("tooManyRows", { source: name, rows: rows.length, cap: SOURCE_LIMITS.rows }),
      );
    body = csv(Object.keys(definition.columns), rows);
  } else {
    const geojson = answer.geojson;
    if (!isRecord(geojson) || typeof geojson.type !== "string")
      throw new Error("read() answered no GeoJSON object");
    body = JSON.stringify(geojson);
  }
  const size = Buffer.byteLength(body);
  if (size > SOURCE_LIMITS.bytes)
    throw new TooLarge(
      reason("tooLarge", {
        source: name,
        size: bytesWords(size),
        cap: bytesWords(SOURCE_LIMITS.bytes),
      }),
    );
  return {
    body,
    size,
    etag: `"${createHash("sha256").update(body).digest("base64url").slice(0, 27)}"`,
    contentType: SOURCE_FORMATS[definition.kind].contentType,
    ...maxAgeOf(answer),
  };
}

/** The answer's `maxAge` in whole seconds within HTTP's ceiling, when it names a positive one. */
function maxAgeOf(answer: Record<string, unknown>): { maxAge?: number } {
  const maxAge =
    typeof answer.maxAge === "number" && Number.isFinite(answer.maxAge) && answer.maxAge > 0
      ? Math.min(Math.ceil(answer.maxAge), SOURCE_LIMITS.maxAgeSeconds)
      : undefined;
  return maxAge ? { maxAge } : {};
}

/** RFC 4180 CSV with `columns` as its header; a key outside them is left out. */
function csv(columns: readonly string[], rows: readonly unknown[]): string {
  const lines = [columns.map(cell).join(",")];
  rows.forEach((row, index) => {
    if (!isRecord(row)) throw new Error(`row ${index} is not an object`);
    lines.push(
      columns
        .map((column) => {
          const value = row[column];
          if (value === null || value === undefined) return "";
          if (typeof value === "number") return Number.isFinite(value) ? String(value) : "";
          if (typeof value === "boolean") return String(value);
          if (typeof value === "string") return cell(value);
          throw new Error(`row ${index} column ${column} is not a string, number, boolean or null`);
        })
        .join(","),
    );
  });
  return `${lines.join("\n")}\n`;
}

const cell = (text: string): string =>
  /[",\n\r]/.test(text) ? `"${text.replaceAll('"', '""')}"` : text;

function reply(answer: Served, ifNoneMatch: string | undefined): SourceReply {
  const headers = {
    ETag: answer.etag,
    "Cache-Control": answer.maxAge ? `private, max-age=${answer.maxAge}` : "private, no-cache",
  };
  if (ifNoneMatch && matches(ifNoneMatch, answer.etag)) return { status: 304, headers };
  return {
    status: 200,
    headers: { ...headers, "Content-Type": answer.contentType },
    body: answer.body,
  };
}

/** Whether an `If-None-Match` list names `etag` (weak comparison, as for a GET). */
function matches(header: string, etag: string): boolean {
  return header
    .split(",")
    .map((tag) => tag.trim().replace(/^W\//, ""))
    .some((tag) => tag === "*" || tag === etag);
}

function failure(code: SourceErrorCode, message: string, param?: string): SourceReply {
  const body: SourceErrorBody = { error: { code, message, ...(param ? { param } : {}) } };
  return {
    status: SOURCE_ERROR_STATUS[code],
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
    body: JSON.stringify(body),
  };
}

/** Parameters in one order, so the same read has one cache key. */
function canonical(params: Record<string, unknown>): string {
  return JSON.stringify(
    Object.keys(params)
      .sort()
      .map((key) => [key, params[key]]),
  );
}

function enumOf(schema: unknown): string[] | undefined {
  return isRecord(schema) && Array.isArray(schema.enum) ? schema.enum.map(String) : undefined;
}

/** A validation failure in words: "at most 100", "a whole number". */
function problemWords(keyword: string, message: string, property: Record<string, unknown>): string {
  const schema = property.type === "array" && isRecord(property.items) ? property.items : property;
  switch (keyword) {
    case "type":
      return schema.type === "integer"
        ? "write a whole number"
        : schema.type === "number"
          ? "write a number"
          : schema.type === "boolean"
            ? "write true or false"
            : message;
    case "minimum":
      return `at least ${String(schema.minimum)}`;
    case "maximum":
      return `at most ${String(schema.maximum)}`;
    case "exclusiveMinimum":
      return `more than ${String(schema.exclusiveMinimum)}`;
    case "exclusiveMaximum":
      return `less than ${String(schema.exclusiveMaximum)}`;
    case "minLength":
      return `at least ${String(schema.minLength)} characters`;
    case "maxLength":
      return `at most ${String(schema.maxLength)} characters`;
    case "pattern":
      return `it must match ${String(schema.pattern)}`;
    case "maxItems":
      return `at most ${String(property.maxItems)} items`;
    case "minItems":
      return `at least ${String(property.minItems)} items`;
    default:
      return message;
  }
}

/** The name closest to `name` by edit distance, when it is close enough to be a typo. */
function closest(name: string, names: readonly string[]): string | undefined {
  let best: { name: string; distance: number } | undefined;
  for (const candidate of names) {
    const distance = editDistance(name, candidate);
    if (!best || distance < best.distance) best = { name: candidate, distance };
  }
  return best && best.distance <= Math.max(2, Math.floor(name.length / 4)) ? best.name : undefined;
}

function editDistance(a: string, b: string): number {
  let previous = Array.from({ length: b.length + 1 }, (_, index) => index);
  for (let i = 1; i <= a.length; i++) {
    const current = [i];
    for (let j = 1; j <= b.length; j++)
      current[j] = Math.min(
        (previous[j] ?? 0) + 1,
        (current[j - 1] ?? 0) + 1,
        (previous[j - 1] ?? 0) + (a[i - 1] === b[j - 1] ? 0 : 1),
      );
    previous = current;
  }
  return previous[b.length] ?? 0;
}
