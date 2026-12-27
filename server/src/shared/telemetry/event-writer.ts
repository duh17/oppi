/**
 * Daily JSONL files for v2 telemetry event records, one line per event:
 *   diagnostics/telemetry/app-events-YYYY-MM-DD.jsonl     (uploaded by Apple clients)
 *   diagnostics/telemetry/server-events-YYYY-MM-DD.jsonl  (server emitters and resource samples)
 *
 * The upload route's own writer also appends `server.telemetry_dropped` records
 * to server-events; each writer instance counts the daily cap separately.
 *
 * Files are named by the server's UTC write date; readers filter by each
 * record's `ts`. Retention and daily byte caps come from the environment:
 *
 * | origin | retention (default)                        | daily cap                                  |
 * | app    | OPPI_CHAT_METRICS_RETENTION_DAYS (14)      | OPPI_TELEMETRY_DAILY_FILE_MAX_BYTES        |
 * | server | OPPI_SERVER_METRICS_RETENTION_DAYS (30)    | OPPI_SERVER_METRICS_DAILY_FILE_MAX_BYTES   |
 *
 * The daily cap bounds event volume, not resource history: `server.resources`
 * (one small record every 30 s, about 2 MB a day) is neither held to the cap nor
 * counted against it. The writer tracks the bytes of every other event in a file
 * itself (seeded from the file the first time a process writes to it), so a busy
 * day of ops events cannot starve the Server Metrics page of samples, and
 * resource samples cannot eat the ops budget.
 *
 * Pruning also removes the pre-v2 files (`chat-metrics-`, `server-ops-metrics-`,
 * `server-metrics-`) on their successor's retention so they age out. Nothing
 * reads or writes those files any more.
 *
 * The same writer owns the two other daily client uploads, one record per line,
 * named by the client's `generatedAt` and held to the app daily cap:
 *   metrickit-YYYY-MM-DD.jsonl   (OPPI_METRICKIT_RETENTION_DAYS, 14)
 *   client-logs-YYYY-MM-DD.jsonl (OPPI_CHAT_METRICS_RETENTION_DAYS, 14)
 */

import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

import {
  dateString,
  jsonlMaxBytesFromEnv,
  pruneOldJsonlFiles,
  retentionDaysFromEnv,
} from "../metric-utils.js";
import type { TelemetryEventRecord } from "../types/telemetry.js";
import type { TelemetryOrigin } from "./catalog.js";

const FILE_SUFFIX = ".jsonl";

/** Events written whatever the daily cap says: the Server Metrics history reads them. */
const CAP_EXEMPT_EVENTS: ReadonlySet<string> = new Set(["server.resources"]);

/** True for a stored line of a cap-exempt event. */
function isCapExemptLine(line: string): boolean {
  try {
    const name = (JSON.parse(line) as { name?: unknown }).name;
    return typeof name === "string" && CAP_EXEMPT_EVENTS.has(name);
  } catch {
    return false;
  }
}

/** The origins' event files plus the two client upload files. */
type TelemetryStream = TelemetryOrigin | "metrickit" | "client_logs";

const STREAM_FILES = {
  app: {
    prefix: "app-events-",
    legacyPrefixes: ["chat-metrics-"],
    retentionEnv: "OPPI_CHAT_METRICS_RETENTION_DAYS",
    defaultRetentionDays: 14,
    maxBytesEnv: "OPPI_TELEMETRY_DAILY_FILE_MAX_BYTES",
  },
  server: {
    prefix: "server-events-",
    legacyPrefixes: ["server-ops-metrics-", "server-metrics-"],
    retentionEnv: "OPPI_SERVER_METRICS_RETENTION_DAYS",
    defaultRetentionDays: 30,
    maxBytesEnv: "OPPI_SERVER_METRICS_DAILY_FILE_MAX_BYTES",
  },
  metrickit: {
    prefix: "metrickit-",
    legacyPrefixes: [],
    retentionEnv: "OPPI_METRICKIT_RETENTION_DAYS",
    defaultRetentionDays: 14,
    maxBytesEnv: "OPPI_TELEMETRY_DAILY_FILE_MAX_BYTES",
  },
  client_logs: {
    prefix: "client-logs-",
    legacyPrefixes: [],
    retentionEnv: "OPPI_CHAT_METRICS_RETENTION_DAYS",
    defaultRetentionDays: 14,
    maxBytesEnv: "OPPI_TELEMETRY_DAILY_FILE_MAX_BYTES",
  },
} as const satisfies Record<
  TelemetryStream,
  {
    prefix: string;
    legacyPrefixes: readonly string[];
    retentionEnv: string;
    defaultRetentionDays: number;
    maxBytesEnv: string;
  }
>;

/** File name of a stream's daily file for a UTC timestamp. */
export function telemetryEventFileName(stream: TelemetryStream, ts: number): string {
  return `${STREAM_FILES[stream].prefix}${dateString(ts)}${FILE_SUFFIX}`;
}

export interface TelemetryEventSink {
  write(origin: TelemetryOrigin, records: readonly TelemetryEventRecord[]): void;
}

export interface TelemetryLog {
  warn(event: string, context?: Record<string, unknown>): void;
  error(event: string, context?: Record<string, unknown>): void;
}

export interface TelemetryEventWriterOptions {
  log?: TelemetryLog;
  /** Instead of what the environment says, for every stream. `maxBytes` counts per daily file. */
  limits?: { readonly retentionDays: number; readonly maxBytes: number };
}

export class TelemetryEventWriter implements TelemetryEventSink {
  private readonly cappedFiles = new Set<string>();
  /** Bytes of cap-counted events per daily file, for this process's view of the file. */
  private readonly cappedBytes = new Map<string, number>();

  constructor(
    private readonly telemetryDir: string,
    private readonly options: TelemetryEventWriterOptions = {},
  ) {}

  /** Append records as one write. Best effort: logs and returns on failure. */
  write(origin: TelemetryOrigin, records: readonly TelemetryEventRecord[]): void {
    try {
      this.append(origin, Date.now(), records);
    } catch (err) {
      this.options.log?.error("telemetry_events.write.failed", {
        origin,
        error: err instanceof Error ? err.message : String(err),
      });
    }
  }

  /** As `write`, but a failure throws: whoever sent the records then keeps them. */
  writeOrThrow(origin: TelemetryOrigin, records: readonly TelemetryEventRecord[]): void {
    this.append(origin, Date.now(), records);
  }

  /**
   * Append one client upload record to the stream's daily file for `ts`. Unlike
   * `write`, a failure throws: the upload route answers it rather than dropping
   * the client's only copy.
   */
  writeRecord(stream: "metrickit" | "client_logs", ts: number, record: unknown): void {
    this.append(stream, ts, [record]);
  }

  private append(stream: TelemetryStream, ts: number, records: readonly unknown[]): void {
    if (records.length === 0) return;
    if (!existsSync(this.telemetryDir)) {
      mkdirSync(this.telemetryDir, { recursive: true, mode: 0o700 });
    }
    const filePath = join(this.telemetryDir, telemetryEventFileName(stream, ts));
    let lines = "";
    let exemptLines = "";
    for (const record of records) {
      const line = `${JSON.stringify(record)}\n`;
      const name = (record as { name?: unknown }).name;
      if (typeof name === "string" && CAP_EXEMPT_EVENTS.has(name)) exemptLines += line;
      else lines += line;
    }
    if (exemptLines) appendFileSync(filePath, exemptLines, { encoding: "utf8", mode: 0o600 });
    if (lines) {
      const maxBytes =
        this.options.limits?.maxBytes ?? jsonlMaxBytesFromEnv(STREAM_FILES[stream].maxBytesEnv);
      if (!this.appendCounted(stream, filePath, lines, maxBytes))
        this.warnDailyCapOnce(filePath, maxBytes);
    }
    this.prune(stream);
  }

  /** Append cap-counted lines unless they would push the file's counted bytes past `maxBytes`. */
  private appendCounted(
    stream: TelemetryStream,
    filePath: string,
    lines: string,
    maxBytes: number | null,
  ): boolean {
    const lineBytes = Buffer.byteLength(lines, "utf8");
    if (maxBytes !== null) {
      const counted = this.countedBytes(stream, filePath);
      if (lineBytes > maxBytes || counted + lineBytes > maxBytes) return false;
    }
    appendFileSync(filePath, lines, { encoding: "utf8", mode: 0o600 });
    if (this.cappedBytes.has(filePath)) {
      this.cappedBytes.set(filePath, (this.cappedBytes.get(filePath) ?? 0) + lineBytes);
    }
    return true;
  }

  /** Bytes of the file's cap-counted lines; reads an existing file of server events once per process. */
  private countedBytes(stream: TelemetryStream, filePath: string): number {
    const known = this.cappedBytes.get(filePath);
    if (known !== undefined) return known;
    let counted = 0;
    if (stream !== "server") {
      // Every line of these counts.
      counted = statSync(filePath, { throwIfNoEntry: false })?.size ?? 0;
    } else if (existsSync(filePath)) {
      for (const line of readFileSync(filePath, "utf8").split("\n")) {
        if (line && !isCapExemptLine(line)) counted += Buffer.byteLength(line, "utf8") + 1;
      }
    }
    this.cappedBytes.set(filePath, counted);
    return counted;
  }

  /** Remove every stream's files past retention, for when nothing is written any more. */
  pruneAll(): void {
    for (const stream of Object.keys(STREAM_FILES) as TelemetryStream[]) this.prune(stream);
  }

  /** Remove a stream's files, and its legacy files, past retention. */
  prune(stream: TelemetryStream): void {
    const spec = STREAM_FILES[stream];
    const days =
      this.options.limits?.retentionDays ??
      retentionDaysFromEnv(spec.retentionEnv, spec.defaultRetentionDays);
    for (const prefix of [spec.prefix, ...spec.legacyPrefixes]) {
      pruneOldJsonlFiles(this.telemetryDir, prefix, FILE_SUFFIX, days);
    }
  }

  private warnDailyCapOnce(filePath: string, maxBytes: number | null): void {
    if (this.cappedFiles.has(filePath)) return;
    this.cappedFiles.add(filePath);
    this.options.log?.warn("telemetry_events.write.daily_file_cap_reached", { filePath, maxBytes });
  }
}
