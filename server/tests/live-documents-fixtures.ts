import { join } from "node:path";
import { int, obj, oneOf, opt, str } from "@earendil-works/pi-schema";

import {
  listSources,
  SOURCE_DEFAULT_PREFIX,
  SOURCE_ERROR_STATUS,
  SOURCE_FORMATS,
  SOURCE_REASONS,
  SourceReader,
} from "../src/source-reads.js";
import {
  defineDataSource,
  DURATION_PATTERN,
  DURATION_UNITS_MS,
  SOURCE_COLUMN_PATTERN,
  SOURCE_LIMITS,
  SOURCE_NAME_PATTERN,
  SOURCE_PARAM_PATTERN,
  DataSourceError,
  type HostedSource,
} from "../src/sources.js";
import { FRONT_MATTER } from "./live-documents-front-matter.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/live-documents.json`: the `datasource:` path grammar, the answer formats (a table, a
 * map, a track), duration units, the limits core enforces, every error code with its status and
 * the reason templates, and real answers of `GET /data-sources` and
 * `GET /data-sources/{source}/{file}` from sample data sources run through the server's own
 * reader. A track's bytes are a file's, sent as the file route sends them, so only its refusals
 * are recorded here.
 *
 * Only this serializer defines the bytes. `live-documents-fixtures.test.ts` rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update` writes it.
 * The checker (`server/src/view-check/`, `oppi render`) reads the grammar, and the app's `LiveDocumentGrammar` is
 * tested against it and its answers (`LiveDocumentContractTests`).
 */
export const LIVE_DOCUMENTS_SNAPSHOT_FILE = join(PROTOCOL_DIR, "live-documents.json");

const NOW = Date.UTC(2026, 10, 28, 12, 0, 0);

/**
 * What a document may say beyond its paths. Only the app and the checker read a document (the
 * server never parses one), so these values are defined here and both are tested against them.
 */
const DOCUMENT = {
  /**
   * A block that asks again as its answer ages, wherever it is drawn: a chart whose spec says
   * `"usermeta": {"live": true}` (standard Vega-Lite, which other renderers ignore), and an
   * embedded table or map inside `::: {.live}`. A path takes no `#` part.
   */
  live: { usermetaKey: "usermeta", key: "live", class: "live" },
  /**
   * `"usermeta": {"headline": {"url": …, "key": …}}`: the chart's title is the value of the row
   * with that key in the stats table at `url`, over the chart's own title and the row's detail.
   */
  headline: { key: "headline", keys: ["url", "key"] },
  /** The app never asks one path again sooner than this, whatever `max-age` says. */
  refreshFloorSeconds: 5,
  /** A parameter the app fills from the device for every read, as a default. */
  deviceDefaults: ["tz"],
  controls: {
    /** The front matter key holding them: name → control, drawn in order. */
    key: "controls",
    max: 6,
    namePattern: SOURCE_PARAM_PATTERN,
    durationPattern: DURATION_PATTERN,
    types: {
      range: { keys: ["type", "default", "options"], alsoOffers: ["all"] },
      period: { keys: ["type", "default", "options"], alwaysOffers: ["auto"] },
      pick: { keys: ["type", "default", "options", "from", "value", "title", "all"] },
    },
    /** Rows of a `from` source read as a picker's options. */
    pickOptions: 200,
  },
  stats: {
    /** `::: {.stats}` around a table draws its rows as stats. */
    class: "stats",
    columns: ["key", "value", "detail", "tone"],
    tones: ["neutral", "accent", "success", "warning", "danger"],
  },
  /** The front matter `controls` are read from, and the documents both readers are tested on. */
  frontMatter: FRONT_MATTER,
} as const;

const series = defineDataSource({
  name: "sample/series",
  description: "One row per hour.",
  params: obj({
    range: opt(oneOf(["6h", "24h"], { default: "6h", description: "How far back." })),
    top: opt(int({ minimum: 1, maximum: 3, description: "At most this many rows." })),
    host: opt(str({ maxLength: 32 })),
  }),
  columns: { t: "Hour start, UTC ISO time", value: "Mean, %", note: "Words" },
  async read({ range, top, host }) {
    if (host === "off")
      throw new DataSourceError("Sampling is off. Turn it on in Server Settings.");
    const hours = range === "24h" ? 24 : 6;
    const rows = Array.from({ length: Math.min(hours, top ?? hours) }, (_, index) => ({
      t: new Date(NOW - (hours - index) * 3_600_000).toISOString(),
      value: index === 1 ? null : 10 + index,
      note: index === 0 ? 'first, "quoted"' : "",
    }));
    return { rows, maxAge: 30 };
  },
});

const route = defineDataSource({
  name: "sample/route",
  kind: "geojson",
  description: "A track.",
  params: obj({}),
  async read() {
    return {
      geojson: {
        type: "Feature",
        properties: {},
        geometry: {
          type: "LineString",
          coordinates: [
            [24.94, 60.17],
            [24.95, 60.18],
          ],
        },
      },
    };
  },
});

const slow = defineDataSource({
  name: "sample/slow",
  description: "Never answers in time.",
  params: obj({}),
  columns: { t: "Time" },
  timeoutMs: 1,
  read: () => new Promise(() => undefined),
});

/** A track: listed with its kind, and refused in words where a document writes a table's path. */
const track = defineDataSource({
  name: "sample/track",
  kind: "audio",
  description: "What plays now.",
  params: obj({}),
  read: async () => ({ audio: { file: "/nonexistent/track.mp3" } }),
});

const SOURCES: HostedSource[] = [series, route, slow, track].map((definition) => ({
  definition: definition as HostedSource["definition"],
  extension: "sample",
}));

/** One read as the app sees it: the path, the status, the headers it reads, and the body. */
async function answer(reader: SourceReader, path: string, ifNoneMatch?: string) {
  const url = new URL(`http://localhost${path}`);
  const [, , source, file] = url.pathname.split("/");
  const reply = await reader.read(SOURCES, {
    source: source ?? "",
    file: file ?? "",
    query: url.searchParams,
    pathBytes: Buffer.byteLength(path),
    ...(ifNoneMatch ? { ifNoneMatch } : {}),
  });
  const body =
    reply.body === undefined
      ? undefined
      : reply.headers["Content-Type"] === "text/csv; charset=utf-8"
        ? reply.body
        : (JSON.parse(reply.body) as unknown);
  return {
    request: `GET ${path}${ifNoneMatch ? ` (If-None-Match: ${ifNoneMatch})` : ""}`,
    status: reply.status,
    headers: reply.headers,
    ...(body === undefined ? {} : { body }),
  };
}

export async function buildLiveDocumentsFixture(): Promise<Record<string, unknown>> {
  const reader = new SourceReader(() => NOW);
  const csv = await answer(
    reader,
    "/data-sources/sample/series.csv?top=3&default.range=24h&default.zone=x",
  );
  const reads = [
    csv,
    await answer(
      reader,
      "/data-sources/sample/series.csv?top=3&default.range=24h",
      csv.headers.ETag,
    ),
    await answer(reader, "/data-sources/sample/route.geojson"),
    await answer(reader, "/data-sources/sampel/series.csv"),
    await answer(reader, "/data-sources/sample/series.csv?stat=avg"),
    await answer(reader, "/data-sources/sample/series.csv?range=7d"),
    await answer(reader, "/data-sources/sample/series.csv?top=9"),
    await answer(reader, "/data-sources/sample/series.csv?host=$host"),
    await answer(reader, "/data-sources/sample/route.csv"),
    await answer(reader, "/data-sources/sample/track.csv"),
    await answer(reader, "/data-sources/sample/series.audio"),
    await answer(reader, "/data-sources/sample/series.csv?host=off"),
    await answer(reader, "/data-sources/sample/slow.csv"),
  ];
  return {
    _meta: {
      description:
        "Data sources for live documents: the datasource: path grammar, the answer formats, duration units, the limits the server enforces, every error code with its HTTP status, the reason templates, what a document may say (controls, stats, the live and headline marks), and real answers from sample data sources. A track (format audio) is sent as its file's own audio type in byte ranges, as GET /files/current sends a file (ETag, If-Range), with its label (the media-info.json shape, the answer's words over the file's tags) at path.trackLabelRoute and its cover at path.trackCoverRoute. Built by server/tests/live-documents-fixtures.ts from server/src/sources.ts and server/src/source-reads.ts; server/tests/live-documents-fixtures.test.ts fails when the committed bytes differ. The checker behind oppi render (server/src/view-check/) reads the grammar; the app's LiveDocumentGrammar is tested against it.",
      source: "server/src/sources.ts",
    },
    path: {
      scheme: "datasource:",
      form: "datasource:<source>/<dataset>.<extension>?<param>=<value>&…",
      namePattern: SOURCE_NAME_PATTERN,
      paramPattern: SOURCE_PARAM_PATTERN,
      columnPattern: SOURCE_COLUMN_PATTERN,
      route: "/data-sources/<source>/<dataset>.<extension>",
      trackLabelRoute: "/data-sources/<source>/<dataset>.audio/media-info",
      trackCoverRoute: "/data-sources/<source>/<dataset>.audio/media-artwork",
      defaultPrefix: SOURCE_DEFAULT_PREFIX,
      reservedValuePrefix: "$",
      listSeparator: ",",
    },
    formats: SOURCE_FORMATS,
    durationUnitsMs: DURATION_UNITS_MS,
    limits: SOURCE_LIMITS,
    errors: SOURCE_ERROR_STATUS,
    reasons: SOURCE_REASONS,
    document: DOCUMENT,
    list: listSources(SOURCES),
    reads,
  };
}

export async function serializeLiveDocumentsFixture(): Promise<string> {
  return `${JSON.stringify(await buildLiveDocumentsFixture(), null, 2)}\n`;
}
