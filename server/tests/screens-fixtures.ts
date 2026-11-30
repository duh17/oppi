import { join } from "node:path";
import { diffRevisions } from "@earendil-works/chord/delta";
import type { JsonValue } from "@earendil-works/chord/json";
import {
  addPage,
  listPage,
  MCP_SCREEN_ID,
  serverPage,
  signInPage,
} from "../plugins/mcp-screen/pages.js";
import { mcpView } from "../plugins/mcp-screen/server.js";
import {
  listPage as dictionaryListPage,
  phrasePath,
  phrasePage,
} from "../plugins/dictionary-screen/pages.js";
import { dictionaryView } from "../plugins/dictionary-screen/server.js";
import { serverMetrics } from "../plugins/metrics-screen/server.js";
import {
  filesPage,
  listPage as skillsListPage,
  skillPage,
} from "../plugins/skills-screen/pages.js";
import { skillsView } from "../plugins/skills-screen/server.js";
import { usage } from "../plugins/usage-screen/server.js";
import { SCREENS_VERSION, screenPageToSend } from "../src/plugin-screens.js";
import { viewEntryInfo, type View } from "../src/plugin-views.js";
import type { ServerSkillSummary } from "../src/server-resource-service.js";
import { SERVER_FEATURE_PRESETS } from "../src/server-features.js";
import type {
  ConversationDocOp,
  ScreenPage,
  ScreenRow,
  ScreenSection,
  ScreensClientMessage,
  ScreensServerMessage,
} from "../src/types.js";
import { buildMcpHttpFixture } from "./mcp-protocol-fixtures.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/screens.json`: the plugin screen vocabulary and `WS /screens/stream`, drawn from the
 * MCP Servers plugin's real pages over the `mcp-http.json` catalogs and the Skills plugin's over
 * a small catalog, plus a page of one `markdown` row (a chart, a two-column row, a table, all read
 * from its host folder). Every row kind appears. Pages are as the stream sends them, which for
 * today's kinds adds no `fallback`. `newer` is what a newer server sends this app: rows of kinds
 * this vocabulary lacks, each with the floor that server sends, which this server's writer would
 * refuse, beside a row whose author wrote its own fallback.
 *
 * Only this serializer defines the bytes. `screens-fixtures.test.ts` rebuilds it in memory and
 * compares against the committed file; `npm run protocol:fixtures:update` writes it. Apple
 * `PluginScreenProtocolTests` decodes every page and message and applies `server`'s frames in order.
 */
export const SCREENS_SNAPSHOT_FILE = join(PROTOCOL_DIR, "screens.json");

const skill = (name: string, overrides: Partial<ServerSkillSummary> = {}): ServerSkillSummary => ({
  id: `skill_${Buffer.from(name).toString("hex").padEnd(64, "0").slice(0, 64)}`,
  name,
  description: `Use when ${name} work comes up.`,
  provenance: { kind: "piAgent", label: "~/.pi/agent/skills" },
  path: `/Users/alex/.pi/agent/skills/${name}/SKILL.md`,
  paths: [`/Users/alex/.pi/agent/skills/${name}/SKILL.md`],
  selectionPath: `/Users/alex/.pi/agent/skills/${name}/SKILL.md`,
  state: "enabled",
  warnings: [],
  editable: true,
  ...overrides,
});

export function buildScreensFixture() {
  const mcp = buildMcpHttpFixture();
  const probe = { response: mcp.catalogs[0]! };
  const page = (value: ScreenPage | { gone: true }): ScreenPage => value as ScreenPage;
  const pages = sent({
    loading: listPage({}),
    failed: listPage({ error: "MCP management is busy. Retry refresh when it finishes." }),
    list: listPage(probe),
    workspaceList: listPage({ response: mcp.catalogs[1]! }),
    listDuringSignIn: listPage({ response: mcp.signInCatalog }),
    http: page(serverPage(probe, "remote")),
    stdio: page(serverPage(probe, "echo")),
    add: addPage(probe),
    workspaceAdd: addPage({ response: mcp.catalogs[1]! }),
    signIn: signInPage(mcp.flows[1]),
    signInDone: signInPage(mcp.flows[2]),
    ...skillsPages(),
    markdown: markdownPage(),
    liveDocument: liveDocumentPage(),
    ...dictionaryPages(),
  });
  const ops = (from: ScreenPage, to: ScreenPage): ConversationDocOp[] =>
    diffRevisions(from as unknown as JsonValue, to as unknown as JsonValue) as ConversationDocOp[];
  const client: ScreensClientMessage[] = [
    {
      type: "watch",
      watch: "w1",
      entry: MCP_SCREEN_ID,
      scope: "server",
      page: "list",
      v: SCREENS_VERSION,
    },
    {
      type: "act",
      watch: "w2",
      call: "c1",
      action: "enabled",
      row: "enabled",
      values: [{ field: "enabled", value: false }],
    },
    {
      type: "act",
      watch: "w3",
      call: "c2",
      action: "add",
      values: [
        { field: "name", value: "docs" },
        { field: "transport", value: "http" },
        { field: "url", value: "https://example.test/mcp" },
      ],
    },
    { type: "unwatch", watch: "w1" },
  ];
  // One watch's life: loading, the list, a sign-in starting, then the stream's other answers.
  const server: ScreensServerMessage[] = [
    { type: "value", watch: "w1", value: pages.loading },
    { type: "ops", watch: "w1", ops: ops(pages.loading, pages.list) },
    { type: "ops", watch: "w1", ops: ops(pages.list, pages.listDuringSignIn) },
    {
      type: "failed",
      watch: "w1",
      message: 'The page was refused: row kind "chart" is not one of the eight',
    },
    { type: "result", call: "c1", ok: true },
    { type: "result", call: "c2", ok: false, message: "Enter the server's URL." },
    { type: "result", call: "c3", ok: true, nav: { kind: "pop" } },
    { type: "result", call: "c4", ok: true, nav: { kind: "present", page: "signin" } },
    { type: "ended", watch: "w2", reason: "gone" },
    { type: "ended", watch: "w3", reason: "off" },
    { type: "ended", watch: "w4", reason: "unsupported" },
  ];
  // The built-in views as `/server/info` lists them, Server Metrics while sampling is on.
  const listed = (view: View) => viewEntryInfo(view, view.placement!);
  const sidebar = [skillsView, mcpView, dictionaryView];
  const serverMenu = [usage, serverMetrics];
  return {
    serverInfo: {
      // Every view the stream serves.
      capabilities: {
        screens: {
          v: SCREENS_VERSION,
          entries: [...sidebar, ...serverMenu].map((view) => view.id),
        },
      },
      features: SERVER_FEATURE_PRESETS.all,
      sidebar: sidebar.map(listed),
      serverMenu: serverMenu.map(listed),
    },
    pages,
    newer: newerPage(),
    client,
    server,
  };
}

/** Each page as the stream sends it. */
function sent<T extends Record<string, ScreenPage>>(pages: T): T {
  return Object.fromEntries(
    Object.entries(pages).map(([name, page]) => {
      const checked = screenPageToSend(page);
      if (checked.problem !== undefined) throw new Error(`${name}: ${checked.problem}`);
      return [name, checked.page];
    }),
  ) as T;
}

/**
 * A page from a newer server: a `gauge` with an action and a `timeline` whose `status` is a
 * string, kinds this vocabulary lacks, each with the floor that server sends, in two sections; an
 * item whose `action` is an object; a text row whose author wrote
 * its fallback; and a button with none.
 */
function newerPage(): ScreenPage {
  const known = sent({
    page: {
      title: "Build",
      sections: [
        {
          id: "progress",
          header: "Running",
          rows: [
            {
              kind: "text",
              id: "started",
              text: "Started 2 minutes ago",
              fallback: "Started at 09:41",
            },
          ],
        },
        {
          id: "steps",
          rows: [{ kind: "button", id: "cancel", title: "Cancel", action: "cancel" }],
          footer: "Steps run in order.",
        },
      ],
    },
  }).page;
  const [progress, steps] = known.sections as [ScreenSection, ScreenSection];
  const newer = (row: Record<string, unknown>) => row as unknown as ScreenRow;
  return {
    ...known,
    sections: [
      {
        ...progress,
        rows: [
          newer({ kind: "gauge", id: "cpu", value: 0.42, action: "pause", fallback: "CPU: 42%" }),
          ...progress.rows,
          // A known kind with a field in a later shape (an item's action as an object).
          newer({
            kind: "item",
            id: "nightly",
            title: "Nightly build",
            action: { id: "stop", title: "Stop" },
          }),
        ],
      },
      {
        ...steps,
        rows: [
          // An unknown kind that reuses a known field name with another type.
          newer({
            kind: "timeline",
            id: "steps",
            status: "running",
            steps: ["Build", "Test", "Deploy"],
            fallback: "Build: done · Test: running · Deploy: waiting",
          }),
          ...steps.rows,
        ],
      },
    ],
  };
}

/** The Skills plugin's pages: a searchable list, a Skill, and its files by folder. */
function skillsPages() {
  const release = skill("release");
  const broken = skill("diagram", { state: "error", loadError: "Missing description" });
  const docs = skill("docs-writer", { state: "disabled", packageName: "@acme/docs" });
  const detail = {
    summary: release,
    skillMarkdown: "# release",
    files: ["SKILL.md", "scripts/check.sh", "references/checklist.md"],
  };
  return {
    skills: skillsListPage({ value: { skills: [release, broken, docs] } }),
    skill: skillPage({ value: detail }, release.id),
    skillFiles: filesPage({ value: detail }, release.id, "") as ScreenPage,
    skillFolder: filesPage({ value: detail }, release.id, "scripts") as ScreenPage,
  };
}

/** A `markdown` row: a chart and a two-column row over a CSV in the row's folder, and the table. */
function markdownPage(): ScreenPage {
  const chart = (y: string) =>
    "```vega-lite\n" +
    JSON.stringify({
      title: y,
      data: { url: "./load.csv" },
      height: 110,
      mark: "line",
      encoding: {
        x: { field: "t", type: "temporal", title: null },
        y: { field: y, type: "quantitative", title: null },
      },
    }) +
    "\n```";
  return {
    title: "Load",
    sections: [
      {
        id: "charts",
        rows: [
          {
            kind: "markdown",
            id: "load",
            folder: "/Users/alex/.config/oppi/screens/load",
            rev: "1764316800000",
            markdown: [
              chart("cpu"),
              "::: {layout-ncol=2}",
              chart("memory"),
              chart("disk"),
              ":::",
              "![[./load.csv]]",
            ].join("\n\n"),
          },
        ],
      },
    ],
  };
}

/**
 * A `markdown` row that is a live document of the server's own: a control in its front matter,
 * a chart over a source, and `loadsLiveData`, so the app reads the source as the page opens.
 */
function liveDocumentPage(): ScreenPage {
  return {
    title: "Load",
    sections: [
      {
        id: "document",
        rows: [
          {
            kind: "markdown",
            id: "document",
            loadsLiveData: true,
            markdown: [
              "---\ncontrols:\n  range: {type: range, default: 24h, options: [1h, 24h, 7d]}\n---",
              "```vega-lite\n" +
                JSON.stringify({
                  data: { url: "datasource:sample/series.csv" },
                  mark: "line",
                  encoding: {
                    x: { field: "t", type: "temporal" },
                    y: { field: "value", type: "quantitative" },
                  },
                }) +
                "\n```",
            ].join("\n\n"),
          },
        ],
      },
    ],
  };
}

/** The Dictation Dictionary's pages in a workspace's scope: both lists, and one phrase. */
function dictionaryPages() {
  const read = {
    global: { revision: 3, phrases: ["Oppi", "kypu"] },
    workspace: { revision: 1, phrases: ["kypu", "OppiCore"] },
    provider: "xai",
  };
  return {
    dictionary: dictionaryListPage(read),
    dictionaryPhrase: phrasePage(read, phrasePath("global", "kypu")) as ScreenPage,
  };
}

export function serializeScreensFixture(): string {
  return JSON.stringify(buildScreensFixture(), null, 2) + "\n";
}
