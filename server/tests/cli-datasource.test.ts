import { createServer, type RequestListener } from "node:http";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { stripVTControlCharacters } from "node:util";
import { arr, int, obj, oneOf, opt, str } from "@earendil-works/pi-schema";
import { afterEach, describe, expect, it } from "vitest";
import { runCli } from "../src/cli/runner.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSourceRoutes } from "../src/routes/sources.js";
import type { RouteContext } from "../src/routes/types.js";
import { listSources } from "../src/source-reads.js";
import { defineDataSource, type HostedSource } from "../src/sources.js";
import { ConfigStore } from "../src/storage/config-store.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";

// `oppi datasource list` reads `GET /data-sources` as the app's server answers it: the real route
// over real declarations, behind the owner socket.

const series = defineDataSource({
  name: "sample/series",
  description: "One row per hour.",
  params: obj({
    range: opt(oneOf(["6h", "24h"], { default: "6h", description: "How far back." })),
    top: opt(int({ minimum: 1, maximum: 3 })),
    hosts: opt(arr(oneOf(["a", "b"]))),
    tz: str({ maxLength: 64 }),
  }),
  columns: { t: "Hour start, UTC ISO time", host_cpu: "Mean, %" },
  read: async () => ({ rows: [] }),
});

const route = defineDataSource({
  name: "sample/route",
  kind: "geojson",
  description: "A track.",
  params: obj({}),
  read: async () => ({ geojson: { type: "FeatureCollection", features: [] } }),
});

const radio = defineDataSource({
  name: "sample/radio",
  kind: "audio",
  description: "What plays now.",
  params: obj({}),
  read: async () => ({ audio: { file: "/nonexistent/now.mp3" } }),
});

const HOSTED: HostedSource[] = [series, route, radio].map((definition) => ({
  definition: definition as HostedSource["definition"],
  extension: "sample",
}));

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

/** A data dir with owner credentials and a local API that answers with `answer`. */
async function serve(answer: RequestListener): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "oppi-cli-datasource-"));
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({
      ...ConfigStore.getDefaultConfig(dir),
      token: "test-owner-token",
      tls: { mode: "disabled" },
    }),
  );
  const server = createServer(answer);
  await listenOnLocalApiFixture(server, dir);
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
  return dir;
}

/** The real `/data-sources` routes over `HOSTED`. */
async function serveDataSources(seen: string[]): Promise<string> {
  const routes = createSourceRoutes(
    { sessions: { pluginSources: async () => HOSTED } } as unknown as RouteContext,
    createRouteHelpers(),
  );
  return serve((req, res) => {
    seen.push(`${req.method} ${req.url}`);
    const url = new URL(req.url ?? "/", "http://localhost");
    void routes({ method: req.method ?? "GET", path: url.pathname, url, req, res } as never).then(
      (handled) => {
        if (handled) return;
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Not found" }));
      },
    );
  });
}

describe("oppi datasource list", () => {
  it("prints each data source as the path a document writes, with its params and columns", async () => {
    const seen: string[] = [];
    const dataDir = await serveDataSources(seen);

    // `oppi datasource` alone lists, as `list` does.
    for (const args of [["datasource", "list"], ["datasource"]]) {
      const result = await runCli(args, { dataDir, captureHuman: true, forceJson: true });
      expect(result.exitCode).toBe(0);
      expect(stripVTControlCharacters(result.humanOutput).split("\n")).toEqual(
        expect.arrayContaining([
          // A track is written `.audio`, and names its kind.
          "  datasource:sample/radio.audio",
          "    What plays now.",
          "    audio (a track the app plays) · extension sample",
          "    params: none",
          // A map is written `.geojson`, and says it takes no params.
          "  datasource:sample/route.geojson",
          "    A track.",
          "    map (GeoJSON) · extension sample",
          "    params: none",
          "  datasource:sample/series.csv",
          "    One row per hour.",
          "    table (CSV) · extension sample",
          "    params:",
          "      range  one of 6h | 24h; default 6h — How far back.",
          "      top    whole number 1–3",
          "      hosts  comma-separated list of one of a | b",
          "      tz     text up to 64 characters; required",
          "    columns:",
          "      t         Hour start, UTC ISO time",
          "      host_cpu  Mean, %",
        ]),
      );
      // Once under the list, not per source: the embed, a chart's data.url, the render check,
      // and where the docs are.
      const lines = stripVTControlCharacters(result.humanOutput).split("\n");
      const after = lines.slice(lines.findLastIndex((line) => line.startsWith("  datasource:")));
      for (const hint of [
        "![](datasource:<path>)",
        '"url": "datasource:<path>?<param>=<value>"',
        "oppi render <file>",
        "docs/extensions/data-sources.md#in-a-document",
      ]) {
        expect(lines.filter((line) => line.includes(hint))).toHaveLength(1);
        expect(after.some((line) => line.includes(hint))).toBe(true);
      }
    }
    expect(seen).toEqual(["GET /data-sources", "GET /data-sources"]);
  });

  it("writes the server's list as it came with --json", async () => {
    const dataDir = await serveDataSources([]);
    const result = await runCli(["datasource", "list", "--json"], { dataDir, captureHuman: true });
    expect(result.exitCode).toBe(0);
    expect(result.json).toEqual({
      ok: true,
      data: JSON.parse(JSON.stringify(listSources(HOSTED))),
    });
  });

  it("fails with the server's words on a server without data sources, and on a stray argument", async () => {
    const seen: string[] = [];
    const dataDir = await serveDataSources(seen);
    const stray = await runCli(["datasource", "list", "sample/series"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(stray).toMatchObject({
      ok: false,
      exitCode: 1,
      error: { message: "Usage: oppi datasource list [--json]" },
    });
    expect(seen).toEqual([]);

    const older = await serve((_req, res) => {
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Not found" }));
    });
    const result = await runCli(["datasource", "list"], {
      dataDir: older,
      captureHuman: true,
      forceJson: true,
    });
    expect(result).toMatchObject({
      ok: false,
      exitCode: 1,
      error: { message: "Not found", status: 404 },
    });
  });
});
