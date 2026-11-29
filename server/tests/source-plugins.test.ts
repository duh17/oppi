import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { CodingTools } from "@earendil-works/pi-durable/tools";

import { DurableHarness } from "../src/durable-harness.js";
import { BUILT_IN_PLUGINS_DIR } from "../src/durable-plugin-catalog.js";
import { PluginHost } from "../src/plugin-host.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSourceRoutes } from "../src/routes/sources.js";
import { enabledSources } from "../src/sources.js";
import type { RouteContext } from "../src/routes/types.js";
import type { DurableExtensionSwitches } from "../src/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

const closers: (() => Promise<unknown>)[] = [];
afterEach(async () => {
  await Promise.all(closers.splice(0).map((close) => close()));
});

function write(path: string, text: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

/** A facet that contributes `sources` (names), with an extension unless `extension` is false. */
function sourcesFacet(sources: string[], extension: string | false): string {
  return [
    'import { defineExtension, defineFacet, defineDataSource, Extensions, DataSources } from "oppi/v1";',
    'import { obj } from "oppi/v1/schema";',
    "export default defineFacet((_host, self) => {",
    extension
      ? `  self.contribute(Extensions, defineExtension({ name: ${JSON.stringify(extension)} }));`
      : "",
    `  self.contribute(DataSources, ${JSON.stringify(sources)}.map((name) => defineDataSource({ name, description: ${JSON.stringify(extension || "none")}, params: obj({}), columns: { t: "T" }, read: async () => ({ rows: [] }) })));`,
    "});",
  ].join("\n");
}

describe("sources in the plugin host", () => {
  it("keeps each source with its plugin's extension, refuses a source without one, and keeps the first of a name", async () => {
    const base = makeTempDir("oppi-source-plugins-");
    const builtInDir = join(base, "built-in");
    write(
      join(builtInDir, "package.json"),
      JSON.stringify({
        name: "built-ins",
        private: true,
        chord: { plugins: ["./a", "./b", "./bare", "./single"] },
      }),
    );
    for (const [dir, source] of [
      ["a", sourcesFacet(["alpha/one", "shared/name"], "ext-a")],
      ["b", sourcesFacet(["shared/name", "beta/two"], "ext-b")],
      ["bare", sourcesFacet(["bare/rows"], false)],
      // One definition in place of the list a plugin contributes: none of it is served.
      [
        "single",
        sourcesFacet(["single/rows"], "ext-single").replace(
          "read: async () => ({ rows: [] }) })));",
          "read: async () => ({ rows: [] }) }))[0]);",
        ),
      ],
    ] as const) {
      write(join(builtInDir, dir, "package.json"), JSON.stringify({ name: dir }));
      write(join(builtInDir, dir, "server.ts"), source);
    }
    mkdirSync(join(base, "agent"), { recursive: true });
    const host = new PluginHost({
      builtInDir,
      agentDir: join(base, "agent"),
      required: new Set(),
      core: { first: [CodingTools], afterBuiltIns: [] },
    });
    closers.push(() => host.close());
    const report = await host.load();

    // A source follows its extension's switch, so a plugin without one fails to load at all.
    expect(report.errors).toEqual([
      expect.objectContaining({
        plugin: "bare",
        message: expect.stringContaining("must contribute its extension too"),
      }),
    ]);
    expect(
      host
        .sources()
        .map((source) => [source.definition.name, source.definition.description, source.extension]),
    ).toEqual([
      ["alpha/one", "ext-a", "ext-a"],
      ["shared/name", "ext-a", "ext-a"],
      ["beta/two", "ext-b", "ext-b"],
    ]);
  });
});

describe("example-datasource, on and off", () => {
  it(
    "is off by default, reads once enabled, and answers unknown_data_source again once disabled",
    async () => {
      const runtime = new DurableHarness(
        join(makeTempDir("oppi-example-datasource-"), "data"),
        BUILT_IN_PLUGINS_DIR,
      );
      closers.push(() => runtime.closeAll());
      let switches: DurableExtensionSwitches = {};
      runtime.bind({ extensionSwitches: () => switches });
      await runtime.ensureShared();
      const ctx = {
        // As `SessionManager.pluginSources` asks: the loaded sources, by the harness's switch.
        sessions: {
          pluginSources: async () =>
            enabledSources((extension) => runtime.isExtensionEnabled(extension)),
        },
      } as unknown as RouteContext;
      const route = createSourceRoutes(ctx, createRouteHelpers());
      const get = async (path: string) => {
        let status = 0;
        let body = "";
        const res = {
          writeHead: (code: number) => {
            status = code;
          },
          end: (text?: string) => {
            body = text ?? "";
          },
        };
        const url = new URL(`http://localhost${path}`);
        expect(
          await route({
            method: "GET",
            path: url.pathname,
            url,
            req: { url: path, headers: {} } as never,
            res: res as never,
          }),
        ).toBe(true);
        return { status, body };
      };

      const off = await get("/data-sources/example/waves.csv?range=1h");
      expect(off.status).toBe(404);
      expect(JSON.parse(off.body)).toEqual({
        error: {
          code: "unknown_data_source",
          message: 'no data source "example/waves" on this server',
        },
      });
      // The list holds the sources of every extension that is on: Server Metrics' and Usage's
      // ship on.
      const listed = async () =>
        (
          JSON.parse((await get("/data-sources")).body) as {
            dataSources: { name: string; extension: string }[];
          }
        ).dataSources.map((source) => [source.name, source.extension]);
      const metrics = [
        ["metrics/now", "server-telemetry"],
        ["metrics/series", "server-telemetry"],
      ];
      const usage = [
        "costliest",
        "daily",
        "days",
        "headlines",
        "hours",
        "models",
        "sessions",
        "totals",
        "workspaces",
      ].map((dataset) => [`usage/${dataset}`, "server-usage"]);
      expect(await listed()).toEqual([...metrics, ...usage]);

      switches = { enabled: ["example-datasource"] };
      expect(await listed()).toEqual([
        ["example/places", "example-datasource"],
        ["example/tune", "example-datasource"],
        ["example/waves", "example-datasource"],
        ...metrics,
        ...usage,
      ]);
      switches = {
        enabled: ["example-datasource"],
        disabled: ["server-telemetry", "server-usage"],
      };
      expect((await listed()).map(([name]) => name)).toEqual([
        "example/places",
        "example/tune",
        "example/waves",
      ]);
      const on = await get("/data-sources/example/waves.csv?range=1h&period=5m");
      expect(on.status).toBe(200);
      expect(on.body.split("\n")[0]).toBe("t,wave,trend");
      // An hour of 5-minute rows from a period boundary: 12, or 13 when now is mid-period.
      expect([13, 14]).toContain(on.body.trim().split("\n").length);
      const refused = await get("/data-sources/example/waves.csv?range=1y");
      expect(JSON.parse(refused.body)).toEqual({
        error: { code: "refused", message: "range 1y: at most 90d" },
      });

      switches = {};
      expect((await get("/data-sources/example/waves.csv?range=1h")).status).toBe(404);
    },
    DURABLE_BOOT_TIMEOUT_MS,
  );
});
