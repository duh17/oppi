import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { bindOppiHost, type OppiDurableHost } from "../src/durable-extension-api.js";
import { PluginHost } from "../src/plugin-host.js";
import { serveServerDocs } from "../src/plugin-server-docs.js";
import { PinsService, pinsHost } from "../src/pins-service.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type { RouteContext } from "../src/routes/types.js";
import type {
  ScreenItemRow,
  ScreenMenuEntry,
  ScreenPage,
  ScreensClientMessage,
} from "../src/types.js";
import { screensClient } from "./harness/screens-client.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The built-in Pinned plugin on a real plugin host, screens stream and pins service: the server's
// flat pins in groups and segments kept in one server document, by pin id.

const dataDir = makeTempDir("oppi-pinned-data-");
const home = makeTempDir("oppi-pinned-home-");
for (const name of ["a.md", "b.md", "c.md", "d.md", "e.md"]) writeFileSync(join(home, name), name);
const service = new PinsService({
  storage: {
    getDataDir: () => dataDir,
    getWorkspace: () => undefined,
    getSession: (id: string) => (id === "sess-lead" ? { id, name: "Lead" } : undefined),
  } as unknown as RouteContext["storage"],
  homeDir: home,
});
const docPath = join(dataDir, "plugins", "oppi-pinned", "oppi.pinned.json");
/** While set, each listing of the pins is read at once but answered only when it settles. */
let slowList: Promise<void> | undefined;
const pinsForPlugin = pinsHost(service);
bindOppiHost({
  files: { internalUrls: {} },
  pins: () => ({
    ...pinsForPlugin,
    list: async () => {
      const wait = slowList;
      const listed = await pinsForPlugin.list();
      await wait;
      return listed;
    },
  }),
} as unknown as OppiDurableHost);

let host: PluginHost;
beforeAll(async () => {
  const base = makeTempDir("oppi-pinned-host-");
  const builtInDir = join(base, "built-in");
  mkdirSync(builtInDir, { recursive: true });
  writeFileSync(
    join(builtInDir, "package.json"),
    JSON.stringify({ name: "test-built-ins", private: true, chord: { plugins: ["./pinned"] } }),
  );
  cpSync(fileURLToPath(new URL("../plugins/pinned", import.meta.url)), join(builtInDir, "pinned"), {
    recursive: true,
  });
  serveServerDocs(join(dataDir, "plugins"));
  host = new PluginHost({
    builtInDir,
    agentDir: join(base, "agent"),
    required: new Set(),
    core: { first: [CodingTools], afterBuiltIns: [] },
  });
  expect((await host.load()).errors).toEqual([]);
});
afterAll(async () => {
  await host.close();
  serveServerDocs(undefined);
});

/** Pins, by name: `a` to `e` are home files, `lead` a session. */
let ids: Record<string, string>;
beforeEach(async () => {
  const list = await service.list();
  await service.put(list.revision, []);
  rmSync(docPath, { force: true });
  ids = {};
  for (const name of ["a", "b", "c", "d", "e"])
    ids[name] = (
      await service.add({
        target: { kind: "file", origin: "host", path: `~/${name}.md`, line: null },
      })
    ).pinId;
  ids.lead = (
    await service.add({ target: { kind: "session", id: "sess-lead" }, label: "Orchestrator" })
  ).pinId;
});

type Act = Omit<Extract<ScreensClientMessage, { type: "act" }>, "type" | "watch" | "call">;

/** The app on Pinned's `page`: what it holds, and its taps. */
async function open(page = "list") {
  const client = screensClient(
    new ScreensStreamMux({
      views: async () => host.views(),
      features: () => SERVER_FEATURE_DEFAULTS,
      workspaceExists: () => false,
    }),
  );
  client.send({ type: "watch", watch: "w1", entry: "oppi.pinned", scope: "server", page, v: 1 });
  const shown = () => client.replica("w1") as ScreenPage;
  await client.until(() => expect(shown()?.title).toBeTruthy());
  let calls = 0;
  const act = async (message: Act) => {
    const call = `c${(calls += 1)}`;
    client.send({ type: "act", watch: "w1", call, ...message });
    return client.until(() => {
      const found = client.ws.sent.find((frame) => frame.type === "result" && frame.call === call);
      if (!found) throw new Error("no result yet");
      return found as { ok: boolean; message?: string; nav?: unknown };
    });
  };
  /** Runs `action` as `oppi view run` does: its input as a form's draft, by name. */
  const run = (action: string, values: Record<string, string | boolean> = {}) =>
    act({ action, values: Object.entries(values).map(([field, value]) => ({ field, value })) });
  const sections = () => shown().sections.map((section) => [section.id, section.header]);
  const titles = (section: string) =>
    shown()
      .sections.find((candidate) => candidate.header === section || candidate.id === section)
      ?.rows.map((row) => (row.kind === "item" ? row.title : row.id));
  const settled = (check: () => void) => client.until(check);
  const close = () => client.ws.terminate();
  return { shown, act, run, sections, titles, settled, close };
}

const groupId = (page: ScreenPage, name: string): string =>
  page.sections.find((section) => section.header === name)?.id as string;
const doc = () => JSON.parse(readFileSync(docPath, "utf8"));

describe("Pinned", () => {
  it("lists the pins in no group first, then each group, and keeps no copy of a pin", async () => {
    const app = await open();
    expect(await app.run("group-add", { name: "Oppi" })).toMatchObject({ ok: true });
    expect(await app.run("pin-group", { pin: "b.md", group: "oppi" })).toMatchObject({ ok: true });
    expect(await app.run("pin-group", { pin: ids.a as string, group: "Oppi" })).toMatchObject({
      ok: true,
    });
    await app.settled(() => expect(app.titles("Oppi")).toEqual(["b.md", "a.md"]));
    // The default section has no header, comes first, and keeps the server's order.
    expect(app.sections()[0]).toEqual(["default", undefined]);
    expect(app.titles("default")).toEqual(["c.md", "d.md", "e.md", "Orchestrator"]);
    const tile = app.shown().sections[0]?.rows[0] as ScreenItemRow;
    expect(tile).toMatchObject({ link: `oppi://file?host=1&path=${encodeURIComponent("~/c.md")}` });
    expect(tile.subtitle).toBeUndefined();
    // The document holds ids only.
    expect(doc().value.groups).toEqual([
      { id: expect.stringMatching(/^g_/), name: "Oppi", layout: "tiles", pins: [ids.b, ids.a] },
    ]);
    app.close();
  });

  it("drops a pin unpinned elsewhere from its group as it reads", async () => {
    const app = await open();
    await app.run("group-add", { name: "Work", pin: "c.md" });
    await app.run("pin-group", { pin: "d.md", group: "Work" });
    await app.settled(() => expect(app.titles("Work")).toEqual(["c.md", "d.md"]));
    // `oppi pin remove` changes the flat list only.
    await service.remove(ids.c as string);
    await app.settled(() => expect(app.titles("Work")).toEqual(["d.md"]));
    await app.run("group-layout", { group: "Work", layout: "rows" });
    // A row says where the pin lives; a tile leaves that to the app.
    await app.settled(() =>
      expect(app.shown().sections.find((s) => s.header === "Work")?.rows[0]).toMatchObject({
        subtitle: "Home",
      }),
    );
    app.close();
  });

  it("keeps a group move made while another change waits on the pins", async () => {
    const app = await open();
    await app.run("group-add", { name: "Work", pin: "a.md" });
    // A layout change reads the pins, which answer slowly, before f is pinned.
    let answer = () => {};
    slowList = new Promise((resolve) => (answer = resolve));
    const layout = app.run("group-layout", { group: "Work", layout: "rows" });
    await new Promise((resolve) => setTimeout(resolve, 50));
    slowList = undefined;
    // Meanwhile another device pins f and moves it into Work.
    writeFileSync(join(home, "f.md"), "f");
    const f = (
      await service.add({ target: { kind: "file", origin: "host", path: "~/f.md", line: null } })
    ).pinId;
    expect(await app.run("pin-group", { pin: f, group: "Work" })).toMatchObject({ ok: true });
    answer();
    expect(await layout).toMatchObject({ ok: true });
    await app.settled(() => expect(app.titles("Work")).toEqual(["a.md", "f.md"]));
    expect(doc().value.groups[0]).toMatchObject({ layout: "rows", pins: [ids.a, f] });
    app.close();
  });

  it("ungroups a deleted group's pins and drops it from its segments", async () => {
    const app = await open();
    await app.run("group-add", { name: "Oppi", pin: "a.md" });
    await app.run("group-add", { name: "Agents", pin: "b.md" });
    await app.run("segment-add", { name: "Work", groups: "Oppi, Agents" });
    await app.settled(() =>
      expect(app.shown().switcher?.options.map((o) => o.title)).toEqual(["All", "Work"]),
    );
    const oppi = groupId(app.shown(), "Oppi");
    // The header menu's Delete Group, for its own section.
    expect(await app.act({ action: "delete-group", section: oppi })).toMatchObject({ ok: true });
    await app.settled(() =>
      expect(app.titles("default")).toEqual(["a.md", "c.md", "d.md", "e.md", "Orchestrator"]),
    );
    expect(doc().value.segments).toEqual([
      { id: expect.stringMatching(/^s_/), name: "Work", groups: [groupId(app.shown(), "Agents")] },
    ]);
    app.close();
  });

  it("holds group and segment names to 1 to 40 characters, one each whatever the case, and caps their count", async () => {
    const app = await open();
    await app.run("group-add", { name: "Oppi" });
    for (const [name, message] of [
      ["  ", "A group name has 1 to 40 characters."],
      ["x".repeat(41), "A group name has 1 to 40 characters."],
      ["OPPI", "There is a group named Oppi already."],
      ["Two\nlines", "A group name is one line."],
    ])
      expect(await app.run("group-add", { name: name as string })).toEqual(
        expect.objectContaining({ ok: false, message }),
      );
    expect(await app.run("group-rename", { group: "oppi", name: "x".repeat(40) })).toMatchObject({
      ok: true,
    });
    for (let n = 2; n <= 20; n += 1)
      expect(await app.run("group-add", { name: `G${n}` })).toMatchObject({ ok: true });
    expect(await app.run("group-add", { name: "G21" })).toMatchObject({
      ok: false,
      message: "Pinned keeps at most 20 groups.",
    });
    for (let n = 1; n <= 10; n += 1)
      expect(await app.run("segment-add", { name: `S${n}` })).toMatchObject({ ok: true });
    expect(await app.run("segment-add", { name: "S11" })).toMatchObject({
      ok: false,
      message: "Pinned keeps at most 10 segments.",
    });
    expect(await app.run("segment-set", { segment: "s1", name: "s2" })).toMatchObject({
      ok: false,
      message: "There is a segment named S2 already.",
    });
    app.close();
  });

  it("shows a segment's groups only, and refuses a group it does not have", async () => {
    const app = await open();
    await app.run("group-add", { name: "Oppi", pin: "a.md" });
    await app.run("group-add", { name: "Agents", layout: "rows", pin: "b.md" });
    await app.run("group-add", { name: "Training", pin: "c.md" });
    expect(await app.run("segment-add", { name: "Work", groups: "Oppi,Nope" })).toMatchObject({
      ok: false,
      message: "No group named Nope.",
    });
    expect(await app.run("segment-add", { name: "Work", groups: "Agents,Oppi" })).toMatchObject({
      ok: true,
    });
    await app.run("segment-add", { name: "Life", groups: "Training" });
    await app.run("segment-move", { segment: "Life", to: "1" });
    await app.run("group-move", { group: "Training", to: "1" });
    await app.settled(() =>
      expect(app.shown().switcher?.options.map((o) => o.title)).toEqual(["All", "Life", "Work"]),
    );
    const work = app.shown().switcher?.options.find((o) => o.title === "Work");
    const segment = await open(work?.page);
    // No default section; the groups in their own order.
    expect(segment.sections()).toEqual([
      [groupId(app.shown(), "Oppi"), "Oppi"],
      [groupId(app.shown(), "Agents"), "Agents"],
    ]);
    expect(segment.shown().switcher?.selected).toBe(work?.id);
    // Edit Segments: one list, All first and Add Segment last; a segment's menu moves it.
    const edit = await open("segments");
    expect(edit.sections()).toEqual([["segments", "Segments"]]);
    expect(edit.shown().sections[0]?.rows.map((row) => row.id)).toEqual([
      "all",
      app.shown().switcher?.options[1]?.id,
      work?.id,
      "add",
    ]);
    expect(
      await edit.act({
        action: "segment-step",
        row: work?.id,
        values: [{ field: "by", value: "up" }],
      }),
    ).toMatchObject({ ok: true });
    await app.settled(() =>
      expect(app.shown().switcher?.options.map((o) => o.title)).toEqual(["All", "Work", "Life"]),
    );
    edit.close();
    await app.run("segment-set", { segment: "Work", groups: "Training" });
    await segment.settled(() =>
      expect(segment.sections().map(([, header]) => header)).toEqual(["Training"]),
    );
    expect(await app.run("segment-remove", { segment: "Work" })).toMatchObject({ ok: true });
    await app.run("segment-remove", { segment: "Life" });
    await app.settled(() => expect(app.shown().switcher).toBeUndefined());
    segment.close();
    app.close();
  });

  it("applies Edit's order: group membership to the document, the first section's order to the pins", async () => {
    const app = await open();
    await app.run("group-add", { name: "Oppi", pin: "a.md" });
    await app.run("pin-group", { pin: "b.md", group: "Oppi" });
    const oppi = groupId(app.shown(), "Oppi");
    // b moves out to the first section's front, e into Oppi between a and nothing.
    expect(
      await app.act({
        action: "reorder",
        order: [
          { section: "default", items: [ids.b, ids.d, ids.c, ids.lead] as string[] },
          { section: oppi, items: [ids.e, ids.a] as string[] },
        ],
      }),
    ).toMatchObject({ ok: true });
    await app.settled(() => expect(app.titles("Oppi")).toEqual(["e.md", "a.md"]));
    expect(app.titles("default")).toEqual(["b.md", "d.md", "c.md", "Orchestrator"]);
    // The grouped pins keep their places in the server's list; the first section's fill theirs.
    expect((await service.list()).pins.map((pin) => pin.id)).toEqual([
      ids.a,
      ids.b,
      ids.d,
      ids.c,
      ids.e,
      ids.lead,
    ]);
    // An order naming a pin the page does not hold is refused by the host.
    expect(
      await app.act({ action: "reorder", order: [{ section: oppi, items: ["pin_forged"] }] }),
    ).toMatchObject({ ok: false });
    app.close();
  });

  it("moves a pin by the group its menu entry names, and runs no value the page does not offer", async () => {
    const app = await open();
    await app.run("group-add", { name: "Oppi" });
    const oppi = groupId(app.shown(), "Oppi");
    const row = app
      .shown()
      .sections[0]?.rows.find((candidate) => candidate.id === ids.c) as ScreenItemRow;
    const move = row.menu?.[0] as Extract<ScreenMenuEntry, { children: unknown }>;
    expect(
      move.children.map((entry) =>
        "id" in entry ? `${entry.title}:${entry.checked}` : entry.title,
      ),
    ).toEqual(["Oppi:false", "No Group:true", "New Group\u2026"]);
    expect(
      await app.act({ action: "move-to", row: ids.c, values: [{ field: "group", value: oppi }] }),
    ).toMatchObject({ ok: true });
    await app.settled(() => expect(app.titles("Oppi")).toEqual(["c.md"]));
    expect(
      await app.act({
        action: "move-to",
        row: ids.d,
        values: [{ field: "group", value: "g_forged" }],
      }),
    ).toMatchObject({ ok: false });
    // An entry runs only for a row of the page the act arrives on: Edit Segments holds no pin.
    const segments = await open("segments");
    expect(await segments.act({ action: "unpin", row: ids.d })).toMatchObject({ ok: false });
    expect(
      await segments.act({
        action: "move-to",
        row: ids.d,
        values: [{ field: "group", value: oppi }],
      }),
    ).toMatchObject({ ok: false });
    segments.close();
    expect((await service.list()).pins.map((pin) => pin.id)).toContain(ids.d);
    expect(app.titles("Oppi")).toEqual(["c.md"]);
    // Unpin, the item's swipe, changes the server's list.
    expect(await app.act({ action: "unpin", row: ids.c })).toMatchObject({ ok: true });
    expect((await service.list()).pins.map((pin) => pin.id)).not.toContain(ids.c);
    await app.settled(() => expect(app.titles("Oppi")).toEqual([]));
    expect(app.shown().sections.find((s) => s.header === "Oppi")?.footer).toBe("No pins");
    app.close();
  });

  it("marks a pin whose place is gone, whose tap offers Remove Pin, and lets a page title name an unlabeled pin", async () => {
    writeFileSync(join(home, "gone.md"), "gone");
    const gone = (
      await service.add({
        target: { kind: "file", origin: "host", path: "~/gone.md", line: null },
      })
    ).pinId;
    rmSync(join(home, "gone.md"));
    const app = await open();
    const rows = app.shown().sections[0]?.rows as ScreenItemRow[];
    const row = rows.find((candidate) => candidate.id === gone);
    expect(row).toMatchObject({
      gone: true,
      subtitle: "Not found",
      action: {
        id: "unpin",
        title: "Remove Pin",
        confirm: { title: "\u201Cgone.md\u201D isn\u2019t there anymore", button: "Remove Pin" },
      },
    });
    // A pin that is there opens; only an unlabeled one leaves its name to the page's own title.
    const present = rows.find((candidate) => candidate.id === ids.a);
    expect(present?.gone).toBeUndefined();
    expect(present?.action).toBeUndefined();
    expect(present?.titleFromLink).toBe(true);
    expect(rows.find((candidate) => candidate.id === ids.lead)?.titleFromLink).toBeUndefined();
    expect(await app.act({ action: "unpin", row: gone })).toMatchObject({ ok: true });
    expect((await service.list()).pins.map((pin) => pin.id)).not.toContain(gone);
    app.close();
  });

  it("renames a pin from its form, which closes, and shows the empty state with no pins", async () => {
    const form = await open(`rename-pin/${ids.a}`);
    expect(form.shown().submit?.action).toBe("pin-rename");
    expect(
      await form.act({ action: "pin-rename", values: [{ field: "label", value: "Alpha" }] }),
    ).toMatchObject({
      ok: true,
      nav: { kind: "pop" },
    });
    expect((await service.list()).pins.find((pin) => pin.id === ids.a)?.label).toBe("Alpha");
    form.close();
    const list = await service.list();
    await service.put(list.revision, []);
    const app = await open();
    expect(app.shown()).toMatchObject({
      state: { kind: "empty", title: "Nothing Pinned Yet" },
      sections: [],
    });
    app.close();
  });
});
