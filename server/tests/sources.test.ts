import { describe, expect, it, vi } from "vitest";
import { arr, int, obj, oneOf, opt, str } from "@earendil-works/pi-schema";

import { SourceReader, type SourceReply } from "../src/source-reads.js";
import {
  defineDataSource,
  DataSourceError,
  timeWindow,
  type HostedSource,
  type DataSourceAnswer,
  type DataSourceDefinition,
} from "../src/sources.js";

const hosted = (...definitions: DataSourceDefinition<never>[]): HostedSource[] =>
  definitions.map((definition) => ({
    definition: definition as unknown as DataSourceDefinition,
    extension: "test",
  }));

/** A rows source whose read records the params it got and answers `answer(params)`. */
function rowsSource(
  answer: (
    params: Record<string, unknown>,
  ) => DataSourceAnswer | Promise<DataSourceAnswer> = () => ({
    rows: [{ t: "a", v: 1 }],
  }),
  options: { timeoutMs?: number } = {},
) {
  const calls: Record<string, unknown>[] = [];
  const definition = defineDataSource({
    name: "metrics/series",
    description: "Samples.",
    params: obj({
      range: opt(str({ default: "24h", maxLength: 8 })),
      period: opt(oneOf(["auto", "1m", "5m"], { default: "auto" })),
      top: opt(int({ minimum: 1, maximum: 100 })),
      hosts: opt(arr(str())),
    }),
    columns: { t: "Time", v: "Value" },
    ...options,
    async read(params, context) {
      calls.push({ ...params, signal: context.signal });
      return answer(params);
    },
  });
  return { definition, calls };
}

function read(
  reader: SourceReader,
  sources: HostedSource[],
  path: string,
  ifNoneMatch?: string,
): Promise<SourceReply> {
  const url = new URL(`http://localhost${path}`);
  const [, , source = "", file = ""] = url.pathname.split("/");
  return reader.read(sources, {
    source,
    file,
    query: url.searchParams,
    pathBytes: Buffer.byteLength(path),
    ...(ifNoneMatch ? { ifNoneMatch } : {}),
  });
}

const errorOf = (reply: SourceReply) =>
  (JSON.parse(reply.body ?? "{}") as { error: { code: string; message: string; param?: string } })
    .error;

describe("source reads: parameters", () => {
  it("coerces strings to the declared types, fills defaults, and lets the block's own value win", async () => {
    const { definition, calls } = rowsSource();
    const reply = await read(
      new SourceReader(),
      hosted(definition),
      "/data-sources/metrics/series.csv?top=10&hosts=a,b&default.range=7d&default.top=3&default.zone=x",
    );
    expect(reply.status).toBe(200);
    const { signal: _signal, ...params } = calls[0]!;
    // `top` is the block's own; `range` comes from the control; `period` from its default; a
    // control no parameter takes (`zone`) feeds nothing.
    expect(params).toEqual({ top: 10, hosts: ["a", "b"], range: "7d", period: "auto" });
  });

  it("words every refusal by the parameter at fault, before the source runs", async () => {
    const { definition, calls } = rowsSource();
    const sources = hosted(definition);
    const reader = new SourceReader();
    const cases: [string, string, string | undefined][] = [
      [
        "?stat=avg",
        'metrics/series takes range, period, top, hosts; "stat" is not one of them',
        "stat",
      ],
      ["?period=10m", 'metrics/series: period is "10m"; choose auto, 1m or 5m', "period"],
      ["?top=500", 'metrics/series: top is "500"; at most 100', "top"],
      ["?top=many", 'metrics/series: top is "many"; write a whole number', "top"],
      // Coercion alone would read an empty number as 0.
      ["?top=", 'metrics/series: top is ""; write a whole number', "top"],
      ["?default.top=", 'metrics/series: top is ""; write a whole number', "top"],
      ["?range=123456789", 'metrics/series: range is "123456789"; at most 8 characters', "range"],
      ["?range=$range", 'metrics/series: range starts with "$", which is reserved', "range"],
      ["?top=1&top=2", "metrics/series: top is given twice", "top"],
      [`?range=${"x".repeat(257)}`, "metrics/series: range is longer than 256 characters", "range"],
    ];
    for (const [query, message, param] of cases) {
      const reply = await read(reader, sources, `/data-sources/metrics/series.csv${query}`);
      expect(reply.status, query).toBe(400);
      expect(errorOf(reply), query).toEqual({ code: "invalid_param", message, param });
    }
    const long = await read(
      reader,
      sources,
      `/data-sources/metrics/series.csv?${"a=1&".repeat(600)}`,
    );
    expect(errorOf(long)).toMatchObject({
      code: "invalid_param",
      message: expect.stringMatching(/^the path is 2,4\d\d bytes \(limit 2,048\)$/),
    });
    expect(calls).toEqual([]);
  });

  it("names a source with no parameters as taking none", async () => {
    const definition = defineDataSource({
      name: "metrics/now",
      description: "Now.",
      params: obj({}),
      columns: { key: "Key" },
      read: async () => ({ rows: [] }),
    });
    const reply = await read(
      new SourceReader(),
      hosted(definition),
      "/data-sources/metrics/now.csv?stat=1",
    );
    expect(errorOf(reply).message).toBe(
      'metrics/now takes no parameters; "stat" is not one of them',
    );
  });
});

describe("source reads: names and formats", () => {
  it("answers unknown_data_source for a missing name, suggesting a close one, and for any path outside the grammar", async () => {
    const { definition, calls } = rowsSource();
    const sources = hosted(definition);
    const reader = new SourceReader();
    const typo = await read(reader, sources, "/data-sources/metric/series.csv");
    expect(typo.status).toBe(404);
    expect(errorOf(typo)).toEqual({
      code: "unknown_data_source",
      message: 'no data source "metric/series" on this server; did you mean "metrics/series"?',
    });
    for (const path of [
      "/data-sources/../series.csv",
      "/data-sources/%2E%2E/series.csv",
      "/data-sources/metrics/..%2Fseries.csv",
      "/data-sources/metrics%2Fseries/x.csv",
      "/data-sources/Metrics/series.csv",
      "/data-sources/weather/today.csv",
    ]) {
      const reply = await read(reader, sources, path);
      expect(reply.status, path).toBe(404);
      expect(errorOf(reply).code, path).toBe("unknown_data_source");
    }
    expect(calls).toEqual([]);
  });

  it("answers wrong_format with the path to write", async () => {
    const { definition } = rowsSource();
    const map = defineDataSource({
      name: "kypu/route",
      kind: "geojson",
      description: "A track.",
      params: obj({}),
      read: async () => ({ geojson: { type: "FeatureCollection", features: [] } }),
    });
    const reader = new SourceReader();
    const asCsv = await read(reader, hosted(definition, map), "/data-sources/kypu/route.csv");
    expect(asCsv.status).toBe(406);
    expect(errorOf(asCsv).message).toBe("kypu/route is a map; write kypu/route.geojson");
    const asJson = await read(reader, hosted(definition, map), "/data-sources/metrics/series.json");
    expect(errorOf(asJson).message).toBe("metrics/series is a table; write metrics/series.csv");
    const geojson = await read(reader, hosted(definition, map), "/data-sources/kypu/route.geojson");
    expect(geojson.status).toBe(200);
    expect(geojson.headers["Content-Type"]).toBe("application/geo+json");
    expect(JSON.parse(geojson.body ?? "")).toEqual({ type: "FeatureCollection", features: [] });
  });
});

describe("source reads: answers", () => {
  it("writes CSV in the declared column order, quoting where needed and leaving gaps empty", async () => {
    const { definition } = rowsSource(() => ({
      rows: [
        { v: 1.5, t: 'a, "b"', extra: "dropped" },
        { t: "line\nbreak", v: null },
        { t: "x", v: Number.NaN },
      ],
    }));
    const reply = await read(
      new SourceReader(),
      hosted(definition),
      "/data-sources/metrics/series.csv",
    );
    expect(reply.headers["Content-Type"]).toBe("text/csv; charset=utf-8");
    expect(reply.body).toBe('t,v\n"a, ""b""",1.5\n"line\nbreak",\nx,\n');
  });

  it("serves a refusal in the source's words, and any other throw without its detail", async () => {
    const reader = new SourceReader();
    const refused = rowsSource(() => {
      throw new DataSourceError("Sampling is off. Turn it on in Server Settings.");
    });
    const reply = await read(
      reader,
      hosted(refused.definition),
      "/data-sources/metrics/series.csv",
    );
    expect(reply.status).toBe(422);
    expect(errorOf(reply)).toEqual({
      code: "refused",
      message: "Sampling is off. Turn it on in Server Settings.",
    });

    const broken = rowsSource(() => {
      throw new Error("ENOENT: /Users/someone/.config/secret.db");
    });
    const failed = await read(
      reader,
      hosted(broken.definition),
      "/data-sources/metrics/series.csv",
    );
    expect(failed.status).toBe(500);
    expect(failed.body).not.toContain("/Users");
    expect(errorOf(failed)).toEqual({ code: "failed", message: "metrics/series did not answer" });

    const malformed = rowsSource(() => ({ rows: [{ t: { nested: true } }] }) as never);
    expect(
      errorOf(await read(reader, hosted(malformed.definition), "/data-sources/metrics/series.csv"))
        .code,
    ).toBe("failed");
  });

  it("stops a read at its time limit and aborts its signal", async () => {
    const { definition, calls } = rowsSource(() => new Promise(() => undefined), { timeoutMs: 20 });
    const reply = await read(
      new SourceReader(),
      hosted(definition),
      "/data-sources/metrics/series.csv",
    );
    expect(reply.status).toBe(504);
    expect(errorOf(reply)).toEqual({
      code: "timeout",
      message: "metrics/series did not answer (0.02 s)",
    });
    expect((calls[0]?.signal as AbortSignal).aborted).toBe(true);
  });

  it("refuses an answer over the row or byte cap", async () => {
    const reader = new SourceReader();
    const many = rowsSource(() => ({
      rows: Array.from({ length: 10_001 }, () => ({ t: "a", v: 1 })),
    }));
    const rows = await read(reader, hosted(many.definition), "/data-sources/metrics/series.csv");
    expect(rows.status).toBe(413);
    expect(errorOf(rows)).toEqual({
      code: "too_large",
      message: "metrics/series: 10,001 rows (limit 10,000); narrow its parameters",
    });
    const wide = rowsSource(() => ({
      rows: Array.from({ length: 300 }, () => ({ t: "x".repeat(8_000) })),
    }));
    const bytes = await read(reader, hosted(wide.definition), "/data-sources/metrics/series.csv");
    expect(errorOf(bytes)).toEqual({
      code: "too_large",
      message: "metrics/series: 2.3 MB (limit 2.0 MB)",
    });
  });
});

describe("source reads: load", () => {
  it("bounds one source's running reads, counting a read past its limit until it settles", async () => {
    const settle: (() => void)[] = [];
    // The first four ignore their abort signal, as a careless source does; later reads answer.
    const { definition, calls } = rowsSource(
      () =>
        settle.length < 4
          ? new Promise<DataSourceAnswer>((resolve) =>
              settle.push(() => resolve({ rows: [{ t: "a" }] })),
            )
          : { rows: [{ t: "b" }] },
      { timeoutMs: 20 },
    );
    const sources = hosted(definition);
    const reader = new SourceReader();
    const stuck = await Promise.all(
      [1, 2, 3, 4].map((top) =>
        read(reader, sources, `/data-sources/metrics/series.csv?top=${top}`),
      ),
    );
    expect(stuck.map((reply) => reply.status)).toEqual([504, 504, 504, 504]);

    // All four still run: a fifth waits its own limit for a place, then is refused unrun.
    const fifth = await read(reader, sources, "/data-sources/metrics/series.csv?top=5");
    expect(fifth.status).toBe(503);
    expect(errorOf(fifth)).toEqual({
      code: "busy",
      message: "metrics/series is busy; ask again in a moment",
    });
    expect(calls).toHaveLength(4);

    // A read that settles frees its place for one that waits.
    const waiting = read(reader, sources, "/data-sources/metrics/series.csv?top=6");
    settle[0]?.();
    expect((await waiting).status).toBe(200);
    expect(calls).toHaveLength(5);
  });

  it("bounds the kept answers by their bytes, dropping the oldest", async () => {
    // About 1.9 MB an answer: nine of them pass the 16 MB the cache holds.
    const { definition, calls } = rowsSource(() => ({
      rows: Array.from({ length: 240 }, () => ({ t: "x".repeat(8_000) })),
      maxAge: 600,
    }));
    const sources = hosted(definition);
    const reader = new SourceReader();
    for (let top = 1; top <= 9; top++)
      expect(
        (await read(reader, sources, `/data-sources/metrics/series.csv?top=${top}`)).status,
      ).toBe(200);
    expect(calls).toHaveLength(9);
    await read(reader, sources, "/data-sources/metrics/series.csv?top=9");
    expect(calls).toHaveLength(9);
    await read(reader, sources, "/data-sources/metrics/series.csv?top=1");
    expect(calls).toHaveLength(10);
  });
});

describe("source reads: freshness", () => {
  it("serves no max-age past HTTP's ceiling", async () => {
    const { definition } = rowsSource(() => ({ rows: [], maxAge: 1e12 }));
    const reply = await read(
      new SourceReader(),
      hosted(definition),
      "/data-sources/metrics/series.csv",
    );
    expect(reply.headers["Cache-Control"]).toBe("private, max-age=2147483648");
  });

  it("answers 304 to its own ETag, and reuses an answer only while its maxAge lasts", async () => {
    let now = 1_000_000;
    let value = 1;
    const { definition, calls } = rowsSource(() => ({ rows: [{ t: "a", v: value }], maxAge: 30 }));
    const sources = hosted(definition);
    const reader = new SourceReader(() => now);
    const first = await read(reader, sources, "/data-sources/metrics/series.csv?range=1h&top=5");
    expect(first.headers["Cache-Control"]).toBe("private, max-age=30");
    const etag = first.headers.ETag!;
    expect(etag).toMatch(/^"[A-Za-z0-9_-]{27}"$/);

    // The same read, its parameters in another order, ten seconds on: the kept answer.
    now += 10_000;
    value = 2;
    const again = await read(
      reader,
      sources,
      "/data-sources/metrics/series.csv?top=5&range=1h",
      etag,
    );
    expect(again).toEqual({
      status: 304,
      headers: { ETag: etag, "Cache-Control": "private, max-age=20" },
    });
    expect(calls).toHaveLength(1);

    // Past its maxAge the source runs again; new bytes are a new ETag.
    now += 21_000;
    const fresh = await read(
      reader,
      sources,
      "/data-sources/metrics/series.csv?top=5&range=1h",
      etag,
    );
    expect(fresh.status).toBe(200);
    expect(fresh.headers.ETag).not.toBe(etag);
    expect(calls).toHaveLength(2);
  });

  it("shares one run between identical reads in flight, and says no-cache without a maxAge", async () => {
    let release: (answer: DataSourceAnswer) => void = () => undefined;
    const { definition, calls } = rowsSource(
      () => new Promise<DataSourceAnswer>((resolve) => (release = resolve)),
    );
    const reader = new SourceReader();
    const a = read(reader, hosted(definition), "/data-sources/metrics/series.csv");
    const b = read(reader, hosted(definition), "/data-sources/metrics/series.csv");
    await vi.waitFor(() => expect(calls).toHaveLength(1));
    release({ rows: [{ t: "a", v: 1 }] });
    const [first, second] = await Promise.all([a, b]);
    expect(second).toEqual(first);
    expect(first.headers["Cache-Control"]).toBe("private, no-cache");
    // Nothing kept without a maxAge.
    void read(reader, hosted(definition), "/data-sources/metrics/series.csv");
    await vi.waitFor(() => expect(calls).toHaveLength(2));
  });
});

describe("defineDataSource", () => {
  it("refuses a declaration core could not check or serve", () => {
    const base = { description: "d", columns: { t: "T" }, read: async () => ({ rows: [] }) };
    expect(() => defineDataSource({ ...base, name: "../etc", params: obj({}) })).toThrow(
      /name must match/,
    );
    expect(() =>
      defineDataSource({ ...base, name: "a/b", params: obj({}, { open: true }) }),
    ).toThrow(/reject names/);
    expect(() =>
      defineDataSource({ ...base, name: "a/b", params: obj({ q: opt(obj({ x: str() })) }) }),
    ).toThrow(/param "q" must be/);
    expect(() => defineDataSource({ ...base, name: "a/b", params: obj({}), columns: {} })).toThrow(
      /no columns/,
    );
    expect(() =>
      defineDataSource({ ...base, name: "a/b", params: obj({}), timeoutMs: 60_000 }),
    ).toThrow(/timeoutMs/);
    expect(() =>
      defineDataSource({ ...base, name: "a/b", kind: "audio", params: obj({}) }),
    ).toThrow(/an audio data source has no columns/);
  });
});

describe("timeWindow", () => {
  const now = Date.UTC(2026, 10, 28, 12, 7, 0);
  const options = { periods: ["2h", "1m", "5m", "30m"], points: 360, maxRange: "30d", now };

  it("picks the shortest period that keeps the range within the points", () => {
    const pick = (range: string) => timeWindow({ range }, options).periodMs / 60_000;
    expect([pick("1h"), pick("24h"), pick("7d"), pick("30d")]).toEqual([1, 5, 30, 120]);
    expect(timeWindow({ range: "all", period: "auto" }, options).periodMs).toBe(7_200_000);
  });

  it("starts on a period boundary and moves the window back by shift", () => {
    const window = timeWindow({ range: "24h", period: "5m", shift: "7d" }, options);
    expect(window.shiftMs).toBe(7 * 86_400_000);
    expect(window.to).toBe(now - 7 * 86_400_000);
    expect(window.from % window.periodMs).toBe(0);
    expect(window.to - window.from).toBeGreaterThanOrEqual(86_400_000);
    expect(window.to - window.from).toBeLessThan(86_400_000 + 5 * 60_000);
  });

  it("refuses in words what it cannot read", () => {
    expect(() => timeWindow({ range: "2y" }, options)).toThrow(
      new DataSourceError("range 2y: at most 30d"),
    );
    expect(() => timeWindow({ range: "soon" }, options)).toThrow(/is not a duration/);
    expect(() => timeWindow({}, options)).toThrow(/range is missing/);
    expect(() => timeWindow({ range: "1h", period: "10m" }, options)).toThrow(
      new DataSourceError("period 10m: choose auto, 1m, 5m, 30m or 2h"),
    );
    expect(() =>
      timeWindow({ range: "30d", period: "1m" }, { ...options, maxRange: "90d" }),
    ).toThrow(
      new DataSourceError(
        "period 1m over 30d is 43,200 rows (limit 10,000); choose a longer period",
      ),
    );
    // `auto` falls back to the longest period, which may still be too many rows.
    expect(() => timeWindow({ range: "30d" }, { ...options, periods: ["1m"] })).toThrow(
      new DataSourceError(
        "period 1m over 30d is 43,200 rows (limit 10,000); choose a longer period",
      ),
    );
  });
});
