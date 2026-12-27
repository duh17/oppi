import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, Question, ThingsList, until, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { createUpload } from "../phone/files.ts";
import { composeDisplays, isSetting, itemContent } from "../phone/items.ts";
import { madeAt, placeRows, sessionNow, SessionsHere, sessionView, workspacesNow } from "../phone/places.ts";
import { archive, openSession, rename } from "../phone/session.ts";
import { changing, GLOBAL, type Roam, roam } from "./roam.ts";

const DOCUMENT = "pi.markdown-documents.document";
let pi: Roam;
let ann: PagePerson;
before(async () => {
  pi = await roam("recipes", "plants");
  ann = await owner(pi.server, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const place = async (name: string, inside = GLOBAL, kind: string = Project.name) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input: kind === Project.name ? { folder: pi.server.home } : {} }, ctx))).workspace;
const thing = async (kind: string, name: string, inside: string, input: object = {}) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;

/** Global's own id, which its page goes by. */
const globalIn = ({ places }: { places: { id: string; title: string }[] }) => places.find(({ title }) => title === "Global")!.id;
/** The tree as indented titles. */
const drawn = (tree: { places: { id: string; parent?: string; title: string; archived?: true }[] }) => {
  const under = (parent: string | undefined, depth: number): string[] =>
    tree.places
      .filter((each) => each.parent === parent)
      .flatMap((each) => [`${"  ".repeat(depth)}${each.title}${each.archived ? " (archived)" : ""}`, ...under(each.id, depth + 1)]);
  return under(undefined, 0);
};

it("follows a nested place renamed, moved, archived and restored", async () => {
  const phone = await pi.phone(ann);
  const tree = phone.watch("oppi.places", "tree");
  const [garden, website] = [await place("Garden", GLOBAL, "acme.plants.garden"), await place("Website")];
  const beds = await place("Beds", garden);
  const is = (...rows: string[]) => tree.until((value) => value.places && JSON.stringify(drawn(value)) === JSON.stringify(rows));
  await is("Global", "Garden", "  Beds", "Website");
  const page = phone.watch("oppi.place", beds);
  await pi.at(ann, beds, (held, ctx) => held.setName({ name: "Raised beds" }, ctx));
  await is("Global", "Garden", "  Raised beds", "Website");
  await pi.at(ann, garden, (held, ctx) => held.moveWorkspace({ workspace: beds, to: website }, ctx));
  await is("Global", "Garden", "Website", "  Raised beds");
  await page.until(({ title, path }) => title === "Raised beds" && path[0] === "Website");
  await pi.at(ann, website, (held, ctx) => held.archiveWorkspace({ workspace: beds, archived: true }, ctx));
  await is("Global", "Garden", "Website", "  Raised beds (archived)");
  await page.until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  await pi.at(ann, website, (held, ctx) => held.archiveWorkspace({ workspace: beds, archived: false }, ctx));
  await is("Global", "Garden", "Website", "  Raised beds");
});

it("shows a place's own content and sessions, and no settings", async () => {
  const phone = await pi.phone(ann);
  const kitchen = await place("Kitchen");
  await place("Pantry", kitchen);
  await thing(DOCUMENT, "Plan", kitchen, { markdown: "# Plan" });
  await thing("acme.plants.house-plant", "Basil", kitchen);
  await thing("pi.prompt.instructions", "House rules", kitchen, { text: "Be brief." });
  const session = await place("Dinner", kitchen, SessionWorkspace.name);
  const value = await phone.watch("oppi.place", kitchen).until(({ items, sessions, places }) => items?.length === 2 && sessions.length === 1 && places.length === 1);
  assert.deepEqual(
    value.items.map(({ title, symbol, type }: Record<string, string>) => [title, symbol, type]),
    [["Basil", "doc", "House plant · on computer"], ["Plan", "doc.text", "Document"]],
  );
  assert.deepEqual([value.title, value.path, value.sessions[0].id, value.sessions[0].workspaceId], ["Kitchen", [], session, kitchen]);
});

it("draws a place as rows: its first things and sessions, and what is inside it", async () => {
  const phone = await pi.phone(ann);
  const farm = await place("Farm");
  const shed = await place("Shed", farm);
  await place("Shelf", shed);
  const empty = await phone.watch("oppi.place.page", farm).until(({ sections }) => sections?.[1]?.id === "projects" && sections[1].rows[0].subtitle);
  assert.deepEqual(empty.sections[0].rows.map(({ kind, text }: Record<string, string>) => [kind, text]), [["text", "None yet. Start one below."]]);
  assert.deepEqual(empty.sections[1].rows, [{ kind: "item", id: shed, title: "Shed", subtitle: "1 project inside", symbol: "folder", place: shed }]);

  const plan = await thing(DOCUMENT, "Plan", farm, { markdown: "# Plan" });
  const chat = await place("Hay", farm, SessionWorkspace.name);
  await place("Newest", farm, SessionWorkspace.name);
  const full = await phone.watch("oppi.place.page", farm).until(({ sections }) => sections?.[1]?.rows.length === 2);
  const [things, sessions] = full.sections;
  assert.deepEqual(things.rows, [{ kind: "item", id: plan, title: "Plan", subtitle: "Document", symbol: "doc.text", place: farm, placeItem: plan }]);
  assert.deepEqual([things.more, sessions.more, sessions.footer], [{ after: 4, title: "All 1" }, { after: 5, title: "Load more" }, undefined]);
  assert.deepEqual(
    sessions.rows.map(({ kind, id, title, mark, place: at }: Record<string, string>) => [kind, title, mark, at === farm, id === chat]),
    [["session", "Newest", undefined, true, false], ["session", "Hay", undefined, true, true]],
  );
  await pi.at(ann, GLOBAL, (held, ctx) => held.archiveWorkspace({ workspace: farm, archived: true }, ctx));
  await phone.watch("oppi.place.page", farm).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("ends a place's page with the way to its settings, which it leaves out itself", async () => {
  const phone = await pi.phone(ann);
  const den = await place("Den");
  const page = phone.watch("oppi.place.page", den);
  const row = (more: string) => ({ kind: "item", id: "settings", title: "Settings", subtitle: `What agents here get${more}`, symbol: "list.bullet", push: `${den}/settings` });
  // Its Session defaults have a row of their own.
  const bare = await page.until(({ sections }) => sections?.at(-2)?.id === "defaults");
  assert.deepEqual(bare.sections.at(-1), { id: "settings", rows: [row("")] });
  const rules = await thing("pi.prompt.instructions", "House rules", den, { text: "Be brief." });
  await thing(DOCUMENT, "Plan", den, { markdown: "# Plan" });
  const { sections } = await page.until(({ sections }) => sections?.[0]?.id === "things" && sections.at(-1).rows[0].subtitle.endsWith("1 set here") && sections.at(-2).id === "defaults");
  assert.deepEqual([sections[0].rows.map(({ title }: { title: string }) => title), sections.at(-1).rows], [["Plan"], [row(" · 1 set here")]]);
  await phone.watch("oppi.place.page", globalIn(await phone.watch("oppi.places", "tree").until(({ places }) => places))).until(({ sections }) => sections?.at(-1)?.id === "settings");
  await phone.watch("oppi.item", rules).until(({ title, show }) => title === "House rules" && show === "elsewhere");
});

it("gives every session of a place in parts, newest first", async () => {
  const phone = await pi.phone(ann);
  const archive = await place("Old work");
  for (let made = 0; made < 260; made += 20)
    await Promise.all(Array.from({ length: 20 }, (_, at) => place(`Chat ${made + at}`, archive, SessionWorkspace.name)));
  const newest = await place("Newest", archive, SessionWorkspace.name);
  const first = await phone.watch("oppi.place.page", archive).until(({ sections }) => sections?.[0]?.rows.length === 50 && sections[0].rows[0].id === newest);
  const rows = [...first.sections[0].rows];
  const parts: string[] = [];
  for (let next = first.sections[0].more.page; next; ) {
    parts.push(next.slice(archive.length));
    const [section] = (await phone.watch("oppi.place.page", next).until(({ sections }) => sections)).sections;
    assert.equal(section.id, "sessions");
    rows.push(...section.rows);
    next = section.more?.page;
  }
  assert.deepEqual(parts, ["/sessions/50", "/sessions/150", "/sessions/250"]);
  assert.equal(new Set(rows.map(({ id }: { id: string }) => id)).size, 261);
  assert.deepEqual(rows.map(({ at }: { at: number }) => at), rows.map(({ at }: { at: number }) => at).toSorted((a: number, b: number) => b - a));
  await phone.watch("oppi.place.page", `${archive}/secrets/0`).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("bounds session pages fetched by oppi.place.page instead of loading every page", async () => {
  const huge = await place("Huge");
  const totalPages = 40;
  const pageSize = 50;
  const allRows = Array.from({ length: totalPages * pageSize }, (_, i) => ({
    row: `sess-${String(i).padStart(4, "0")}`,
    name: `Chat ${i}`,
    parent: huge,
    touchedAt: 1_700_000_000_000 - i * 1000,
    attention: "idle",
    summary: null,
    marks: {},
  }));

  class Stop extends Error {}
  const kinds = { ...pi.kinds, settings: changing(false), webPages: () => false };
  const runPage = async (pageId: string) => {
    const page = placeRows(pageId, kinds);
    if (!page) return { page: undefined, moreCalls: 0 };
    let moreCalls = 0;
    let first: Record<string, unknown> | undefined;
    await pi.as(ann, async (realCtx) => {
      const ctx = new Proxy(realCtx, {
        get(target, prop, receiver) {
          if (prop === "get") {
            return async (kind: unknown, args: Record<string, unknown>) => {
              if (args?.selection === SessionsHere.name && args?.workspace === huge) {
                let loaded = 1;
                const list = {
                  get value() {
                    return { rows: allRows.slice(0, loaded * pageSize), moreAfter: loaded < totalPages };
                  },
                  watch: async () => ({
                    start: () => {},
                    stop: async () => {},
                    closed: new Promise<void>(() => {}),
                  }),
                };
                return {
                  list,
                  more: async () => {
                    moreCalls += 1;
                    if (loaded < totalPages) loaded += 1;
                  },
                };
              }
              return target.get(kind as never, args as never);
            };
          }
          const val = Reflect.get(target, prop, target);
          return typeof val === "function" ? val.bind(target) : val;
        },
      });
      try {
        await page(ctx, (value) => {
          first = value;
          throw new Stop();
        }, 0);
      } catch (error) {
        if (!(error instanceof Stop)) throw error;
      }
    });
    return { page: first, moreCalls };
  };

  // Root page should only fetch 1 page (0 more() calls), not all 40 pages (39 more() calls).
  const root = await runPage(huge);
  assert.equal(root.moreCalls, 0);
  const rootSections = root.page?.sections as { id: string; rows: unknown[]; more?: { page?: string } }[];
  const rootSessions = rootSections.find((s) => s.id === "sessions");
  assert.equal(rootSessions?.rows.length, 50);
  assert.equal(rootSessions?.more?.page, `${huge}/sessions/50`);

  // Second slice (50..150) should only need 3 pages (2 more() calls), not 39.
  const slice1 = await runPage(`${huge}/sessions/50`);
  assert.equal(slice1.moreCalls, 2);
  const s1 = (slice1.page?.sections as { rows: unknown[]; more?: { page?: string } }[])[0]!;
  assert.equal(s1.rows.length, 100);
  assert.equal(s1.more?.page, `${huge}/sessions/150`);

  // Things slice should not fetch any session pages.
  const things = await runPage(`${huge}/things/0`);
  assert.equal(things.moreCalls, 0);

  // Huge offset past the cap should be rejected without paging.
  assert.equal(placeRows(`${huge}/sessions/50000`, kinds), undefined);
});

it("reports status 'error' on failed sessions so older phone builds render them as errors", async () => {
  const farm = await place("ErrorFarm");
  const places = new Map([[farm, { id: farm, title: "ErrorFarm", path: [], here: true }]]);
  const failedRow = {
    row: "s-failed",
    name: "Broken run",
    parent: farm,
    touchedAt: 1_700_000_000_000,
    attention: "failed",
    summary: { run: "failed", reason: "no_model" },
    marks: {},
  } as never;
  const readyRow = {
    row: "s-ready",
    name: "Idle run",
    parent: farm,
    touchedAt: 1_700_000_000_000,
    attention: "idle",
    summary: { run: "idle", answeredAt: 1_700_000_000_000 },
    marks: {},
  } as never;
  const busyRow = {
    row: "s-busy",
    name: "Running",
    parent: farm,
    touchedAt: 1_700_000_000_000,
    attention: "failed",
    summary: { run: "busy" },
    marks: {},
  } as never;

  await pi.as(ann, async (ctx) => {
    const failedView = sessionView(failedRow, places, new Set(), ctx);
    assert.equal(failedView.status, "error");
    assert.equal(failedView.mark, "failed");
    assert.equal(failedView.reason, "Its model isn't available");

    const readyView = sessionView(readyRow, places, new Set(), ctx);
    assert.equal(readyView.status, "ready");

    const busyView = sessionView(busyRow, places, new Set(), ctx);
    assert.equal(busyView.status, "busy");
  });
});

it("lists the sessions past Roam's first page of them", async () => {
  const phone = await pi.phone(ann, { webPages: changing(true) });
  const loft = await place("Loft");
  await thing("acme.plants.house-plant", "Fern", loft);
  await Promise.all(Array.from({ length: 53 }, (_, at) => place(`Chat ${at}`, loft, SessionWorkspace.name)));
  const value = await phone.watch("oppi.place", loft).until(({ sessions }) => sessions.length === 53);
  assert.deepEqual([value.olderSessions, value.items[0].type], [undefined, "House plant"]);
  await place("One more", loft, SessionWorkspace.name);
  await phone.watch("oppi.place", loft).until(({ sessions }) => sessions.length === 54);
});

it("takes Roam's documents, boards and widgets for content, and every other kind of its own for a setting", () => {
  const content = [...pi.kinds.kinds.value.values()].filter(({ value }) => !isSetting(value)).map(({ value }) => value.name);
  assert.deepEqual(
    content.filter((name) => name.startsWith("pi.")).sort(),
    // An agent lives in its session, never in a place.
    ["pi.canvas.board", "pi.html-widgets.widget", DOCUMENT, "pi.sessions.agent"],
  );
});

it("leaves out another plugin's displays that are none, and says whose", () => {
  const good = { kind: "a.b.c", file: { extension: "md", from: "text" } };
  const file = (extension: string) => [{ kind: "d.e.f", file: { extension, from: "text" } }];
  const throwing = Object.defineProperty([], 0, { enumerable: true, get: () => assert.fail("never read") });
  const wrong = [[{ kind: "d.e.f", file: "md" }], undefined, "x", file("/../a.html"), file("tar.gz"), file("MD"), file("a".repeat(17)), throwing];
  const table = [[good], ...wrong].map((value, at) => ({ plugin: `p${at}`, version: 1, value: value as never }));
  const reported: string[] = [];
  const displays = composeDisplays(table, { report: ({ plugins }) => void reported.push(...plugins) });
  assert.deepEqual([[...displays.keys()], reported], [["a.b.c"], wrong.map((_, at) => `p${at + 1}`)]);
});

it("shows a person only the places and items their role gives", async () => {
  const office = await place("Office");
  const room = await place("Meeting room", office);
  await place("Boss's room", office);
  const minutes = await thing(DOCUMENT, "Minutes", room, { markdown: "Hello" });
  const secret = await thing(DOCUMENT, "Salaries", office, { markdown: "Secret" });
  const bob = await person(pi.server, { name: "Bob", in: [room as never], role: "viewer" }, context);
  const phone = await pi.phone(bob);
  await phone.watch("oppi.places", "tree").until((value) => value.places && drawn(value).join() === "Global,Office,  Meeting room");
  const way = await phone.watch("oppi.place", office).until(({ title }) => title === "Office");
  assert.deepEqual([way.items, way.sessions, way.places], [[], [], [room]]);
  await phone.watch("oppi.place", room).until(({ items }) => items?.[0]?.id === minutes);
  await phone.watch("oppi.item", minutes).until(({ show }) => show === "file");
  await phone.watch("oppi.item", secret).until((_value, frame) => frame.type === "ended");
  assert.equal(await pi.as(bob, (ctx) => itemContent(secret, pi.kinds, ctx)), undefined);
});

it("ends what a person has open when they lose their last role", async () => {
  const club = await place("Club");
  const tom = await person(pi.server, { name: "Tom", in: [club as never], role: "viewer" }, context);
  const phone = await pi.phone(tom);
  const pages = [phone.watch("oppi.place", club), phone.watch("oppi.places", "tree")];
  await pages[0]?.until(({ title }) => title === "Club");
  await pages[1]?.until(({ places }) => places?.length === 2);
  await pi.at(ann, club, (held, ctx) => held.unsetRole({ party: { kind: "person", person: tom.person } }, ctx));
  for (const page of pages) await page.until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  assert.ok(phone.frames.every(({ type }) => type !== "failed"));
});

it("does to a session what a phone asks, and never to a place given in its stead", async () => {
  const barn = await place("Barn");
  const chat = await place("Hay", barn, SessionWorkspace.name);
  await pi.as(ann, async (ctx) => {
    const asked = [archive(ctx, barn), rename(ctx, barn, "x"), sessionNow(ctx, barn), openSession(ctx, barn), createUpload(barn, { name: "a" }, ctx)];
    for (const each of await Promise.allSettled(asked)) assert.match(String(each.status === "rejected" && each.reason), /no session/);
    assert.equal((await sessionNow(ctx, chat)).workspaceName, "Barn");
    // Roam archives no session it is still making.
    await openSession(ctx, chat);
    await rename(ctx, chat, "Straw");
    await archive(ctx, chat);
    assert.equal((await sessionNow(ctx, chat)).name, "Straw · Archived");
  });
  await (await pi.phone(ann)).watch("oppi.place", barn).until(({ title, sessions }) => title === "Barn" && sessions.length === 0);
});

it("shows an item a step down when its plugin never answers", async () => {
  const kind = "acme.plants.house-plant";
  const moss = await thing(kind, "Moss", await place("Shade"));
  const displays = [{ kind, file: { extension: "txt", from: "grow" } }];
  const shown = (await pi.phone(ann, { displays })).watch("oppi.item", moss).until(({ show }) => show === "elsewhere");
  const stand = { ...pi.kinds, displays: { ...pi.kinds.displays, value: new Map([[kind, { value: displays[0]!, plugin: "test" }]]) } };
  await assert.rejects(pi.as(ann, (ctx) => itemContent(moss, stand, ctx)), /in time/);
  await shown;
});

it("moves an open item when web pages are turned off or on", async () => {
  const pages = changing(true);
  const cress = await thing("acme.plants.house-plant", "Cress", await place("Sill"));
  const item = (await pi.phone(ann, { webPages: pages })).watch("oppi.item", cress);
  await item.until(({ show }) => show === "dressed");
  pages.set(false);
  const off = await item.until(({ show }) => show === "elsewhere");
  assert.equal(off.message, "Open it in Pi Roam on your computer.");
  pages.set(true);
  await item.until(({ show }) => show === "dressed");
});

it("counts what waits on a person at its own place", async () => {
  const shop = await place("Shop");
  const till = await place("Till", shop);
  const eve = await person(pi.server, { name: "Eve", in: [till as never], role: "participant" }, context);
  const tree = (await pi.phone(ann)).watch("oppi.places", "tree");
  const waiting = (count: number | undefined) =>
    tree.until(({ places = [] }) => {
      const at = (id: string) => places.find((each: { id: string }) => each.id === id);
      return at(till) && at(till).waiting === count && at(shop).waiting === undefined;
    });
  await waiting(undefined);
  await pi.at(eve, till, (held, ctx) => held.raise({ type: Question.name, input: { question: "Open today?" }, why: "A holiday" }, ctx));
  await waiting(1);
});

it("shows an item at the highest step its kind and the app have", async () => {
  const phone = await pi.phone(ann, { webPages: changing(true) });
  const lab = await place("Lab");
  const recipe = await thing("acme.recipes.recipe", "Bread / rye", lab, { text: "# Bread\n" });
  const plant = await thing("acme.plants.house-plant", "Fern", lab);
  const file = await phone.watch("oppi.item", recipe).until(({ show }) => show === "file");
  assert.deepEqual([file.title, file.name, file.bytes], ["Bread / rye", "Bread - rye.md", 8]);
  const dressed = await phone.watch("oppi.item", plant).until(({ show }) => show === "dressed");
  assert.deepEqual(dressed, { title: "Fern", show: "dressed", path: `/at/w/${lab}/t/${plant}?app=oppi.mobile.thing` });
  await phone.watch("oppi.item", recipe, ["dressed"]).until(({ show }) => show === "dressed");
  const elsewhere = async (from: typeof phone, draws: string[]) => (await from.watch("oppi.item", plant, draws).until(({ show }) => show === "elsewhere")).message;
  // An app from before the page in its own look can't sign for one.
  assert.equal(await elsewhere(phone, ["file", "page", "web"]), "Update Oppi to open it here.");
  assert.equal(await elsewhere(phone, ["file"]), "Open it in Pi Roam on your computer.");
  const plain = await pi.phone(ann);
  for (const draws of [["dressed"], ["file", "page", "web"]]) assert.equal(await elsewhere(plain, draws), "Open it in Pi Roam on your computer.");
});

it("shows an item as native rows, or a step down when one of them isn't there", async () => {
  const kind = "acme.plants.house-plant";
  const cactus = await thing(kind, "Cactus", await place("Windowsill"));
  const rows = await pi.phone(ann, { displays: [{ kind, rows: [{ label: "Leaves", from: "leaves" }] }] });
  const { page } = await rows.watch("oppi.item", cactus).until(({ show }) => show === "page");
  assert.deepEqual(page, { title: "Cactus", sections: [{ id: "values", rows: [{ kind: "value", id: "0", label: "Leaves", value: "7" }] }] });
  await rows.watch("oppi.item", cactus, ["file"]).until(({ show }) => show === "elsewhere");
  const gone = await pi.phone(ann, { displays: [{ kind, rows: [{ label: "Leaves", from: "leaves" }, { label: "Height", from: "height" }] }] });
  await gone.watch("oppi.item", cactus).until(({ show }) => show === "elsewhere");
});

it("tells an item's rename and end, and answers nothing but its own content", async () => {
  const phone = await pi.phone(ann);
  const attic = await place("Attic");
  const list = await thing(DOCUMENT, "List", attic, { markdown: "one" });
  const item = phone.watch("oppi.item", list);
  await item.until(({ name }) => name === "List.md");
  const answer = await pi.as(ann, async (ctx) => {
    const found = await itemContent(list, pi.kinds, ctx);
    return found?.kind === "bytes" && { mime: found.mime, text: Buffer.from(await found.read(0, 100, ctx)).toString(), headers: found.headers };
  });
  assert.deepEqual(answer, { mime: "text/plain; charset=utf-8", text: "one", headers: { "Cache-Control": "no-store" } });
  const plant = await thing("acme.plants.house-plant", "Ivy", attic);
  for (const id of [plant, `${list},${plant}`, "../../etc/passwd", "", "0".repeat(65)])
    assert.equal(await pi.as(ann, (ctx) => itemContent(id, pi.kinds, ctx)), undefined, id);
  await pi.at(ann, attic, (held, ctx) => held.renameThing({ thing: list, name: "Old list" }, ctx));
  await item.until(({ name }) => name === "Old list.md");
  await pi.at(ann, attic, (held, ctx) => held.removeThing({ thing: list }, ctx));
  await item.until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("refuses what it doesn't serve, and survives what isn't a frame", async () => {
  const phone = await pi.phone(ann);
  for (const words of ["", "null", "{", "[]", '{"type":7}', '{"type":"watch"}']) phone.raw(words);
  phone.say({ type: "act", watch: "w", call: "c1", action: "x" });
  phone.say({ type: "watch", watch: "v", entry: "oppi.places", scope: "server", page: "tree", v: 2 });
  await phone.watch("oppi.other", "x").until((_value, frame) => frame.reason === "gone");
  assert.deepEqual(phone.frames.slice(0, 3), [
    { type: "ended", watch: "undefined", reason: "unsupported" },
    { type: "result", call: "c1", ok: false, message: "This page is read-only." },
    { type: "ended", watch: "v", reason: "unsupported" },
  ]);
});

for (const [what, change, then] of [
  ["with a mapping for old holders", (code: string) => code, "file"],
  ["without one", (code: string) => code.replace(/^ +accepts:.*\n/m, ""), "file"],
  ["and no display that fits it", (code: string) => code.replace("text.body", "text"), "elsewhere"],
] as const)
  it(`keeps an item, the tree and its place while its plugin changes its contract ${what}`, async () => {
    const root = join(pi.dir, "recipes");
    const put = async (file: string, edit: (code: string) => string = (code) => code) => {
      writeFileSync(join(root, "server.ts"), edit(readFileSync(join(import.meta.dirname, "plugins/recipes", file), "utf8")));
      await pi.server.apply(context);
    };
    const phone = await pi.phone(ann);
    const cafe = await place("Café");
    const soup = await thing("acme.recipes.recipe", "Soup", cafe, { text: "# Soup\n" });
    const pages = [phone.watch("oppi.item", soup), phone.watch("oppi.place", cafe), phone.watch("oppi.places", "tree")] as const;
    const first = await pages[0].until(({ show }) => show === "file");
    await pages[1].until(({ items }) => items?.length === 1);
    await pages[2].until(({ places }) => places);
    await put("server-v2.ts", change);
    const next = await pages[0].until(({ show, rev }) => show === then && rev !== first.rev);
    if (then === "file") assert.equal(next.bytes, Buffer.byteLength("# Soup\n\nServes 4.\n"));
    // Nothing on the way was an end, a failure or a lower step it came back from.
    const shown = pages[0].frames().map(({ type, value }) => (value as { show?: string } | undefined)?.show ?? type);
    assert.deepEqual(shown, ["file", then]);
    for (const page of pages.slice(1)) assert.ok(page.frames().every(({ type }) => type === "value"));
    await put("server.ts");
    await pages[0].until(({ rev }) => rev === first.rev);
  });

type Listed = { readonly id: string; readonly name: string; readonly hostMount?: string; readonly updatedAt: number };
/** What the app has of a workspace after reading the list: its own row, unless the list's is newer (`WorkspaceCatalogMerge`). */
const taken = async (id: string, stored: Listed | undefined): Promise<Listed> => {
  const { workspaces } = (await pi.as(ann, (ctx) => workspacesNow(ctx as Ctx, pi.server.home))) as { workspaces: Listed[] };
  const listed = workspaces.find((each) => each.id === id)!;
  return stored && stored.updatedAt >= listed.updatedAt ? stored : listed;
};

it("gives the app a renamed place's new name, which keeps the row it has unless another is newer", async () => {
  mkdirSync(join(pi.server.home, "code", "bakery"), { recursive: true });
  const { workspace: id } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Bakery", input: { folder: join(pi.server.home, "code", "bakery") } }, ctx));
  const now = Date.now();
  const made = { id, name: "Bakery", hostMount: "~/code/bakery", updatedAt: now };
  const first = await taken(id, made);
  assert.deepEqual([first.name, first.hostMount], ["Bakery", "~/code/bakery"]);
  // Nothing changed: the row isn't new at each request.
  assert.equal((await taken(id, undefined)).updatedAt, (await taken(id, undefined)).updatedAt);
  const rename = (name: string) => pi.at(ann, id, (held, ctx) => held.setName({ name }, ctx));
  await rename("Bread shop");
  const renamed = await taken(id, first);
  assert.deepEqual([renamed.name, renamed.hostMount], ["Bread shop", "~/code/bakery"]);
  await rename("Bakery");
  assert.equal((await taken(id, renamed)).name, "Bakery");
  // Its folder is changed on the computer.
  await pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: id as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)!;
    const defaults = withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace: id as never, thing }), "edit")!;
    const { location } = await until(defaults.defaults, () => true, ctx);
    assert.equal(location?.kind, "folder");
    if (location?.kind === "folder") await defaults.setFields({ location: { kind: "folder", location: { ...location.location, folder: join(pi.server.home, "code") as never } } }, ctx);
  });
  // A Pi with more projects than one request reads again: a few requests later it is there.
  let moved = renamed;
  for (let reads = 0; reads < 10 && moved.hostMount !== "~/code"; reads += 1) moved = await taken(id, moved);
  assert.equal(moved.hostMount, "~/code");
  // A name an app has kept since before this, by the time the place was made.
  assert.equal((await taken(id, { id, name: "Old name", updatedAt: madeAt(id) })).name, "Bakery");
});
