import { EventEmitter } from "node:events";
import { cpSync, mkdirSync, writeFileSync } from "node:fs";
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
import { screenPageToSend, SCREENS_VERSION } from "../src/shared/plugin-screens.js";
import { CHAT_INDEX_ID, viewListings } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type {
  ScreenMarkdownRow,
  ScreenPage,
  ScreensClientMessage,
  ScreensServerMessage,
} from "../src/types.js";
import { SERVER_METRICS_SCREEN_ID } from "../plugins/metrics-screen/pages.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** The sampler as the plugin sees it: the page reads only its switch. */
const sampler = { enabled: false };
const metricsHost: OppiServerMetricsHost = {
  intervalMs: 30_000,
  serverStartedAt: 0,
  isEnabled: () => sampler.enabled,
  latestSample: () => null,
  window: async () => {
    throw new Error("the page reads no samples; the app asks the sources");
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
    views: async () => host.views(),
    features: () => SERVER_FEATURE_DEFAULTS,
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

describe("Server Metrics plugin screen", () => {
  it("is listed in the server menu only while sampling is on, and never in the sidebar", () => {
    const listings = () => viewListings(host.views(), SERVER_FEATURE_DEFAULTS);
    const off = listings();
    expect(off.serverMenu).toEqual([]);
    expect(off.sidebar).toEqual([]);
    // The stream serves it all the same: its switch is how sampling starts.
    expect(off.entries).toEqual([CHAT_INDEX_ID, SERVER_METRICS_SCREEN_ID]);
    sampler.enabled = true;
    expect(listings().serverMenu).toEqual([
      {
        id: SERVER_METRICS_SCREEN_ID,
        title: "Server Metrics",
        icon: "gauge.with.dots.needle.50percent",
        order: 90,
        scopes: ["server"],
        at: "serverMenu",
      },
    ]);
    expect(listings().sidebar).toEqual([]);
  });

  it("opens to the live document while sampling is on, and to its switch while off", async () => {
    const c = connect();
    await vi.waitFor(() => expect(c.page()?.sections[0]?.id).toBe("off"));
    expect(await c.act("sampling", "sampling", true)).toMatchObject({ ok: true });
    expect(sampler.enabled).toBe(true);

    await vi.waitFor(() => expect(markdownRow(c.page())).toBeDefined());
    const page = c.page()!;
    expect(screenPageToSend(page).problem).toBeUndefined();
    // The page is the document: nothing in its bar opens another.
    expect(page.bar).toBeUndefined();
    const row = markdownRow(page)!;
    // The server's own page, so the app reads its sources as it opens; no data travels as files.
    expect(row.loadsLiveData).toBe(true);
    expect(row.folder).toBeUndefined();
    expect(row.markdown).toContain("controls:\n  range:");
    expect(row.markdown).toContain('"url":"datasource:metrics/series.csv"');

    // Sampling turned off elsewhere (Server Settings, the CLI) brings the switch back.
    sampler.enabled = false;
    expect(await c.act("refresh", "refresh", true)).toMatchObject({ ok: true });
    expect(c.page()!.sections.map((section) => section.id)).toEqual(["off"]);
  });

  it("serves no page but its one", async () => {
    sampler.enabled = true;
    const c = connect("document");
    await vi.waitFor(() =>
      expect(c.ws.sent).toContainEqual({ type: "ended", watch: "w1", reason: "gone" }),
    );
  });
});
