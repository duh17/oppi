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
import { board } from "../plugins/example-board/server.js";
import { shelf } from "../plugins/example-shelf/server.js";
import { groups, groupsInChat } from "../plugins/example-groups/server.js";
import { pinned } from "../plugins/pinned/server.js";
import { SCREENS_VERSION, screenPageToSend } from "../src/shared/plugin-screens.js";
import { viewPageLent } from "../src/plugin-view-actions.js";
import type { ViewConversation } from "../src/plugin-view-conversation.js";
import {
  CHAT_INDEX_ID,
  chatIndexItem,
  chatIndexPage,
  VIEW_FIRST_PAGE,
  viewEntryInfo,
  type View,
  type ViewAt,
} from "../src/plugin-views.js";
import type { ServerSkillSummary } from "../src/server-resource-service.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type {
  ConversationDocOp,
  PlaceItemPage,
  PlacePage,
  PlaceSession,
  PlaceIconsCapability,
  PlacesCapability,
  PlaceTree,
  ScreenItemRow,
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
 * from its host folder), and `runningWork`, background jobs as a view would draw them (no plugin
 * draws one yet): a summary, items with `since`, `progress`, a Stop button and an output tail
 * behind a disclosure, a collapsed section, and a `tiles` section. `pageNote` is a test-only page
 * with a page-level `note`, and `project` a made-up project's: its things and inner projects (`place`),
 * when each last did something (`at`), and a section that shows its first rows and goes on in `projectMore` (`more`). Every row kind appears. `groups`
 * and `groupsWork` are the example-groups plugin's real pages: a switcher of pages, sections of
 * tiles and of rows with header menus (a submenu with checkmarks), item menus that move an item to
 * each section, Edit's reorderable sections, and in a chat, the chat's own session as a tile. Chat views:
 * `chatIndex` names the index a chat watches (`oppi.chat` in `session:<id>`), whose items open
 * their view by `link`, with its watch and a worded refusal; `pages.chatIndex` is one chat's, over `pages.board` and `pages.shelf`, the
 * example plugins' real pages; `serverInfo.chat` says what each opens in and whether it offers Pin. Pages are as
 * the stream sends them: no kind of today's carries a computed `fallback`. `newer` is what a newer server sends this app: rows of kinds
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
    runningWork: runningWorkPage(),
    cards: cardsPage(),
    cardQuestion: cardQuestionPage(),
    cardApproval: cardApprovalPage(),
    pageNote: pageNote(),
    project: projectPage(),
    projectMore: projectMorePage(),
    counts: countsPage(),
    ...dictionaryPages(),
    ...chatPages(),
    ...groupsPages(),
  });
  const ops = (from: ScreenPage, to: ScreenPage): ConversationDocOp[] =>
    diffRevisions(from as unknown as JsonValue, to as unknown as JsonValue) as ConversationDocOp[];
  // What this device allowed, on every action.
  const sharing = { providers: [{ id: "lab", hosts: ["a.example.com"] }] };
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
      sharing,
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
      sharing,
    },
    // An item's Stop: the row and its action, no values; the server reads them from its page.
    { type: "act", watch: "w4", call: "c3", action: "stop", row: "job.test", sharing },
    // A menu entry: its row (or its section) and the values it carries, which choose it among the
    // entries of that action; Edit's Done: the page's edit action and the new order.
    {
      type: "act",
      watch: "w6",
      call: "c5",
      action: "move",
      row: "p-swift",
      values: [{ field: "group", value: "g-docs" }],
      sharing,
    },
    {
      type: "act",
      watch: "w6",
      call: "c6",
      action: "layout",
      section: "g-reading",
      values: [{ field: "layout", value: "tiles" }],
      sharing,
    },
    {
      type: "act",
      watch: "w6",
      call: "c7",
      action: "reorder",
      order: [
        { section: "g-docs", items: ["p-collection", "p-hig"] },
        { section: "g-reading", items: ["p-oppi"] },
      ],
      sharing,
    },
    // An answer in a Pi Roam's Inbox, which checks it.
    {
      type: "act",
      watch: "w7",
      call: "c8",
      action: "submit",
      values: [{ field: "answer", value: "The left bed" }],
      sharing,
    },
    { type: "unwatch", watch: "w1" },
    // An app that draws cards says so.
    {
      type: "watch",
      watch: "w7",
      entry: "oppi.usage",
      scope: "server",
      page: "list",
      v: SCREENS_VERSION,
      draws: ["cards"],
    },
  ];
  // One watch's life: loading, the list, a sign-in starting, then the stream's other answers.
  const server: ScreensServerMessage[] = [
    { type: "value", watch: "w1", value: pages.loading },
    { type: "ops", watch: "w1", ops: ops(pages.loading, pages.list) },
    { type: "ops", watch: "w1", ops: ops(pages.list, pages.listDuringSignIn) },
    {
      type: "failed",
      watch: "w1",
      message: 'The page was refused: row kind "chart" is not one this server knows',
    },
    { type: "result", call: "c1", ok: true },
    { type: "result", call: "c2", ok: false, message: "Enter the server's URL." },
    { type: "result", call: "c3", ok: true, nav: { kind: "pop" } },
    { type: "result", call: "c4", ok: true, nav: { kind: "present", page: "signin" } },
    {
      type: "result",
      call: "c8",
      ok: false,
      message: "This device has not allowed sending to Lab (b.example.com). Nothing was sent.",
      code: "ai_sharing_required",
      sharingRequired: {
        provider: "lab",
        name: "Lab",
        host: "b.example.com",
        destination: { kind: "cloud", name: "Lab" },
      },
    },
    { type: "ended", watch: "w2", reason: "gone" },
    { type: "ended", watch: "w3", reason: "off" },
    { type: "ended", watch: "w4", reason: "unsupported" },
  ];
  // A chat's index, as the app watches it, and how a server refuses a session it does not have:
  // `gone`, in words. A server from before chat views ends it `gone` without them.
  const chatIndexWatch: ScreensClientMessage = {
    type: "watch",
    watch: "w5",
    entry: CHAT_INDEX_ID,
    scope: `session:${CHAT_SESSION}`,
    page: VIEW_FIRST_PAGE,
    v: SCREENS_VERSION,
  };
  const chatIndexRefused: ScreensServerMessage = {
    type: "ended",
    watch: "w5",
    reason: "gone",
    message: `No session ${CHAT_SESSION} on this server.`,
  };
  // The built-in views as `/server/info` lists them, Server Metrics while sampling is on.
  const listed = (view: View) => viewEntryInfo(view, view.placement!);
  const sidebar = [skillsView, mcpView, dictionaryView];
  const serverMenu = [usage, serverMetrics];
  // The example chat views, as listed while their extensions are on.
  const chat = [board, shelf] as View[];
  // The screens of the app's own places: Pinned.
  const places = [pinned] as View[];
  return {
    serverInfo: {
      // Every view the stream serves, the chat index first.
      capabilities: {
        screens: {
          v: SCREENS_VERSION,
          entries: [
            CHAT_INDEX_ID,
            ...[...sidebar, ...serverMenu, ...chat, ...places].map((view) => view.id),
          ],
        },
      },
      // Every switch on, Live Streams too, so the app reads each one from the wire.
      features: { ...SERVER_FEATURE_DEFAULTS, liveStreams: true },
      sidebar: sidebar.map(listed),
      serverMenu: serverMenu.map(listed),
      chat: chat.map(listed),
      places: places.map(listed),
    },
    // The index each chat watches, and how its items open their view: by their `link`.
    chatIndex: {
      entry: CHAT_INDEX_ID,
      scope: `session:${CHAT_SESSION}`,
      page: VIEW_FIRST_PAGE,
      opens: "link",
      watch: chatIndexWatch,
      refused: chatIndexRefused,
    },
    pages,
    newer: newerPage(),
    client,
    server,
    places: placesContract(),
  };
}

/**
 * What a host with `capabilities.places` answers (no Oppi server is one): the three watches, the
 * tree before and after a place is renamed, moved and archived, a nested place, and one item at
 * each step. With `capabilities.placeIcons` too: the watches of an app that draws icons, and its tree.
 */
function placesContract() {
  const capability: PlacesCapability = { version: 2 };
  const iconsCapability: PlaceIconsCapability = { version: 1 };
  const watch = (entry: string, page: string): ScreensClientMessage => ({
    type: "watch",
    watch: "w1",
    entry,
    scope: "server",
    page,
    v: SCREENS_VERSION,
  });
  const tree: PlaceTree = {
    places: [
      { id: "global", title: "Global", symbol: "globe" },
      { id: "p-orchard", title: "Orchard", symbol: "tree", waiting: 2, private: true },
      {
        id: "p-greenhouse",
        parent: "p-orchard",
        title: "Greenhouse",
        symbol: "leaf",
        private: false,
      },
      { id: "p-drip", parent: "p-greenhouse", title: "Drip Lines" },
      { id: "p-website", title: "Website", symbol: "safari" },
    ],
  };
  // On the desktop: Greenhouse gets a new name and moves to Website, and Orchard is archived.
  const changed: PlaceTree = {
    places: [
      { id: "global", title: "Global", symbol: "globe" },
      { id: "p-website", title: "Website", symbol: "safari" },
      { id: "p-greenhouse", parent: "p-website", title: "Glasshouse", symbol: "leaf" },
      { id: "p-drip", parent: "p-greenhouse", title: "Drip Lines" },
      { id: "p-orchard", title: "Orchard", symbol: "tree", archived: true },
    ],
  };
  // The same places for an app that draws the icons people chose: each kind of one, and none.
  const treeWithIcons: PlaceTree = {
    places: [
      { id: "global", title: "Global", symbol: "globe" },
      { id: "p-orchard", title: "Orchard", icon: { kind: "emoji", value: "🍎" }, waiting: 2 },
      {
        id: "p-greenhouse",
        parent: "p-orchard",
        title: "Greenhouse",
        icon: { kind: "symbol", name: "leaf" },
      },
      { id: "p-drip", parent: "p-greenhouse", title: "Drip Lines" },
      {
        id: "p-website",
        title: "Website",
        icon: { kind: "image", assetId: `ia_${"A".repeat(43)}` },
      },
    ],
  };
  const session = (id: string, name: string, more: Partial<PlaceSession>): PlaceSession => ({
    id,
    workspaceId: "p-greenhouse",
    workspaceName: "Greenhouse",
    name,
    status: "ready",
    createdAt: 1_766_390_400_000,
    lastActivity: 1_766_394_000_000,
    messageCount: 4,
    tokens: { input: 1200, output: 300, cacheRead: 0, cacheWrite: 0 },
    cost: 0.66,
    engine: "durable",
    ...more,
  });
  const place: PlacePage = {
    title: "Greenhouse",
    path: ["Orchard"],
    items: [
      { id: "i-vents", title: "Vent Schedule", symbol: "doc.text", type: "Document" },
      { id: "i-beds", title: "Bed Planner", symbol: "square.grid.2x2", type: "Planner" },
    ],
    sessions: [
      // No `mark`: the app decides.
      session("s-vents", "Vents open at night", { status: "busy" }),
      session("s-seeds", "Order the seeds", { mark: "needs_you" }),
      session("s-pump", "Fix the pump", {
        mark: "failed",
        reason: "The model's sign-in has expired.",
      }),
      session("s-heat", "Heating costs", { status: "busy", mark: "working" }),
      session("s-trays", "Count the trays", { mark: "unread" }),
      session("s-frost", "Frost alarm", { mark: null }),
    ],
    olderSessions: true,
    places: ["p-drip"],
  };
  const items: Record<string, PlaceItemPage> = {
    file: { title: "Vent Schedule", show: "file", name: "Vent Schedule.md", rev: "7", bytes: 412 },
    document: {
      title: "prune",
      show: "file",
      name: "prune.md",
      rev: "3",
      bytes: 88,
      path: "/srv/skills/prune/SKILL.md",
    },
    unpinnable: {
      title: "House rules",
      show: "file",
      name: "House rules.md",
      rev: "2",
      bytes: 9,
      pinnable: false,
    },
    page: {
      title: "Seed Trays",
      show: "page",
      page: {
        title: "Seed Trays",
        sections: [
          { id: "trays", rows: [{ kind: "value", id: "t1", label: "Tomato", value: "24" }] },
        ],
      },
    },
    dressed: {
      title: "Bed Planner",
      show: "dressed",
      path: "/at/w/p-greenhouse/t/i-beds?app=oppi.mobile.thing",
    },
    elsewhere: {
      title: "Bed Planner",
      show: "elsewhere",
      message: "Open it on the computer this server runs on.",
    },
  };
  return {
    capability,
    iconsCapability,
    watches: {
      tree: watch("oppi.places", "tree"),
      place: watch("oppi.place.page", "p-greenhouse"),
      item: { ...watch("oppi.item", "i-vents"), draws: ["file", "page", "dressed"] },
      treeWithIcons: { ...watch("oppi.places", "tree"), draws: ["icon"] },
      placeWithIcons: { ...watch("oppi.place.page", "p-greenhouse"), draws: ["icon"] },
    },
    tree,
    treeWithIcons,
    treeOps: diffRevisions(
      tree as unknown as JsonValue,
      changed as unknown as JsonValue,
    ) as ConversationDocOp[],
    changed,
    place,
    items,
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
 * item with a field this vocabulary lacks (drawn without it); an item whose `action` comes in a
 * shape this vocabulary does not read, with its fallback (drawn as that, so its button is never
 * lost silently); a text row whose author wrote its fallback; and a button with none.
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
          // A known kind with a field this vocabulary lacks.
          newer({
            kind: "item",
            id: "nightly",
            title: "Nightly build",
            headline: { url: "datasource:ci/nightly.csv", key: "Duration" },
          }),
          // A known kind with a field it uses in a later shape (an action as a list).
          newer({
            kind: "item",
            id: "deploy",
            title: "Deploy",
            action: [{ id: "pause", title: "Pause" }],
            fallback: "Deploy · Paused",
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

/** When the running jobs started, in epoch milliseconds: a fixed instant, so the bytes hold. */
const JOBS_SINCE = 1_764_316_800_000;

/**
 * Background jobs as a view draws them: two running (one with progress), each with Stop and its
 * output tail behind the disclosure, the first with Stop in its swipe too; one finished, in a
 * section that opens folded, whose swipe removes it; and the places the jobs wrote, as tiles.
 * Stop's title, symbol, role and confirmation are what the view's `stop` action lends them as the
 * host draws the page.
 */
/**
 * A list of what waits for the person, each thing a card, with what an app from before cards draws of it:
 * the sections' headers, and the rows' symbols and statuses.
 */
function cardsPage(): ScreenPage {
  const website = {
    place: "Website",
    placeIcon: { kind: "symbol", name: "globe" } as const,
  };
  const decline = {
    id: "decline",
    title: "Decline",
    symbol: "xmark.circle",
    role: "destructive" as const,
    as: "careful" as const,
    undo: true as const,
    confirm: { title: "Decline this request?", button: "Decline" },
  };
  return {
    title: "Inbox",
    note: "Waiting for me",
    noteCount: 3,
    sections: [
      {
        id: "links",
        header: "Schedules · Website",
        card: true,
        rows: [
          {
            kind: "item",
            id: "links.words",
            title: "The schedule “Broken links” failed",
            subtitle: "The model's answer failed.",
            symbol: "questionmark.circle",
            state: "failed",
            from: { title: "Schedules", symbol: "calendar.badge.clock", ...website },
            home: { workspace: "website" },
            at: JOBS_SINCE,
            actions: [decline],
            detail: [
              { kind: "value", id: "links.started", label: "Started", value: "By hand, 12:38 AM" },
              { kind: "value", id: "links.next", label: "Next run", value: "Today at 6:30 AM" },
            ],
          },
          {
            kind: "button",
            id: "links.again",
            title: "Run again",
            symbol: "arrow.clockwise",
            as: "main",
            undo: true,
            action: "answer",
          },
          { kind: "button", id: "links.leave", title: "Leave it", undo: true, action: "answer" },
        ],
      },
      {
        id: "water",
        header: "Autumn work · Greenhouse",
        card: true,
        rows: [
          {
            kind: "item",
            id: "water.words",
            title: "Water the seedlings tonight?",
            symbol: "questionmark.circle",
            state: "waiting",
            from: {
              title: "Autumn work",
              symbol: "bubble.left",
              place: "Greenhouse",
              placeIcon: { kind: "emoji", value: "🌱" },
            },
            at: JOBS_SINCE,
            actions: [decline],
          },
          {
            kind: "button",
            id: "water.yes",
            title: "Yes, for 10 minutes",
            undo: true,
            action: "answer",
          },
          {
            kind: "text",
            id: "water.why",
            text: "The soil sensor reads 18 %.",
            style: "footnote",
            tone: "secondary",
          },
          {
            kind: "button",
            id: "water.no",
            title: "No, wait for tomorrow",
            undo: true,
            action: "answer",
          },
        ],
      },
      {
        id: "plan",
        header: "Schedules · Greenhouse",
        card: true,
        rows: [
          {
            kind: "item",
            id: "plan.words",
            title: "“Bed plan” is done",
            symbol: "checkmark.circle",
            status: { text: "Done", tone: "success" },
            state: "done",
            from: { title: "Schedules", symbol: "calendar.badge.clock", place: "Greenhouse" },
            at: JOBS_SINCE,
            link: "oppi://session/8a7f2c31",
            artifacts: [
              { file: "beds/plan.png", session: "8a7f2c31", name: "plan.png", kind: "picture" },
              { file: "/srv/greenhouse/beds.pdf", name: "beds.pdf", size: 48_213, rev: "2" },
            ],
          },
        ],
      },
    ],
  };
}

/** A request that takes a yes signed on the device; any other app draws the words. */
function cardApprovalPage(): ScreenPage {
  return {
    title: "Inbox",
    sections: [
      {
        id: "hay",
        header: "Barn work · Barn",
        card: true,
        rows: [
          {
            kind: "item",
            id: "hay.words",
            title: "Make: document “Hay”",
            symbol: "shield",
            state: "waiting",
            from: { title: "Barn work", symbol: "bubble.left", place: "Barn" },
            at: JOBS_SINCE,
            actions: [
              { id: "decline", title: "Decline", role: "destructive", as: "careful", undo: true },
            ],
          },
          {
            kind: "text",
            id: "hay.elsewhere",
            text: "Answer it on your computer.",
            style: "footnote",
            tone: "secondary",
            approval: "req-hay",
          },
        ],
      },
    ],
  };
}

/** A page about one question: every option in sight with its picture, and its buttons in reach. */
function cardQuestionPage(): ScreenPage {
  const picture = (name: string) => ({
    file: `icons/${name}.png`,
    session: "8a7f2c31",
    name: `${name}.png`,
    size: 91_204,
    kind: "picture" as const,
  });
  return {
    title: "Question",
    sections: [
      {
        id: "asked",
        header: "Autumn work · Greenhouse",
        card: true,
        rows: [
          {
            kind: "item",
            id: "question",
            title: "Which icon should the Greenhouse app get?",
            from: { title: "Autumn work", symbol: "bubble.left", place: "Greenhouse" },
            at: JOBS_SINCE,
          },
        ],
      },
      {
        id: "context",
        header: "From the agent",
        card: true,
        rows: [{ kind: "markdown", id: "told", markdown: "All three are checked at **29 px**." }],
      },
      {
        id: "answer",
        header: "Your answer",
        rows: [
          {
            kind: "choice",
            id: "pick",
            label: "Your pick",
            value: "",
            open: true,
            options: [
              { value: "", title: "None" },
              {
                value: "0",
                title: "Leaf",
                footer: "Leaf · Reads best when small",
                why: "Reads best when small",
                recommended: true,
                file: picture("leaf"),
              },
              { value: "1", title: "Glass house", footer: "Glass house", file: picture("house") },
            ],
          },
          { kind: "field", id: "remark", placeholder: "A remark", input: "multiline" },
        ],
      },
      {
        id: "beds",
        rows: [
          {
            kind: "choice",
            id: "beds.picks",
            label: "Your picks",
            value: ["beds.leeks"],
            open: true,
            several: true,
            options: [
              {
                value: "beds.leeks",
                title: "Leeks",
                why: "Need the longest start",
                recommended: true,
              },
              { value: "beds.beans", title: "Broad beans", why: "Can go outside in March" },
            ],
          },
        ],
      },
      {
        id: "decline",
        rows: [
          {
            kind: "button",
            id: "decline",
            title: "Decline",
            as: "quiet",
            role: "destructive",
            undo: true,
            action: "decline",
          },
        ],
      },
    ],
    submit: {
      title: "Send answer",
      symbol: "arrow.up",
      action: "submit",
      requiresAny: ["pick", "remark", "beds.picks"],
    },
    foot: ["decline"],
  };
}

function runningWorkPage(): ScreenPage {
  const stop = (job: string, title: string) => ({
    id: "stop",
    title: "Stop",
    values: { job },
    symbol: "stop",
    role: "destructive" as const,
    confirm: { title: `Stop ${title}?`, message: "Its output so far is kept.", button: "Stop" },
  });
  const running = { text: "Running", symbol: "play", tone: "accent" as const };
  return {
    title: "Background Jobs",
    summary: {
      title: "2 jobs running",
      subtitle: "npm test",
      symbol: "terminal",
      status: running,
      since: JOBS_SINCE,
      progress: 0.42,
    },
    sections: [
      {
        id: "running",
        header: "Running",
        rows: [
          {
            kind: "item",
            id: "job.test",
            title: "npm test",
            subtitle: "server · 214 of 512 files",
            symbol: "terminal",
            status: running,
            since: JOBS_SINCE,
            progress: 0.42,
            action: stop("test", "npm test"),
            actions: [stop("test", "npm test")],
            detail: [
              {
                kind: "text",
                id: "job.test.output",
                text: [
                  " ✓ tests/pane-link.test.ts (41 tests) 38ms",
                  " ✓ tests/screens-stream.test.ts (27 tests) 1.2s",
                  " ❯ tests/plugin-host.test.ts 14/52",
                ].join("\n"),
                style: "footnote",
                mono: true,
                selectable: true,
              },
              {
                kind: "value",
                id: "job.test.command",
                label: "Command",
                value: "npm test",
                mono: true,
              },
            ],
          },
          {
            kind: "item",
            id: "job.dev",
            title: "bun run dev",
            subtitle: "web · localhost:5173",
            symbol: "globe",
            // An icon the person chose leads the row where the app draws icons; `symbol` elsewhere.
            icon: { kind: "emoji", value: "🦊" },
            status: running,
            since: JOBS_SINCE - 1_800_000,
            action: stop("dev", "bun run dev"),
            detail: [
              {
                kind: "text",
                id: "job.dev.output",
                text: "  VITE v7.1.0  ready in 412 ms\n  ➜  Local:   http://localhost:5173/",
                style: "footnote",
                mono: true,
                selectable: true,
              },
            ],
          },
        ],
      },
      {
        id: "finished",
        header: "Finished",
        collapsed: true,
        rows: [
          {
            kind: "item",
            id: "job.lint",
            title: "npm run lint",
            subtitle: "Took 42 s",
            symbol: "checkmark.circle",
            status: { text: "Exit 0", symbol: "checkmark.circle.fill", tone: "success" },
            link: "oppi://file?workspace=ws-1&path=.oppi/jobs/lint.log",
            actions: [
              {
                id: "remove",
                title: "Remove",
                values: { job: "lint" },
                symbol: "trash",
                role: "destructive",
              },
            ],
          },
        ],
      },
      {
        id: "output",
        header: "Output",
        layout: "tiles",
        rows: [
          {
            kind: "item",
            id: "coverage",
            title: "Coverage",
            link: "oppi://file?workspace=ws-1&path=coverage/index.html",
          },
          {
            kind: "item",
            id: "log",
            title: "Test log",
            subtitle: "npm test",
            link: "oppi://file?workspace=ws-1&path=.oppi/jobs/test.log",
          },
          { kind: "item", id: "sim", title: "Simulator", link: "oppi://stream/sim" },
        ],
      },
    ],
  };
}

/**
 * A test-only page with a page-level `note`: a sentence long enough to wrap on a phone, above a
 * headed section of rows, so both sides prove the caption and where it sits.
 */
function pageNote(): ScreenPage {
  return {
    title: "Note",
    note:
      "This test-only note is deliberately long so the caption wraps onto more than one line " +
      "on a phone, above the first section and its rows.",
    sections: [
      {
        id: "first",
        header: "First",
        rows: [
          { kind: "item", id: "one", title: "First row", subtitle: "Under the note" },
          { kind: "text", id: "two", text: "A row on the first section's card." },
        ],
      },
      {
        id: "second",
        header: "Second",
        rows: [{ kind: "value", id: "three", label: "State", value: "Ready" }],
      },
    ],
  };
}

/** The Skills plugin's pages: a searchable list, a Skill, and its files by folder. */
/** A project's page as rows: what it holds, the newest first few, and the projects inside it. */
export const PROJECT_AT = 1_766_394_000_000;
/** One thing counted by state: the rows of a count in place, a page for the many, none of a third. */
function countsPage(): ScreenPage {
  const worker = (id: string, more: object): ScreenItemRow => ({
    kind: "item",
    id,
    title: id,
    link: `oppi://session/s-release.${id}`,
    ...more,
  });
  return {
    title: "Subagents",
    summary: {
      title: "Subagents",
      symbol: "person.2",
      tallies: [
        { title: "Needs you", value: 1, tone: "warning" },
        { title: "Working", value: 2, tone: "accent" },
        { title: "Done", value: 281, tone: "secondary" },
      ],
    },
    sections: [
      {
        id: "subagents",
        rows: [
          {
            kind: "counts",
            id: "states",
            closed: ["migration-plan", "sync-engine"],
            counts: [
              {
                id: "needs",
                title: "Needs you",
                value: 1,
                tone: "warning",
                rows: [
                  worker("migration-plan", {
                    subtitle: "Drop the old cache table now, or keep it for one more release?",
                  }),
                ],
              },
              {
                id: "working",
                title: "Working",
                value: 2,
                tone: "accent",
                push: "working",
                rows: [worker("sync-engine", { subtitle: "bash", since: PROJECT_AT })],
              },
              { id: "failed", title: "Failed", value: 0, tone: "danger", push: "failed" },
              { id: "done", title: "Done", value: 281, tone: "secondary", push: "done" },
            ],
          },
        ],
      },
    ],
  };
}

function projectPage(): ScreenPage {
  const thing = (id: string, title: string, subtitle: string, symbol: string): ScreenRow => ({
    kind: "item",
    id,
    title,
    subtitle,
    symbol,
    place: "p-orchard",
    placeItem: id,
  });
  const session = (id: string, title: string, minutes: number, more = {}): ScreenRow => ({
    kind: "session",
    id,
    title,
    at: PROJECT_AT - minutes * 60_000,
    place: "p-orchard",
    ...more,
  });
  const note = (id: string, title: string, minutes: number): ScreenRow => ({
    kind: "item",
    id,
    title,
    at: PROJECT_AT - minutes * 60_000,
    actions: [{ id: "archive", title: "Archive", symbol: "archivebox", fullSwipe: false }],
  });
  return {
    title: "Orchard",
    sections: [
      {
        id: "things",
        header: "Things",
        rows: [
          thing("i-plan", "Planting plan", "Document", "doc.text"),
          thing("i-sketch", "Irrigation sketch", "Board · on computer", "rectangle.3.group"),
        ],
      },
      {
        id: "notes",
        header: "Notes",
        rows: [
          note("n-crates", "Count the crates", 3),
          note("n-pump", "Fix the pump", 42),
          note("n-frost", "Frost alarm by text", 1_500),
        ],
        more: { after: 2, title: "Load more", page: "p-orchard/notes/3" },
      },
      {
        id: "sessions",
        header: "Sessions",
        rows: [
          session("s-switch", "Order the new float switch", 3, { mark: "needs_you" }),
          session("s-pump", "Fix the pump", 5, {
            mark: "failed",
            reason: "The model's sign-in has expired.",
          }),
          session("s-heat", "Heating costs", 9, { mark: "working" }),
          session("s-trays", "Count the trays", 20, { mark: "unread" }),
          session("s-frost", "Frost alarm", 42),
        ],
      },
      {
        id: "projects",
        header: "Projects",
        rows: [
          {
            kind: "item",
            id: "p-greenhouse",
            title: "Greenhouse",
            subtitle: "1 working",
            symbol: "folder",
            place: "p-greenhouse",
          },
        ],
      },
    ],
  };
}

/** The notes past the page's own: the last part, so it names no page after it. */
function projectMorePage(): ScreenPage {
  return {
    title: "Orchard",
    sections: [
      {
        id: "notes",
        rows: [
          // On the part before it too: it moved up as this one was read.
          { kind: "item", id: "n-frost", title: "Frost alarm by text", at: PROJECT_AT },
          { kind: "item", id: "n-saw", title: "Sharpen the saw", at: PROJECT_AT - 200_000_000 },
        ],
        footer: "Older notes are on your computer.",
      },
    ],
  };
}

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

/** The chat whose views the fixture draws. */
const CHAT_SESSION = "2f6c1a9e-session";

/**
 * One durable chat's views: its board (one item done, one with Done) and its shelf (a file and a
 * subagent), each as the host sends it, and the chat's index of both, made from their summaries.
 */
function chatPages() {
  const at: ViewAt = {
    page: VIEW_FIRST_PAGE,
    // Pages read nothing: the conversation `load` reads stands unused.
    target: {
      scope: "session",
      sessionId: CHAT_SESSION,
      conversation: { conversationId: 1 } as unknown as ViewConversation,
    },
  };
  const boardPage = viewPageLent(
    board.page(
      {
        items: [
          { id: "item-1", title: "Write the release notes", done: true },
          { id: "item-2", title: "Ship it", done: false },
        ],
      },
      at,
    )!,
    board as View,
  );
  const shelfPage = viewPageLent(
    shelf.page(
      {
        files: [
          {
            kind: "item",
            id: "file:3b1f0c2a9d8e7f60",
            title: "report.pdf",
            link: `oppi://file?session=${CHAT_SESSION}&path=out/report.pdf`,
          },
        ],
        subagents: [
          {
            kind: "item",
            id: "session:9e2d4c1b0a7f6e53",
            title: "Reviewer",
            link: "oppi://session/7d1e-child",
          },
        ],
      },
      at,
    )!,
    shelf as View,
  );
  return {
    chatIndex: chatIndexPage([
      chatIndexItem(board, CHAT_SESSION, boardPage.summary),
      chatIndexItem(shelf, CHAT_SESSION, shelfPage.summary),
    ]),
    board: boardPage,
    shelf: shelfPage,
  };
}

/**
 * The example-groups plugin's pages over a fixed state: All on the sidebar (an ungrouped tile,
 * Docs as tiles, Reading as rows, Code folded), Work in a chat (the chat's own session first),
 * and the Rename… form a header menu presents.
 */
function groupsPages() {
  const web = (url: string) => `oppi://browser?url=${url}`;
  const snapshot = {
    revision: 7,
    value: {
      groups: [
        { id: "g-docs", name: "Docs", layout: "tiles" },
        { id: "g-reading", name: "Reading", layout: "rows" },
        { id: "g-code", name: "Code", layout: "tiles", collapsed: true },
      ],
      segments: [
        { id: "s-work", name: "Work", groups: ["g-docs", "g-code"] },
        { id: "s-reading", name: "Reading", groups: ["g-reading"] },
      ],
      places: [
        {
          id: "p-example",
          title: "Example Domain",
          link: web("https://example.com/"),
          group: null,
        },
        {
          id: "p-hig",
          title: "Segmented controls",
          link: web(
            "https://developer.apple.com/design/human-interface-guidelines/segmented-controls",
          ),
          group: "g-docs",
        },
        {
          id: "p-collection",
          title: "UICollectionView",
          link: web("https://developer.apple.com/documentation/uikit/uicollectionview"),
          group: "g-docs",
        },
        {
          id: "p-swift",
          title: "Swift.org",
          link: web("https://www.swift.org/"),
          group: "g-reading",
        },
        {
          id: "p-oppi",
          title: "Oppi",
          link: web("https://github.com/duh17/oppi"),
          group: "g-reading",
        },
        {
          id: "p-readme",
          title: "README",
          link: "oppi://file?host=1&path=~/.pi/agent/plugins/example-groups/README.md",
          group: "g-code",
        },
      ],
    },
  };
  const draw = (view: View, page: string, target: ViewAt["target"]) =>
    viewPageLent(view.page(snapshot, { page, target })!, view);
  const chat: ViewAt["target"] = {
    scope: "session",
    sessionId: CHAT_SESSION,
    conversation: { conversationId: 1 } as unknown as ViewConversation,
  };
  return {
    groups: draw(groups as View, VIEW_FIRST_PAGE, { scope: "server" }),
    groupsWork: draw(groupsInChat as View, "segment/s-work", chat),
    groupsRename: draw(groups as View, "rename/g-reading", { scope: "server" }),
  };
}

/** The Dictation Dictionary's pages in a workspace's scope: both lists, and one phrase. */
function dictionaryPages() {
  const read = {
    global: { revision: 3, phrases: ["Oppi", "kiwi"] },
    workspace: { revision: 1, phrases: ["kiwi", "OppiCore"] },
    provider: "xai",
  };
  return {
    dictionary: dictionaryListPage(read),
    dictionaryPhrase: phrasePage(read, phrasePath("global", "kiwi")) as ScreenPage,
  };
}

export function serializeScreensFixture(): string {
  return JSON.stringify(buildScreensFixture(), null, 2) + "\n";
}
