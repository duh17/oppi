import { execFileSync } from "node:child_process";
import { EventEmitter } from "node:events";
import { cpSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import {
  bindOppiHost,
  type OppiDurableHost,
  type OppiServerMetricsHost,
} from "../src/durable-extension-api.js";
import { PluginHost } from "../src/plugin-host.js";
import { checkScreenPage, SCREENS_VERSION, sidebarEntryListed } from "../src/plugin-screens.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import {
  SERVER_METRIC_SERIES,
  type ServerMetricsHistory,
  type ServerMetricsRange,
  type ServerResourceRecord,
} from "../src/server-metrics-history.js";
import { SERVER_FEATURE_PRESETS } from "../src/server-features.js";
import type {
  ScreenMarkdownRow,
  ScreenPage,
  ScreensClientMessage,
  ScreensServerMessage,
} from "../src/types.js";
import { SERVER_METRICS_SCREEN_ID } from "../plugins/metrics-screen/pages.js";
import { makeTempDir } from "./harness/temp-dir.js";

const MINUTE = 60_000;
const NOW = Date.UTC(2026, 10, 28, 12, 0, 0);

/** A sample as the sampler reads it: a Mac with a GPU unless `host` says otherwise. */
function sample(overrides: Partial<ServerResourceRecord["host"]> = {}): ServerResourceRecord {
  return {
    ts: NOW,
    cpu: { user: 2, system: 1, total: 3 },
    memory: { heapUsed: 120, heapTotal: 180, rss: 312, external: 4 },
    sessions: { busy: 1, ready: 3, starting: 0, total: 4, peak: 6 },
    wsConnections: 12,
    eventLoop: { p50: 1, p95: 2, p99: 3, max: 9 },
    host: {
      scope: "host",
      cpu: 8,
      cpuCores: 32,
      load1: 16.31,
      memUsed: 401 * 1024,
      memTotal: 512 * 1024,
      diskUsed: 1.5 * 1024 * 1024,
      diskTotal: 1.8 * 1024 * 1024,
      gpuBusy: 61,
      gpuCores: 80,
      gpuMemUsed: 19,
      ...overrides,
    },
  };
}

/** Four buckets, the third without samples (the server was down). */
function history(range: ServerMetricsRange, cpu = 8): ServerMetricsHistory {
  const ts = [0, 1, 2, 3].map((i) => NOW - (3 - i) * 5 * MINUTE);
  const value = (n: number) => [n, n, null, n];
  const series = Object.fromEntries(
    SERVER_METRIC_SERIES.map((key) => [key, { avg: value(10), max: value(12) }]),
  ) as ServerMetricsHistory["series"];
  series.hostCpu = { avg: value(cpu), max: value(cpu + 2) };
  return { range, bucketMs: 5 * MINUTE, ts, series };
}

/** The sampler as the plugin sees it. */
const sampler = {
  enabled: false,
  latest: sample() as ServerResourceRecord | null,
  cpu: 8,
  reads: [] as ServerMetricsRange[],
  folder: "",
};
const metricsHost: OppiServerMetricsHost = {
  intervalMs: 30_000,
  serverStartedAt: NOW - 26 * 60 * MINUTE,
  get folder() {
    return sampler.folder;
  },
  isEnabled: () => sampler.enabled,
  latestSample: () => sampler.latest,
  history: async (range) => {
    sampler.reads.push(range);
    return history(range, sampler.cpu);
  },
  window: async () => {
    throw new Error("the charts page reads a named range");
  },
  setEnabled: (enabled) => {
    sampler.enabled = enabled;
  },
};

bindOppiHost({
  files: { internalUrls: {} },
  mcp: () => undefined,
  skills: () => undefined,
  serverMetrics: () => metricsHost,
} as unknown as OppiDurableHost);

let host: PluginHost;
beforeAll(async () => {
  const base = makeTempDir("oppi-metrics-screen-");
  const builtInDir = join(base, "built-in");
  mkdirSync(builtInDir, { recursive: true });
  writeFileSync(
    join(builtInDir, "package.json"),
    JSON.stringify({
      name: "test-built-ins",
      private: true,
      chord: { plugins: ["./metrics-screen"] },
    }),
  );
  cpSync(
    fileURLToPath(new URL("../plugins/metrics-screen", import.meta.url)),
    join(builtInDir, "metrics-screen"),
    { recursive: true },
  );
  host = new PluginHost({
    builtInDir,
    agentDir: join(base, "agent"),
    required: new Set(),
    core: { first: [CodingTools], afterBuiltIns: [] },
  });
  expect((await host.load()).errors).toEqual([]);
});
afterAll(() => host.close());
/** Each test's socket; closing it ends its watch, so the next test's page object is new. */
const sockets: FakeSocket[] = [];
afterEach(() => {
  for (const ws of sockets.splice(0)) ws.emit("close", 1000);
});
beforeEach(() => {
  sampler.enabled = false;
  sampler.latest = sample();
  sampler.cpu = 8;
  sampler.reads = [];
  sampler.folder = join(makeTempDir("oppi-metrics-data-"), "screens", "server-metrics");
});

class FakeSocket extends EventEmitter {
  readonly OPEN = 1;
  readyState = 1;
  readonly sent: ScreensServerMessage[] = [];
  send(text: string): void {
    this.sent.push(JSON.parse(text) as ScreensServerMessage);
  }
}

function connect(watched = "list") {
  const mux = new ScreensStreamMux({
    screens: async () => host.screens(),
    features: () => SERVER_FEATURE_PRESETS.all,
    workspaceExists: () => true,
  });
  const ws = new FakeSocket();
  sockets.push(ws);
  mux.handleWebSocket(ws as never);
  const send = (message: ScreensClientMessage) =>
    ws.emit("message", Buffer.from(JSON.stringify(message)), false);
  const page = (): ScreenPage | undefined => {
    let value: unknown;
    for (const message of ws.sent) {
      if (message.type === "value") value = message.value;
      if (message.type === "ops") value = applyImmutable(value, message.ops as Op[]);
    }
    return value as ScreenPage | undefined;
  };
  let calls = 0;
  const act = async (action: string, row: string, value: string | boolean) => {
    calls += 1;
    const call = `c${calls}`;
    send({ type: "act", watch: "w1", call, action, row, values: [{ field: row, value }] });
    await vi.waitFor(() =>
      expect(ws.sent.some((message) => message.type === "result" && message.call === call)).toBe(
        true,
      ),
    );
    return ws.sent.find((message) => message.type === "result" && message.call === call);
  };
  send({
    type: "watch",
    watch: "w1",
    entry: SERVER_METRICS_SCREEN_ID,
    scope: "server",
    page: watched,
    v: SCREENS_VERSION,
  });
  return { ws, send, page, act };
}

const markdownRow = (page: ScreenPage | undefined): ScreenMarkdownRow | undefined =>
  page?.sections
    .flatMap((section) => section.rows)
    .find((row): row is ScreenMarkdownRow => row.kind === "markdown");

/** `bun scripts/vega-lite/check-view.ts` on the page's Markdown, saved beside its CSV. */
function checkView(row: ScreenMarkdownRow): { verdict: string; outside: string[] }[] {
  const file = join(row.folder!, "page.view.md");
  writeFileSync(file, row.markdown);
  const script = fileURLToPath(new URL("../../scripts/vega-lite/check-view.ts", import.meta.url));
  const output = execFileSync("bun", [script, file, "--json"], { encoding: "utf8" });
  return (JSON.parse(output) as { blocks: { verdict: string; outside: string[] }[] }).blocks;
}

describe("Server Metrics plugin screen", () => {
  it("is served but not listed: the app opens it from the server menu, not the sidebar", () => {
    const entry = host
      .screens()
      .entries()
      .find((e) => e.id === SERVER_METRICS_SCREEN_ID);
    expect(entry).toBeDefined();
    expect(sidebarEntryListed(entry!)).toBe(false);
  });

  it("offers its switch while sampling is off, and turning it on draws charts from a CSV it wrote", async () => {
    const c = connect();
    await vi.waitFor(() => expect(c.page()?.sections[0]?.id).toBe("off"));
    expect(sampler.reads).toEqual([]);
    expect(await c.act("sampling", "sampling", true)).toMatchObject({ ok: true });
    expect(sampler.enabled).toBe(true);

    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    const page = c.page()!;
    expect(checkScreenPage(page)).toBeUndefined();
    const row = markdownRow(page)!;
    expect(row.folder).toBe(sampler.folder);
    // The data travels as a file: the page names it, and a down bucket is an empty cell.
    expect(row.markdown).toContain('"url":"./metrics-24h.csv"');
    const csv = readFileSync(join(sampler.folder, "metrics-24h.csv"), "utf8").split("\n");
    expect(csv[0]).toBe("t,host_cpu,gpu,memory_gb,disk_gb,cpu,rss_mb,heap_mb,sessions,connections");
    expect(csv[3]).toBe(`${new Date(NOW - 5 * MINUTE).toISOString()},,,,,,,,,`);
    expect(csv[1]).toMatch(/^2026-11-28T11:45:00\.000Z,8,10,0\.01,0\.01,10,10,10,12,12$/);
    // Every chart draws natively in the app: no card, nothing outside the subset.
    const blocks = checkView(row);
    expect(blocks.length).toBe(7);
    expect(blocks.filter((block) => block.verdict !== "ok")).toEqual([]);
    // Each chart has its own name, which scopes its accessibility id in the app.
    const names = [...row.markdown.matchAll(/"name":"([^"]+)"/g)].map((match) => match[1]);
    expect(new Set(names).size).toBe(7);
    // The current values lead each chart.
    expect(row.markdown).toContain('"text":"8%","subtitle":"CPU · 32 cores');
    expect(row.markdown).toContain('"text":"401 GB of 512 GB","subtitle":"Memory');
    expect(row.markdown).toContain('"text":"4 active · 1 busy","subtitle":"Sessions');
    // Each chart draws its main line in its own colour.
    const colors = [...row.markdown.matchAll(/"range":\["(#[0-9A-F]{6})"/g)].map(
      (match) => match[1],
    );
    expect(new Set(colors).size).toBe(7);
  });

  it("offers the same page as a live document, which reads no samples itself", async () => {
    sampler.enabled = true;
    const charts = connect();
    await vi.waitFor(() => expect(markdownRow(charts.page())).toBeDefined());
    expect(charts.page()!.bar).toEqual([
      { id: "document", title: "Live Document", symbol: "doc.text", push: "document" },
    ]);
    sampler.reads = [];

    const c = connect("document");
    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    const row = markdownRow(c.page())!;
    expect(checkScreenPage(c.page()!)).toBeUndefined();
    // A static document over the plugin's sources, which the app reads as the page opens.
    expect(row.loadsLiveData).toBe(true);
    expect(row.folder).toBeUndefined();
    expect(row.markdown).toContain("controls:\n  range:");
    expect(row.markdown).toContain('"url":"source:metrics/series.csv"');
    expect(sampler.reads).toEqual([]);

    // It cannot act, so sampling off shows the switch here too, and on brings the document back.
    sampler.enabled = false;
    expect(await c.act("refresh", "refresh", true)).toMatchObject({ ok: true });
    expect(c.page()!.sections.map((section) => section.id)).toEqual(["off"]);
    expect(await c.act("sampling", "sampling", true)).toMatchObject({ ok: true });
    expect(markdownRow(c.page())).toBeDefined();
  });

  it("leaves the GPU out where the host has none, and names a container's own section", async () => {
    sampler.enabled = true;
    sampler.latest = sample({ scope: "container", gpuBusy: undefined, memLimited: true });
    const c = connect();
    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    const markdown = markdownRow(c.page())!.markdown;
    expect(markdown).toContain("### Container");
    expect(markdown).not.toContain('"subtitle":"GPU');
    expect(markdown).toContain("of the container limit");
    expect(checkView(markdownRow(c.page())!).filter((b) => b.verdict !== "ok")).toEqual([]);
  });

  it("draws a chosen range from that range's file, and changes rev only when the bytes change", async () => {
    sampler.enabled = true;
    const c = connect();
    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    const first = markdownRow(c.page())!.rev;

    expect(await c.act("range", "range", "7d")).toMatchObject({ ok: true });
    const week = markdownRow(c.page())!;
    expect(week.markdown).toContain('"url":"./metrics-7d.csv"');
    expect(c.page()!.sections[0]!.rows[0]).toMatchObject({ kind: "choice", value: "7d" });
    expect(readFileSync(join(sampler.folder, "metrics-7d.csv"), "utf8")).toContain("t,host_cpu");

    // A pull with nothing new keeps rev; a new sample rewrites the file under a new rev.
    expect(await c.act("refresh", "refresh", true)).toMatchObject({ ok: true });
    expect(markdownRow(c.page())!.rev).toBe(week.rev);
    sampler.cpu = 40;
    expect(await c.act("refresh", "refresh", true)).toMatchObject({ ok: true });
    expect(markdownRow(c.page())!.rev).not.toBe(week.rev);
    expect(readFileSync(join(sampler.folder, "metrics-7d.csv"), "utf8")).toContain(",40,");
    expect(first).toBeDefined();

    expect(await c.act("range", "range", "1y")).toMatchObject({ ok: false });
  });

  it("writes the CSV whole when reads of one range overlap", async () => {
    sampler.enabled = true;
    const c = connect();
    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    // Pulls from two devices at once: each read writes the range's file.
    const calls = Array.from({ length: 12 }, (_, i) => `p${i}`);
    for (const call of calls) c.send({ type: "act", watch: "w1", call, action: "refresh" });
    await vi.waitFor(() =>
      expect(c.ws.sent.filter((m) => m.type === "result" && calls.includes(m.call))).toHaveLength(
        calls.length,
      ),
    );
    let value: unknown;
    for (const message of c.ws.sent) {
      if (message.type === "value") value = message.value;
      if (message.type === "ops") value = applyImmutable(value, message.ops as Op[]);
      expect((value as ScreenPage | undefined)?.state?.kind).not.toBe("failed");
    }
    expect(readdirSync(sampler.folder)).toEqual(["metrics-24h.csv"]);
  });

  it("shows a failed read with Retry instead of charts", async () => {
    sampler.enabled = true;
    const read = vi.spyOn(metricsHost, "history").mockRejectedValueOnce(new Error("disk is gone"));
    const c = connect();
    await vi.waitFor(() =>
      expect(c.page()?.state).toEqual({
        kind: "failed",
        title: "Couldn't Load Server Metrics",
        message: "disk is gone",
      }),
    );
    read.mockRestore();
  });
});
