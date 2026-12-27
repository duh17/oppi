// The app's diagnostics, kept on this computer as an Oppi server keeps them: what the app measured, its crash reports and
// its log, sent only by a paired device whose person turned on Send Diagnostics. Nobody reads them back by the plugin.

import { rmSync } from "node:fs";
import { join } from "node:path";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { TelemetryEventWriter, TelemetryUploads } from "../core/oppi.js";

/** For each of the four files of a day. What comes past it is dropped. */
const DAY_MAX = 50 * 1024 * 1024;
const DAYS = 14;
/** The largest upload: the app sends up to 30 reports of MetricKit at once, and one of a crash is some 100 KB. */
const BODY_MAX = 8 * 1024 * 1024;

type Answer = { readonly status: number; readonly body: object };

export class Diagnostics {
  readonly #folder: string;
  #writer!: TelemetryEventWriter;
  #uploads!: TelemetryUploads;
  readonly #log: (words: string) => void;
  /** Whether the last upload couldn't be written: said once, not at each try of the app. */
  #failing = false;

  /** `folder`: the plugin's own among Pi's data. */
  constructor(folder: string, log: (words: string) => void) {
    this.#log = log;
    this.#folder = join(folder, "diagnostics");
    this.#begin();
  }

  /** A writer that has written nothing: it remembers how full each file of the day is. */
  #begin(): void {
    const say = (event: string, context: object = {}) => this.#log(`${event} ${JSON.stringify(context)}`);
    this.#writer = new TelemetryEventWriter(join(this.#folder, "telemetry"), { log: { warn: say, error: say }, limits: { retentionDays: DAYS, maxBytes: DAY_MAX } });
    this.#uploads = new TelemetryUploads(this.#writer, { log: { warn: say, error: say }, strict: true });
  }

  /** The app's three uploads by their paths. */
  readonly routes: Readonly<Record<string, (request: HttpRequest) => Promise<Answer>>> = {
    "/telemetry/events": (request) => this.#take(request, (body) => this.#uploads.events(body)),
    "/telemetry/metrickit": (request) => this.#take(request, (body) => this.#uploads.metricKit(body)),
    "/telemetry/client-logs": (request) => this.#take(request, (body) => this.#uploads.clientLogs(body)),
  };

  async #take(request: HttpRequest, keep: (body: unknown) => Answer): Promise<Answer> {
    const body = await request.json(BODY_MAX);
    try {
      const answer = keep(body);
      this.#failing = false;
      return answer;
    } catch (error) {
      if (!this.#failing) this.#log(`keeping the app's diagnostics: ${error instanceof Error ? error.message : String(error)}`);
      this.#failing = true;
      // The app keeps them and tries again.
      return { status: 503, body: { error: "Can't keep diagnostics right now." } };
    }
  }

  /** Removes what is past its days. */
  prune(): void {
    this.#writer.pruneAll();
  }

  /** Removes all of it. */
  clear(): void {
    try {
      rmSync(this.#folder, { recursive: true, force: true });
    } catch (error) {
      this.#log(`removing the app's diagnostics: ${error instanceof Error ? error.message : String(error)}`);
    }
    this.#begin();
  }
}
