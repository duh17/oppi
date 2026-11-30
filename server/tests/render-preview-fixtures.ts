import { join } from "node:path";

import type { LocalApiConnection } from "../src/cli/local-api-client.js";
import {
  parseProviderFrame,
  parseStatePost,
  RenderPreviewBroker,
  type RenderPreviewEvent,
} from "../src/render-preview.js";
import type { RenderDeviceReport, RenderStatePost, ServerConfig } from "../src/types.js";
import { checkDocument, NO_RENDERER_REASON, withDrawing } from "../src/view-check/report.js";
import { PROTOCOL_DIR, RENDER_PREVIEW_APP_EVENTS } from "./protocol-fixtures.js";

/**
 * `protocol/render-preview.json`, v1: the render preview's wire shapes.
 *
 * - `report`: what `oppi render --json` prints. The real checker (`server/src/view-check/report.ts`)
 *   run on `DOCUMENT` with no server to answer its `datasource:` path (so it carries a document
 *   warning), with `deviceReport` merged in as the CLI merges a drawn picture (`withDrawing`).
 * - `deviceReport`: what a device uploads with `done`; the contract's sample, written here.
 * - `provider`: the `render_provider` frame an app sends on its app-event stream.
 * - `events`: `render_requested` and `render_settled`, as in `app-event-messages.json`.
 * - `request`: what the chosen device reads, from the real broker (`server/src/render-preview.ts`).
 * - `state`: each `POST /render/requests/{id}/state` body a device sends, by state.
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
const DEVICE_REPORT: RenderDeviceReport = {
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

const REQUEST_ID = RENDER_PREVIEW_APP_EVENTS.render_requested.requestId;
const EMITTED_AT = RENDER_PREVIEW_APP_EVENTS.render_requested.emittedAt;

export const PROVIDER_FRAME = {
  type: "render_provider",
  v: 1,
  available: true,
  phase: "active",
  locked: false,
  idiom: "phone",
  window: [393, 852],
  build: "1.2.0 (62)",
} as const;

/** One body per state a device posts; each must read back through the server's parser. */
const STATE_POSTS: Record<RenderStatePost["state"], RenderStatePost> = {
  awaiting_approval: { state: "awaiting_approval" },
  drawing: { state: "drawing", scope: "session" },
  done: { state: "done", report: DEVICE_REPORT },
  denied: { state: "denied" },
  refused: { state: "refused", reason: "not_active" },
  failed: { state: "failed", message: "The chart's data did not load in time." },
};

/** What the chosen device reads, from the real broker on a fixed clock; its random id replaced. */
function deviceRequest(): Record<string, unknown> {
  const broker = new RenderPreviewBroker({
    dataDir: "/nonexistent/oppi",
    devices: () => [{ id: "dev-phone", name: "Sam's iPhone" }],
    clock: { now: () => EMITTED_AT, setTimeout: () => undefined, clearTimeout: () => {} },
  });
  const sent: RenderPreviewEvent[] = [];
  broker
    .attach("dev-phone", (event) => sent.push(event) > 0)
    .frame({ ...PROVIDER_FRAME, window: [...PROVIDER_FRAME.window] });
  const view = broker.create({
    caller: {
      kind: "session",
      sessionId: "9b1c5e2a-0d4f-4c7e-9a51-3f0e6b2d8c10",
      sessionName: "Training page",
      agentId: "agent-coach",
      agentName: "Coach",
      workspaceId: "ws-kypu",
      workspaceName: "kypu",
    },
    subject: {
      kind: "document",
      markdown: "# Training\n\nWeekly distance and the long runs.\n",
      sourceFilePath: "notes/training.md",
      workspaceId: "ws-kypu",
      surface: "chat",
    },
    window: 393,
    prefer: "phone",
    pages: 4,
    drawMs: 10_000,
    document: { markdown: "", file: "notes/training.md", folder: "/workspace/kypu/notes" },
  });
  return { ...broker.deviceRead(view.id, "dev-phone"), id: REQUEST_ID };
}

export async function buildRenderPreviewFixture(): Promise<Record<string, unknown>> {
  const checked = await checkDocument({
    text: DOCUMENT,
    file: "notes/training.md",
    folder: "/workspace/notes",
    root: "/workspace",
    connection: NO_SERVER,
    pictureReason: NO_RENDERER_REASON,
    files: { size: () => undefined, read: () => "" },
  });
  const report = withDrawing(checked, {
    requestId: REQUEST_ID,
    device: "Sam's iPhone",
    report: DEVICE_REPORT,
    approval: { state: "remembered", device: "Sam's iPhone", scope: "session" },
    paths: new Map(
      DEVICE_REPORT.pages.map((page) => [
        page.n,
        `/tmp/oppi-render/${REQUEST_ID}/page-${page.n}.png`,
      ]),
    ),
  });
  if (!parseProviderFrame({ ...PROVIDER_FRAME })) throw new Error("provider: unreadable");
  for (const post of Object.values(STATE_POSTS)) {
    if (typeof parseStatePost(post) === "string")
      throw new Error(`state ${post.state}: unreadable`);
  }
  return {
    _meta: {
      description:
        "Render preview (v1). report: what `oppi render --json` prints, the checker's real report for a fixed note (no server reachable) with deviceReport merged in. deviceReport: what a device uploads with `done`. provider: the `render_provider` frame on /app/events/stream. events: render_requested and render_settled, sent to the chosen device's socket only. request: what the chosen device reads (GET /render/requests/{id}). state: each POST /render/requests/{id}/state body, by state. Built by server/tests/render-preview-fixtures.ts; server/tests/render-preview-fixtures.test.ts fails when the committed bytes differ.",
      source: "server/src/view-check/report.ts, server/src/render-preview.ts",
    },
    report,
    deviceReport: DEVICE_REPORT,
    provider: PROVIDER_FRAME,
    events: RENDER_PREVIEW_APP_EVENTS,
    request: deviceRequest(),
    state: STATE_POSTS,
  };
}

export async function serializeRenderPreviewFixture(): Promise<string> {
  return JSON.stringify(await buildRenderPreviewFixture(), null, 2) + "\n";
}
