import { join } from "node:path";

import type { LocalApiConnection } from "../src/cli/local-api-client.js";
import type { ServerConfig } from "../src/types.js";
import { checkDocument, NO_RENDERER_REASON } from "../src/view-check/report.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/render-preview.json`: what `oppi render --json` prints (`report`) and what a device
 * uploads with a drawn picture (`deviceReport`). The design and the locked field names are the
 * render preview build contract; later slices add the provider frame, the events, the request
 * and its states.
 *
 * `report` is the real checker (`server/src/view-check/report.ts`) run on `DOCUMENT` with no
 * server to answer its `datasource:` path, so the sample carries a document warning.
 * `deviceReport` is the contract's sample, written here because no server code builds one.
 *
 * Only this serializer defines the bytes. `render-preview-fixtures.test.ts` rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update` writes it.
 */
export const RENDER_PREVIEW_SNAPSHOT_FILE = join(PROTOCOL_DIR, "render-preview.json");

/**
 * A live note: a control, a native chart and one outside the subset side by side, a linked
 * table, and a data source chart.
 */
const DOCUMENT = [
  "---",
  "controls:",
  "  range: {type: range, default: 7d, options: [7d, 30d]}",
  "---",
  "# Training",
  "",
  "::: {layout-ncol=2}",
  "```vega-lite",
  JSON.stringify({
    title: "Weekly km",
    data: {
      values: [
        { week: "W1", km: 32 },
        { week: "W2", km: 41 },
      ],
    },
    mark: "bar",
    encoding: { x: { field: "week", type: "ordinal" }, y: { field: "km", type: "quantitative" } },
  }),
  "```",
  "",
  "```vega-lite",
  JSON.stringify({
    title: "A sample",
    data: {
      values: [
        { week: "W1", km: 32 },
        { week: "W2", km: 41 },
      ],
    },
    transform: [{ sample: 1 }],
    mark: "point",
    encoding: { x: { field: "week", type: "ordinal" }, y: { field: "km", type: "quantitative" } },
  }),
  "```",
  ":::",
  "",
  "```csv",
  "week,note",
  "W1,easy",
  "W2,long run",
  "```",
  "",
  "```vega-lite",
  JSON.stringify({
    title: "Spend",
    data: { url: "datasource:usage/daily.csv?range=7d" },
    mark: "line",
    encoding: { x: { field: "day", type: "temporal" }, y: { field: "cost", type: "quantitative" } },
  }),
  "```",
  "",
].join("\n");

/**
 * A server that is down, the same on every machine: a token, and a data folder that exists nowhere,
 * so the read fails on its socket (ENOENT) without reading this machine's config or server.
 */
const NO_SERVER: LocalApiConnection = {
  getConfig: () => ({}) as ServerConfig,
  getToken: () => "fixture-token",
  getDataDir: () => "/nonexistent/oppi",
};

/** The contract's sample of what a device uploads with `done`. */
const DEVICE_REPORT = {
  v: 1,
  renderer: {
    idiom: "phone",
    surface: "chat",
    window: 393,
    contentWidth: 361,
    scale: 2,
    theme: "dark",
    textSize: "L",
    build: "1.2.0 (62)",
  },
  pages: [
    { n: 1, width: 393, height: 750 },
    { n: 2, width: 393, height: 412 },
  ],
  blocks: [
    { kind: "chart", outcome: "native", rows: 48, page: 1, frame: [16, 120, 361, 240] },
    {
      kind: "chart",
      outcome: "engine",
      reason: "transform sample is not in the native subset",
      page: 1,
      frame: [16, 380, 361, 240],
    },
    {
      kind: "table",
      outcome: "card",
      reason: "the card's own text",
      page: 2,
      frame: [16, 40, 361, 88],
    },
  ],
};

export async function buildRenderPreviewFixture(): Promise<Record<string, unknown>> {
  const report = await checkDocument({
    text: DOCUMENT,
    file: "notes/training.md",
    folder: "/workspace/notes",
    root: "/workspace",
    connection: NO_SERVER,
    pictureReason: NO_RENDERER_REASON,
    files: { size: () => undefined, read: () => "" },
  });
  return {
    _meta: {
      description:
        "Render preview (v1): report is what `oppi render --json` prints, the checker's real report for a fixed note with no server reachable; deviceReport is what a device uploads with a drawn picture. Built by server/tests/render-preview-fixtures.ts; server/tests/render-preview-fixtures.test.ts fails when the committed bytes differ.",
      source: "server/src/view-check/report.ts",
    },
    report,
    deviceReport: DEVICE_REPORT,
  };
}

export async function serializeRenderPreviewFixture(): Promise<string> {
  return JSON.stringify(await buildRenderPreviewFixture(), null, 2) + "\n";
}
