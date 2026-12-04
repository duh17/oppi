import {
  appendFileSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { stripVTControlCharacters } from "node:util";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { WebSocketServer } from "ws";
import { afterEach, describe, expect, it } from "vitest";
import { runCli } from "../src/cli/runner.js";
import { PluginHost } from "../src/plugin-host.js";
import { serveServerDocs } from "../src/plugin-server-docs.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { ConfigStore } from "../src/storage/config-store.js";
import type { ScreenItemRow, ScreenPage, ScreensClientMessage } from "../src/types.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";
import { screensClient } from "./harness/screens-client.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The example-groups plugin as an owner installs it, on a real plugin host and screens stream:
// its menu entries, header menus and Edit run with what the page holds, its state is one server
// document, and `oppi view run` drives the same actions from the command line.

const EXAMPLE = fileURLToPath(new URL("../plugins/example-groups/", import.meta.url));

const cleanups: (() => Promise<unknown> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
  serveServerDocs(undefined);
});

/**
 * A plugin host with example-groups in the owner's plugins, its documents under `dataDir`; `edit`
 * changes its code first.
 */
async function groupsHost(
  dataDir = makeTempDir("oppi-groups-data-"),
  edit: (code: string) => string = (code) => code,
) {
  const base = makeTempDir("oppi-groups-");
  const builtInDir = join(base, "built-in");
  // The host needs one built-in; this one offers nothing.
  mkdirSync(join(builtInDir, "none"), { recursive: true });
  writeFileSync(
    join(builtInDir, "package.json"),
    JSON.stringify({ name: "test-built-ins", private: true, chord: { plugins: ["./none"] } }),
  );
  writeFileSync(join(builtInDir, "none", "package.json"), JSON.stringify({ name: "none" }));
  writeFileSync(
    join(builtInDir, "none", "server.ts"),
    'import { definePlugin } from "oppi/v1";\nexport default definePlugin({ views: [] });\n',
  );
  const plugin = join(base, "agent", "plugins", "example-groups");
  mkdirSync(plugin, { recursive: true });
  for (const file of ["package.json", "README.md"])
    copyFileSync(join(EXAMPLE, file), join(plugin, file));
  writeFileSync(join(plugin, "server.ts"), edit(readFileSync(join(EXAMPLE, "server.ts"), "utf8")));
  serveServerDocs(join(dataDir, "plugins"));
  const host = new PluginHost({
    builtInDir,
    agentDir: join(base, "agent"),
    required: new Set(),
    core: { first: [CodingTools], afterBuiltIns: [] },
  });
  cleanups.push(() => host.close());
  const report = await host.load();
  expect(report.errors).toEqual([]);
  return { host, dataDir, plugin };
}

function streamOf(host: PluginHost) {
  const mux = new ScreensStreamMux({
    views: async () => host.views(),
    features: () => SERVER_FEATURE_DEFAULTS,
    workspaceExists: () => false,
  });
  const client = screensClient(mux);
  cleanups.push(() => client.ws.terminate());
  return { mux, ...client };
}

const sectionOf = (page: unknown, id: string) =>
  (page as ScreenPage).sections.find((section) => section.id === id);
const idsIn = (page: unknown, id: string) => sectionOf(page, id)?.rows.map((row) => row.id);

type Act = Omit<Extract<ScreensClientMessage, { type: "act" }>, "type" | "watch" | "call">;

/** Opens example-groups: `watch` opens one of its pages, whose `act` answers with its result. */
async function opened() {
  const { host, dataDir, plugin } = await groupsHost();
  const client = streamOf(host);
  let calls = 0;
  const watch = async (id: string, path: string) => {
    client.send({
      type: "watch",
      watch: id,
      entry: "example-groups",
      scope: "server",
      page: path,
      v: 1,
    });
    const page = () => client.replica(id) as ScreenPage;
    await client.until(() => {
      if (!page() || page().state?.kind === "loading") throw new Error("no page yet");
    });
    const act = async (message: Act) => {
      const call = `c${(calls += 1)}`;
      client.send({ type: "act", watch: id, call, ...message });
      return client.until(() => {
        const found = client.ws.sent.find(
          (frame) => frame.type === "result" && frame.call === call,
        );
        if (!found) throw new Error("no result yet");
        return found;
      });
    };
    return { page, act };
  };
  const { page, act } = await watch("w1", "list");
  await client.until(() => expect(idsIn(page(), "g-reading")).toEqual(["p-swift", "p-oppi"]));
  const file = join(dataDir, "plugins", "example-groups", "example.groups.json");
  /** The server document's file as stored, or undefined before its first change. */
  const stored = () => (existsSync(file) ? readFileSync(file, "utf8") : undefined);
  return { ...client, host, dataDir, plugin, page, act, watch, stored };
}

describe("view collections", () => {
  it("runs a menu entry with the values it carries, chosen by the values the app sends back", async () => {
    const { act, page, until } = await opened();
    expect(
      await act({ action: "move", row: "p-swift", values: [{ field: "group", value: "g-docs" }] }),
    ).toMatchObject({ ok: true });
    await until(() =>
      expect(idsIn(page(), "g-docs")).toEqual(["p-hig", "p-collection", "p-swift"]),
    );
    // The moved item's menu checks its new group.
    const swift = sectionOf(page(), "g-docs")?.rows.find(
      (row) => row.id === "p-swift",
    ) as ScreenItemRow;
    const moveTo = swift.menu?.[0];
    expect(moveTo && "children" in moveTo ? moveTo.children : []).toContainEqual(
      expect.objectContaining({
        id: "move",
        title: "Docs",
        checked: true,
        values: { group: "g-docs" },
      }),
    );
  });

  it("refuses values no entry of that row carries, and a menu action without its row", async () => {
    const { act, page, stored } = await opened();
    const before = stored();
    for (const forged of [
      { action: "move", row: "p-swift", values: [{ field: "group", value: "g-forged" }] },
      { action: "move", values: [{ field: "group", value: "g-docs" }] },
      // Without values, a row's menu entries of one action carry several sets: none is chosen.
      { action: "move", row: "p-swift" },
      // Values no menu entry carries never fall back to the row's swipe action of that id.
      { action: "remove", row: "p-example", values: [{ field: "group", value: "g-docs" }] },
    ])
      expect(await act(forged)).toMatchObject({ ok: false });
    expect(stored()).toBe(before);
    expect(idsIn(page(), "g-reading")).toEqual(["p-swift", "p-oppi"]);
    // A row's swipe action needs no values: the row names one set.
    expect(await act({ action: "remove", row: "p-example" })).toMatchObject({ ok: true });
  });

  it("runs a header menu's entry for its section, and only with its entries' values", async () => {
    const { act, page, until, stored } = await opened();
    const before = stored();
    for (const forged of [
      { action: "layout", section: "g-reading", values: [{ field: "layout", value: "grid" }] },
      { action: "layout", section: "g-nowhere", values: [{ field: "layout", value: "tiles" }] },
      // A heading's entry with a row of the client's choosing: the action would read that row.
      {
        action: "layout",
        section: "g-reading",
        row: "p-forged",
        values: [{ field: "layout", value: "tiles" }],
      },
    ])
      expect(await act(forged)).toMatchObject({ ok: false });
    expect(stored()).toBe(before);
    expect(
      await act({
        action: "layout",
        section: "g-reading",
        values: [{ field: "layout", value: "tiles" }],
      }),
    ).toMatchObject({ ok: true });
    await until(() => expect(sectionOf(page(), "g-reading")?.layout).toBe("tiles"));
  });

  it("refuses an action on a page of the view that does not offer it there", async () => {
    const { act, watch, page, stored } = await opened();
    const before = stored();
    // Rename is a form: it offers no menu at all, whatever the view's other pages do.
    const rename = await watch("w2", "rename/g-docs");
    // Work shows Docs and Code; Reading, and Swift.org in it, are not on it.
    const work = await watch("w3", "segment/s-work");
    for (const [on, forged] of [
      [
        rename,
        {
          action: "layout",
          section: "g-reading",
          values: [{ field: "layout", value: "rows-forged" }],
        },
      ],
      [rename, { action: "deleteGroup", section: "g-reading" }],
      [rename, { action: "move", row: "p-swift", values: [{ field: "group", value: "g-code" }] }],
      // An act left over from the All page arrives after the switcher chose Work.
      [work, { action: "move", row: "p-swift", values: [{ field: "group", value: "g-docs" }] }],
      [work, { action: "deleteGroup", section: "g-reading" }],
      // Work's menus offer only Work's groups' entries.
      [work, { action: "moveGroup", section: "g-reading", values: [{ field: "by", value: "up" }] }],
    ] as const)
      expect(await on.act(forged as Act)).toMatchObject({ ok: false });
    expect(stored()).toBe(before);
    expect(idsIn(page(), "g-reading")).toEqual(["p-swift", "p-oppi"]);
    // What the form does offer still runs: its submit with the draft.
    expect(
      await rename.act({ action: "rename", values: [{ field: "name", value: "Guides" }] }),
    ).toMatchObject({ ok: true });
  });

  it("sends Edit's order to the page's edit action alone, in ids the page holds", async () => {
    const { act, page, until, stored } = await opened();
    const order = [
      { section: "g-docs", items: ["p-collection", "p-swift", "p-hig"] },
      { section: "g-reading", items: ["p-oppi"] },
    ];
    const before = stored();
    for (const forged of [
      { action: "move", row: "p-swift", order },
      { action: "reorder", order: [{ section: "g-docs", items: ["p-forged"] }] },
      { action: "reorder", order: [{ section: "g-nowhere", items: [] }] },
      {
        action: "reorder",
        order: [
          { section: "g-docs", items: ["p-hig"] },
          { section: "g-docs", items: [] },
        ],
      },
      { action: "reorder", order: [{ section: "g-docs", items: ["p-hig", "p-hig"] }] },
    ])
      expect(await act(forged)).toMatchObject({ ok: false });
    expect(stored()).toBe(before);
    expect(await act({ action: "reorder", order })).toMatchObject({ ok: true });
    await until(() => {
      expect(idsIn(page(), "g-docs")).toEqual(["p-collection", "p-swift", "p-hig"]);
      expect(idsIn(page(), "g-reading")).toEqual(["p-oppi"]);
    });
  });

  it("fails a page whose menu names an action that is not an entry's", async () => {
    const { host } = await groupsHost(undefined, (code) =>
      code.replace(/(layout: \{\n\s+title: "Layout",\n\s+)entry: true,\n/, "$1"),
    );
    const client = streamOf(host);
    client.send({
      type: "watch",
      watch: "w1",
      entry: "example-groups",
      scope: "server",
      page: "list",
      v: 1,
    });
    await client.until(() =>
      expect((client.replica("w1") as ScreenPage | undefined)?.state?.kind).toBe("failed"),
    );
  });

  it("fails a page whose button or bar item names an entry's action", async () => {
    for (const edit of [
      (code: string) =>
        code.replace(
          'edit: { action: "reorder" },',
          'edit: { action: "reorder" }, bar: [{ id: "b", title: "Move", action: "move" }],',
        ),
      (code: string) =>
        code.replace(
          /\n    sections,\n  \};/,
          '\n    sections: [...sections, { id: "b", rows: [{ kind: "button", id: "b", title: "Remove", action: "remove" }] }],\n  };',
        ),
    ]) {
      const { host } = await groupsHost(undefined, (code) => {
        const edited = edit(code);
        expect(edited).not.toBe(code);
        return edited;
      });
      const client = streamOf(host);
      client.send({
        type: "watch",
        watch: "w1",
        entry: "example-groups",
        scope: "server",
        page: "list",
        v: 1,
      });
      await client.until(() =>
        expect((client.replica("w1") as ScreenPage | undefined)?.state?.kind).toBe("failed"),
      );
    }
  });

  it("keeps its state in its server document, which a restarted server reads back", async () => {
    const { act, dataDir } = await opened();
    await act({ action: "move", row: "p-swift", values: [{ field: "group", value: "" }] });
    const file = join(dataDir, "plugins", "example-groups", "example.groups.json");
    expect(JSON.parse(readFileSync(file, "utf8"))).toMatchObject({
      kind: "example.groups",
      version: 1,
      revision: 1,
    });
    // A restart: a new host over the same data folder.
    const { host } = await groupsHost(dataDir);
    const client = streamOf(host);
    client.send({
      type: "watch",
      watch: "w9",
      entry: "example-groups",
      scope: "server",
      page: "list",
      v: 1,
    });
    await client.until(() =>
      expect(idsIn(client.replica("w9"), "ungrouped")).toEqual(["p-example", "p-swift"]),
    );
  });

  it("keeps its server document after its plugin reloads with new code", async () => {
    const { host, plugin, act, page, until, stored } = await opened();
    appendFileSync(join(plugin, "server.ts"), "\n// Changed.\n");
    const report = await host.reload();
    expect(report.errors).toEqual([]);
    // The open page loads again from the document, and an action still writes it.
    expect(
      await act({ action: "move", row: "p-swift", values: [{ field: "group", value: "g-docs" }] }),
    ).toMatchObject({ ok: true });
    await until(() =>
      expect(idsIn(page(), "g-docs")).toEqual(["p-hig", "p-collection", "p-swift"]),
    );
    expect(JSON.parse(stored() ?? "{}")).toMatchObject({ revision: 1 });
  });
});

describe("oppi view run", () => {
  /** A local API over the plugin host: `/server/info` and `WS /screens/stream`. */
  async function served() {
    const { host } = await groupsHost();
    const mux = new ScreensStreamMux({
      views: async () => host.views(),
      features: () => SERVER_FEATURE_DEFAULTS,
      workspaceExists: () => false,
    });
    const dataDir = makeTempDir("oppi-view-run-");
    writeFileSync(
      join(dataDir, "config.json"),
      JSON.stringify({
        ...ConfigStore.getDefaultConfig(dataDir),
        token: "test-owner-token",
        tls: { mode: "disabled" },
      }),
    );
    const server = createServer((req, res) => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          capabilities: {
            screens: {
              v: 1,
              entries: host
                .views()
                .views()
                .map(({ view }) => view.id),
            },
          },
        }),
      );
    });
    const sockets = new WebSocketServer({ noServer: true });
    server.on("upgrade", (req, socket, head) =>
      sockets.handleUpgrade(req, socket, head, (ws) => mux.handleWebSocket(ws)),
    );
    await listenOnLocalApiFixture(server, dataDir);
    cleanups.push(() => rmSync(dataDir, { recursive: true, force: true }));
    cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
    cleanups.push(() => sockets.close());
    cleanups.push(() => server.closeAllConnections());
    return dataDir;
  }
  const cli = async (dataDir: string, args: string[]) => {
    const result = await runCli(["view", ...args], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    return { ...result, text: stripVTControlCharacters(result.humanOutput) };
  };
  /** The All page as `oppi view show --json` reads it. */
  const shown = async (dataDir: string): Promise<ScreenPage> => {
    const result = await runCli(["view", "show", "example-groups", "--json"], {
      dataDir,
      captureHuman: true,
    });
    expect(result.exitCode).toBe(0);
    const value = (JSON.parse(result.stdout) as { data?: { value?: ScreenPage } }).data?.value;
    if (!value) throw new Error("no page");
    return value;
  };

  it("runs a row's menu entry and a header menu's, as the app's taps do", async () => {
    const dataDir = await served();
    const moved = await cli(dataDir, [
      "run",
      "example-groups",
      "move",
      "--row",
      "p-swift",
      "group=g-docs",
    ]);
    expect(moved.exitCode).toBe(0);
    const laidOut = await cli(dataDir, [
      "run",
      "example-groups",
      "layout",
      "--section",
      "g-reading",
      "layout=tiles",
    ]);
    expect(laidOut.exitCode).toBe(0);
    const page = await shown(dataDir);
    expect(idsIn(page, "g-docs")).toEqual(["p-hig", "p-collection", "p-swift"]);
    expect(sectionOf(page, "g-reading")?.layout).toBe("tiles");
  });

  it("sends Edit's order as JSON, and fails on what the page does not offer", async () => {
    const dataDir = await served();
    const order = JSON.stringify([{ section: "g-docs", items: ["p-collection", "p-hig"] }]);
    const done = await cli(dataDir, ["run", "example-groups", "reorder", "--order", order]);
    expect(done.exitCode).toBe(0);
    const before = await shown(dataDir);
    expect(idsIn(before, "g-docs")).toEqual(["p-collection", "p-hig"]);
    for (const forged of [
      ["move", "--row", "p-swift", "group=g-forged"],
      // On a page of the view that offers no menu: the rename form.
      ["move", "--row", "p-swift", "group=g-code", "--page", "rename/g-docs"],
      ["deleteGroup", "--section", "g-reading", "--page", "rename/g-docs"],
      ["layout", "--section", "g-reading", "layout=rows-forged", "--page", "rename/g-docs"],
      // Input the command cannot read.
      ["move", "--row", "p-swift", "group"],
    ])
      expect((await cli(dataDir, ["run", "example-groups", ...forged])).exitCode).toBe(1);
    const after = await shown(dataDir);
    expect(after.sections).toEqual(before.sections);
  });

  it("prints the page with its ids for scripts", async () => {
    const dataDir = await served();
    expect((await shown(dataDir)).switcher?.options.map((option) => option.page)).toEqual([
      "list",
      "segment/s-work",
      "segment/s-reading",
    ]);
  });
});
