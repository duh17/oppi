import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { ArchivedList, BACKGROUND_CONTEXT as context, type Ctx } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { archiveScreen } from "../phone/archive.ts";
import type { Page } from "../phone/follow.ts";
import { placesNow, sessionNow, treePage } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// The Archive, and a project's name, on a real Pi Roam with a second, switched-off computer.

const PAGE = "oppi.place.page";
let pi: Roam;
let ann: PagePerson;
let global: string;
before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  const input = { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } };
  await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input }, ctx));
  [global = ""] = (await pi.as(ann, placesNow)).keys();
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const project = async (name: string, inside = GLOBAL) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: pi.server.home } }, ctx))).workspace;
const chat = async (name: string, inside: string) => {
  const { workspace } = await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: {} }, ctx));
  // Roam archives no session it is still making.
  await pi.as(ann, (ctx) => openSession(ctx, workspace));
  return workspace;
};
const putAway = (workspace: string, inside: string, archived = true) => pi.at(ann, inside, (held, ctx) => held.archiveWorkspace({ workspace, archived }, ctx));

type Row = { id: string; title: string; subtitle?: string; push?: string; at?: number; action?: { id: string } };
type Shown = { title?: string; note?: string; bar?: { push: string }[]; state?: { title: string; message?: string }; sections?: { id: string; footer?: string; rows: Row[]; more?: { page: string } }[] };
const rowOf = ({ sections }: Shown, id: string) => sections?.flatMap(({ rows }) => rows).find((row) => row.id === id);
const titles = ({ sections }: Shown) => sections?.[0]?.rows.map(({ title }) => title).join();

it("lists what is archived below a place, and restores it from there", async () => {
  const phone = await pi.phone(ann);
  const farm = await project("Farm");
  const shed = await project("Shed", farm);
  const [hay, rake] = [await chat("Hay", farm), await chat("Rake", shed)];
  const place = phone.watch(PAGE, farm);
  assert.equal(rowOf(await place.until(({ title }: Shown) => title === "Farm"), "archive"), undefined);

  await putAway(hay, farm);
  await putAway(rake, shed);
  const { push } = rowOf(await place.until((value: Shown) => rowOf(value, "archive")?.subtitle === "2 archived"), "archive")!;
  const page = phone.watch(PAGE, push!);
  const shown: Shown = await page.until((value: Shown) => titles(value) === "Rake,Hay");
  assert.match(shown.note ?? "", /opens to read/);
  assert.deepEqual(shown.sections![0]!.rows.map(({ subtitle, action }) => [subtitle, action?.id]), [["Chat in Shed", "restore"], ["Chat in Farm", "restore"]]);
  assert.deepEqual(shown.sections![0]!.rows.map((row) => (row as { home?: object }).home), [{ session: rake, workspace: shed }, { session: hay, workspace: farm }]);
  // Its owner opens an archived chat to read, by its row's link.
  assert.equal((shown.sections![0]!.rows[1] as { link?: string }).link, `oppi://session/${hay}?server=${pi.fingerprint()}`);
  assert.equal((await pi.as(ann, (ctx) => sessionNow(ctx, hay))).name, "Hay · Archived");

  assert.equal((await page.act("restore", hay)).ok, true);
  await page.until((value: Shown) => titles(value) === "Rake");
  await place.until((value: Shown) => rowOf(value, hay) && rowOf(value, "archive")?.subtitle === "1 archived");
  assert.equal((await pi.as(ann, (ctx) => sessionNow(ctx, hay))).name, "Hay");
  const again = await page.act("restore", hay);
  assert.deepEqual([again.ok, again.message], [false, "This is not in the Archive any more."]);
  assert.equal((await page.act("restore", farm)).ok, false);

  // A project comes back whole, with what was archived in it before left there.
  await putAway(shed, farm);
  await page.until((value: Shown) => titles(value) === "Shed" && value.sections?.[0]?.rows[0]?.subtitle === "Project in Farm");
  await page.act("restore", shed);
  await page.until((value: Shown) => titles(value) === "Rake");
  await page.act("restore", rake);
  await page.until(({ state }: Shown) => state?.title === "Nothing archived.");
  await place.until((value: Shown) => value.sections && !rowOf(value, "archive"));
});

it("renames a project and archives it, and Global neither", async () => {
  const phone = await pi.phone(ann);
  const den = await project("Den");
  const { title, push } = rowOf(await phone.watch(PAGE, den).until((value: Shown) => rowOf(value, "manage")), "manage")!;
  assert.equal(title, "Rename or archive");
  const page = phone.watch(PAGE, push!);
  await page.until(({ title: now }: Shown) => now === "Den");
  assert.deepEqual([(await page.act("rename", undefined, { name: "  " })).message, (await page.act("remove")).ok], ["A project needs a name.", false]);
  assert.deepEqual((await page.act("rename", undefined, { name: " Study " })).nav, { kind: "pop" });
  await page.until(({ title: now }: Shown) => now === "Study");
  assert.deepEqual((await page.act("archive", "archive")).nav, { kind: "pop" });
  await page.until((_value: Shown, frame) => frame.type === "ended" && frame.reason === "gone");
  const archive = phone.watch(PAGE, `${global}/archive`);
  await archive.until((value: Shown) => rowOf(value, den)?.subtitle === "Project in Global");
  await archive.act("restore", den);

  const top = await phone.watch(PAGE, global).until(({ title: now }: Shown) => now === "Global");
  assert.equal(rowOf(top, "manage"), undefined);
  await phone.watch(PAGE, `${global}/manage`).until((_value: Shown, frame) => frame.reason === "gone");
});

it("lets a person without the right see and change nothing more than Roam does", async () => {
  const [office, vault] = [await project("Office"), await project("Vault")];
  const [memo, secret] = [await chat("Memo", office), await chat("Secret", vault)];
  await putAway(memo, office);
  await putAway(secret, vault);
  const bob = await person(pi.server, { name: "Bob", in: [office as never], role: "viewer" }, context);
  const phone = await pi.phone(bob);
  const place = await phone.watch(PAGE, office).until((value: Shown) => rowOf(value, "archive"));
  assert.equal(rowOf(place, "manage"), undefined);
  const page = phone.watch(PAGE, `${office}/archive`);
  const shown: Shown = await page.until((value: Shown) => titles(value) === "Memo");
  assert.equal(rowOf(shown, memo)?.action, undefined);
  assert.match(shown.sections?.[0]?.footer ?? "", /Your role/);
  // A tap no page offered.
  assert.deepEqual([await page.act("restore", memo), await page.act("restore", secret)].map(({ ok, message }) => [ok, message]), [
    [false, "Your role here doesn't let you restore it."],
    [false, "This is not in the Archive any more."],
  ]);
  for (const name of [`${office}/manage`, `${vault}/manage`, `${vault}/archive`]) await phone.watch(PAGE, name).until((_value: Shown, frame) => frame.reason === "gone");
  // From the way up to a place he is in, only what he would see restored.
  const above: Shown = await phone.watch(PAGE, `${global}/archive`).until((value: Shown) => value.sections);
  assert.equal(rowOf(above, secret), undefined);
  const mine = await pi.phone(ann);
  await mine.watch(PAGE, `${vault}/archive`).until((value: Shown) => titles(value) === "Secret");
});

it("gives a long Archive in parts, each with its buttons", async () => {
  const phone = await pi.phone(ann);
  const old = await project("Old work");
  const chats = await Promise.all(Array.from({ length: 60 }, (_, at) => chat(`Chat ${at}`, old)));
  await Promise.all(chats.map((each) => putAway(each, old)));
  await phone.watch(PAGE, old).until((value: Shown) => rowOf(value, "archive")?.subtitle === "60 archived");
  const first: Shown = await phone.watch(PAGE, `${old}/archive`).until((value: Shown) => value.sections?.[0]?.rows.length === 50);
  const next = first.sections![0]!.more!.page;
  const rest = phone.watch(PAGE, next);
  const last: Shown = await rest.until((value: Shown) => value.sections?.[0]?.rows.length === 10);
  assert.equal(last.sections![0]!.more, undefined);
  assert.equal(new Set([...first.sections![0]!.rows, ...last.sections![0]!.rows].map(({ id }) => id)).size, 60);
  const [oldest] = last.sections![0]!.rows.slice(-1);
  assert.equal((await rest.act("restore", oldest!.id)).ok, true);
  await rest.until((value: Shown) => value.sections?.[0]?.rows.length === 9);
  for (const name of [`${old}/archive/x`, `${old}/archive/-1`, `${old}/archive/0/a/b`, `${old}/archive/find/a`, `${old}/manage/0`]) await phone.watch(PAGE, name).until((_value: Shown, frame) => frame.reason === "gone");
});

it("finds what is archived by its name, however much there is, and restores it from there", async () => {
  const phone = await pi.phone(ann);
  const [barn, cellar] = [await project("Barn"), await project("Café Süd")];
  const oldest = await chat("Regenrinne für das Café", barn);
  const garden = await chat("我的花园计划", barn);
  await putAway(cellar, GLOBAL);
  await putAway(oldest, barn);
  await putAway(garden, barn);
  const seeds = await Promise.all(Array.from({ length: 55 }, (_, at) => chat(`Seeds ${at}`, barn)));
  await Promise.all(seeds.map((each) => putAway(each, barn)));

  const archive: Shown = await phone.watch(PAGE, `${global}/archive`).until((value: Shown) => value.sections?.[0]?.rows.length === 50);
  const form = phone.watch(PAGE, archive.bar![0]!.push);
  await form.until((value: Shown) => rowOf(value, "name"));
  const find = async (name: string) => {
    const { nav, message } = (await form.act("find", undefined, { name })) as { nav?: { kind: string; page: string }; message?: string };
    if (!nav) return { message };
    assert.equal(nav.kind, "push");
    return { page: phone.watch(PAGE, nav.page) };
  };
  // Behind the newest 50, without accents and capitals, words in any order, projects too.
  const { page } = await find("cafe");
  const both: Shown = await page!.until((value: Shown) => value.sections);
  assert.deepEqual([both.title, both.note, both.sections![0]!.rows.map(({ title }) => title).sort()], ["“cafe”", "2 found in the Archive.", ["Café Süd", "Regenrinne für das Café"]]);
  for (const name of ["CAFÉ regen", "花园"]) assert.equal(((await (await find(name)).page!.until((value: Shown) => value.sections)) as Shown).sections![0]!.rows.length, 1);
  // Its own words go through a page's name whole.
  const none: Shown = await (await find(" a/b “c” % ")).page!.until((value: Shown) => value.state);
  assert.deepEqual([none.title, none.state?.message], ["“a/b “c” %”", "Nothing in the Archive is called “a/b “c” %”."]);
  assert.equal((await find(" - ")).message, "Write a word or a number to look for.");
  assert.equal((await find("a".repeat(201))).message, "Write at most 200 characters.");

  // A long answer comes in parts of its own.
  const first: Shown = await (await find("seeds")).page!.until((value: Shown) => value.sections?.[0]?.rows.length === 50);
  const last: Shown = await phone.watch(PAGE, first.sections![0]!.more!.page).until((value: Shown) => value.sections?.[0]?.rows.length === 5);
  assert.deepEqual([first.note, last.sections![0]!.more], ["55 found in the Archive.", undefined]);
  assert.ok(last.sections![0]!.rows.every(({ title }) => title.startsWith("Seeds")));

  assert.equal((await page!.act("restore", oldest)).ok, true);
  await page!.until((value: Shown) => titles(value) === "Café Süd");
  assert.equal((await pi.as(ann, (ctx) => sessionNow(ctx, oldest))).name, "Regenrinne für das Café");
});

/** What `page` first tells Ann while Roam's archived list is `rows`, given by the fifty as Roam does. */
async function withArchived(rows: readonly object[], page: Page | undefined): Promise<any> {
  class Told extends Error {}
  let first: unknown;
  await pi.as(ann, async (real) => {
    let loaded = 50;
    const list = {
      get value() {
        return { rows: rows.slice(0, loaded), moreAfter: loaded < rows.length };
      },
      watch: async () => ({ start: () => {}, stop: async () => {}, closed: new Promise(() => {}) }),
    };
    const ctx = new Proxy(real, {
      get(target, name) {
        if (name === "get") return async (type: { name?: string }, ...rest: never[]) => (type.name === ArchivedList.name ? { list, more: async () => void (loaded += 50) } : (target.get as (...args: unknown[]) => unknown)(type, ...rest));
        const value = Reflect.get(target, name, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const tell = (value: unknown) => {
      first = value;
      throw new Told();
    };
    await page?.(ctx as Ctx, tell, 0).catch((error: unknown) => {
      if (!(error instanceof Told)) throw error;
    });
  });
  return first;
}

it("shows an archived project in the tree, and goes on to the Archive's end, however many chats came since", async () => {
  const field = await project("Field");
  const row = (workspace: string, kind: string, name: string, archivedAt: number) => ({ workspace, kind, name, parent: field, archivedAt });
  const rows = [...Array.from({ length: 1_549 }, (_, at) => row(`chat-${at}`, SessionWorkspace.name, `Row ${at}`, 9_000 - at)), row("mill", Project.name, "Old mill", 1)];
  const { places } = await withArchived(rows, treePage(pi.kinds, []));
  assert.deepEqual(places.filter(({ archived }: { archived?: true }) => archived), [{ id: "mill", parent: field, title: "Old mill", archived: true }]);
  const end: Shown = await withArchived(rows, archiveScreen(`${field}/archive/1500`));
  assert.deepEqual([end.sections![0]!.rows.length, end.sections![0]!.rows.at(-1)!.title, end.sections![0]!.more], [50, "Old mill", undefined]);
  const found: Shown = await withArchived(rows, archiveScreen(`${field}/archive/0/${Buffer.from("MILL old").toString("base64url")}`));
  assert.deepEqual(found.sections![0]!.rows.map(({ id }) => id), ["mill"]);
});

it("shows a person no archived project they aren't let in on", async () => {
  const [lodge, attic] = [await project("Lodge"), await project("Attic room")];
  await putAway(attic, GLOBAL);
  const eve = await person(pi.server, { name: "Eve", in: [lodge as never], role: "viewer" }, context);
  type Tree = { places?: { id: string; title: string }[] };
  await (await pi.phone(ann)).watch("oppi.places", "tree").until(({ places }: Tree) => places?.some(({ id }) => id === attic));
  const other = await pi.phone(eve);
  const theirs: Tree = await other.watch("oppi.places", "tree").until(({ places }: Tree) => places);
  assert.deepEqual(theirs.places!.map(({ title }) => title), ["Global", "Lodge"]);
  const form = other.watch(PAGE, `${global}/archive/find`);
  await form.until((value: Shown) => value.sections);
  const { nav } = (await form.act("find", undefined, { name: "attic" })) as { nav: { page: string } };
  assert.equal(((await other.watch(PAGE, nav.page).until((value: Shown) => value.state)) as Shown).state?.title, "Nothing found.");
});
