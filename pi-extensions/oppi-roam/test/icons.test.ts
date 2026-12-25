import assert from "node:assert/strict";
import { appendFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { deflateSync } from "node:zlib";
import { BACKGROUND_CONTEXT as context, type Ctx, isChordError, type PiRoamPrincipal, type SessionId, until, withAbortSignal, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { type IconRow, type PlainIcon, ProjectIcons } from "../icons/contract.ts";
import { redrawn } from "../icons/pictures.ts";
import { IconStore } from "../icons/store.ts";
import { refused } from "../phone/follow.ts";
import { chooseIcon } from "../phone/icons.ts";
import { chunk, png } from "./png.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
before(async () => {
  pi = await roam();
  await pi.ranBefore();
  ann = await owner(pi.server, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const place = async (name: string, inside = GLOBAL, input: object = {}, kind: string = Project.name) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input: kind === Project.name ? { folder: pi.server.home, ...input } : {} }, ctx))).workspace as WorkspaceId;
const icons = <T>(who: PiRoamPrincipal, work: (held: any, ctx: Ctx) => Promise<T>) => pi.as(who, async (ctx) => work(await ctx.get(ProjectIcons, {}), ctx as Ctx));
const choose = (who: PiRoamPrincipal, project: string, icon: PlainIcon) => icons(who, (held, ctx) => held.choose({ project, icon }, ctx));
const picture = (who: PiRoamPrincipal, project: string, bytes: Uint8Array): Promise<string> => icons(who, (held, ctx) => held.choosePicture({ project, picture: bytes }, ctx));
/** `who`'s own list once `is` holds for it. */
const rows = (who: PiRoamPrincipal, is: (rows: readonly IconRow[]) => boolean = () => true): Promise<readonly IconRow[]> =>
  icons(who, async (held, ctx) => (await until(held.projects as never, (now: readonly IconRow[] | null) => now !== null && is(now), ctx)) as unknown as readonly IconRow[]);
const iconOf = async (who: PiRoamPrincipal, project: string) => (await rows(who, (all) => all.some((row) => row.project === project))).find((row) => row.project === project);
const kept = () => pi.server.host.root(async (ctx) => (await ctx.get(IconStore, {})).chosen.value.map(({ project }) => project as string), context);
const refusedWith = (key?: string) => (error: unknown) => isChordError(error) && (key === undefined || (error.details as { message?: { key?: string } } | undefined)?.message?.key === key);
const eventually = async (is: () => Promise<boolean>) => {
  for (const end = Date.now() + 10_000; !(await is()); await new Promise((resolve) => setTimeout(resolve, 20))) assert.ok(Date.now() < end, "never came");
};

const SEED = { kind: "emoji", value: "🌱" } as const;

it("goes with its project through a rename, a move, an archive and a restore", async () => {
  const [orchard, shop] = [await place("Orchard"), await place("Shop")];
  const beds = await place("Beds", orchard);
  await choose(ann, beds, SEED);
  await pi.at(ann, beds, (held, ctx) => held.setName({ name: "Raised beds" }, ctx));
  await pi.at(ann, orchard, (held, ctx) => held.moveWorkspace({ workspace: beds, to: shop }, ctx));
  assert.deepEqual(await iconOf(ann, beds), { project: beds, icon: SEED, edit: true });
  await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: beds, archived: true }, ctx));
  await rows(ann, (all) => !all.some((row) => row.project === beds));
  await assert.rejects(choose(ann, beds, null), refusedWith());
  await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: beds, archived: false }, ctx));
  assert.deepEqual((await iconOf(ann, beds))?.icon, SEED);
  // Back to the folder.
  await choose(ann, beds, null);
  assert.equal((await iconOf(ann, beds))?.icon, null);
  assert.ok(!(await kept()).includes(beds));
});

it("is forgotten with its project, and with one inside a removed project", async () => {
  const farm = await place("Farm");
  const field = await place("Field", farm);
  await choose(ann, farm, SEED);
  const of = await picture(ann, field, png(4, 4));
  await pi.at(ann, GLOBAL, (held, ctx) => (held as any).removeWorkspace({ workspace: farm }, ctx));
  await eventually(async () => !(await kept()).some((project) => project === farm || project === field));
  await pi.server.host.root(async (ctx) => assert.equal(await (await ctx.get(IconStore, {})).png({ project: field, picture: of }, ctx), null), context);
});

it("is changed by whoever may rename the project in Roam, and by nobody else", async () => {
  const yard = await place("Yard");
  const session = await place("Weeding", yard, {}, SessionWorkspace.name);
  const [eve, vic, kim, sam] = await Promise.all([
    person(pi.server, { name: "Eve", in: [yard], role: "editor" }, context),
    person(pi.server, { name: "Vic", in: [yard], role: "viewer" }, context),
    person(pi.server, { name: "Kim", in: [], role: "viewer" }, context),
    person(pi.server, { name: "Sam", in: [session], role: "admin" }, context),
  ]);
  await choose(eve, yard, SEED);
  assert.deepEqual(await iconOf(eve, yard), { project: yard, icon: SEED, edit: true });
  // A Viewer sees it and can't change it; who has no place there learns nothing.
  assert.deepEqual(await iconOf(vic, yard), { project: yard, icon: SEED, edit: false });
  for (const who of [vic, kim, sam]) {
    await assert.rejects(choose(who, yard, null), refusedWith());
    await assert.rejects(picture(who, yard, png(4, 4)), refusedWith());
  }
  for (const who of [kim, sam]) assert.ok(!(await rows(who)).some((row) => row.project === yard));
  // Not a session, which its Admin may rename; not Global.
  await assert.rejects(choose(sam, session, SEED), refusedWith("iconGone"));
  await assert.rejects(choose(ann, GLOBAL, SEED), refusedWith("iconGone"));
  // An agent, whatever its role there.
  await assert.rejects(rows({ kind: "worker", session: session as unknown as SessionId }), refusedWith());
  assert.deepEqual((await iconOf(ann, yard))?.icon, SEED);
});

it("tells a phone why it may not change an icon, and nothing of a project it doesn't see", async () => {
  const [lawn, vault] = [await place("Lawn"), await place("Vault", GLOBAL, { private: true })];
  const vic = await person(pi.server, { name: "Vio", in: [lawn], role: "viewer" }, context);
  await choose(ann, lawn, SEED);
  const from = (project: string, method: string, body: object = {}) =>
    pi.as(vic, (ctx) => chooseIcon({ method, params: { workspace: project }, headers: new Headers(), json: async () => body } as never, ctx as Ctx));
  for (const [method, body] of [["DELETE", {}], ["PUT", SEED]] as const) {
    await assert.rejects(from(lawn, method, body), /You can't change this icon: that takes the role Editor in the project\./);
    // What the routes answer as 404, the same for one that never was.
    for (const other of [vault, "01900000-0000-7000-8000-000000000000"]) await assert.rejects(from(other, method, body), refused);
  }
  assert.deepEqual((await iconOf(ann, lawn))?.icon, SEED);
});

it("follows a person's rights while they look", async () => {
  const den = await place("Den");
  const lea = await person(pi.server, { name: "Lea", in: [den], role: "editor" }, context);
  await choose(ann, den, SEED);
  await icons(lea, async (held, ctx) => {
    await until(held.projects, (now: any) => now?.some((row: IconRow) => row.project === den), ctx);
    await pi.at(ann, den, (at, own) => at.unsetRole({ party: { kind: "person", person: lea.person } }, own));
    await until(held.projects, (now: any) => now !== null && !now.some((row: IconRow) => row.project === den), ctx);
    await assert.rejects(held.choose({ project: den, icon: null }, ctx), refusedWith());
  });
});

it("gives nobody else the icon of a private project, nor its picture", async () => {
  const shed = await place("Shed");
  const bob = await person(pi.server, { name: "Bob", in: [shed], role: "editor" }, context);
  const secret = await place("Surprise party", shed, { private: true });
  const of = await picture(ann, secret, png(6, 6));
  assert.deepEqual((await iconOf(ann, secret))?.icon, { kind: "image", assetId: of });
  assert.deepEqual((await rows(bob, (all) => all.length > 0)).map((row) => row.project), [shed]);
  await assert.rejects(icons(bob, (held, ctx) => held.picture({ picture: of }, ctx)), refusedWith("iconGone"));
  const own = await icons<Uint8Array>(ann, (held, ctx) => held.picture({ picture: of }, ctx));
  assert.equal(Buffer.from(own).toString("latin1", 1, 4), "PNG");
});

it("takes one emoji or a symbol's name", async () => {
  const lab = await place("Lab");
  for (const value of ["👩🏽‍🔬", "🇨🇭", "❤️", "1️⃣"]) await choose(ann, lab, { kind: "emoji", value });
  for (const value of ["🌱🌱", "a", "7", "<b>", " "]) await assert.rejects(choose(ann, lab, { kind: "emoji", value }), refusedWith("iconOneEmoji"), value);
  await choose(ann, lab, { kind: "symbol", name: "gamecontroller.fill" });
  await assert.rejects(choose(ann, lab, { kind: "symbol", name: "../x" }), refusedWith());
  // A picture comes only as a picture: its name alone could be another project's.
  await assert.rejects(choose(ann, lab, { kind: "image", assetId: `ia_${"a".repeat(43)}` } as never), refusedWith());
  assert.deepEqual((await iconOf(ann, lab))?.icon, { kind: "symbol", name: "gamecontroller.fill" });
});

it("keeps a picture only as it drew it: small, and without anything else that was in the file", async () => {
  const words = Buffer.from("Comment\0<script>alert(1)</script>");
  const large = await redrawn(Buffer.concat([png(600, 300, chunk("tEXt", words)), words]));
  const bytes = Buffer.from(large.png, "base64");
  assert.deepEqual([bytes.readUInt32BE(16), bytes.readUInt32BE(20)], [128, 64]);
  assert.ok(!bytes.includes("script"));
  assert.match(large.picture, /^ia_[\w-]{43}$/);
  const others = {
    gif: "R0lGODlhAQABAIAAAP8AAAAAACH5BAAAAAAALAAAAAABAAEAAAICRAEAOw==",
    webp: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA",
  };
  for (const [kind, base64] of Object.entries(others)) assert.ok((await redrawn(Buffer.from(base64, "base64"))).png.startsWith("iVBOR"), kind);
});

it("refuses what is no picture, a broken one, and one made to use up memory", async () => {
  const bad = {
    svg: Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"/>'),
    html: Buffer.from("<!doctype html><script>alert(1)</script>"),
    "a PNG cut short": png(300, 300).subarray(0, 60),
    "a PNG's first bytes before a page": Buffer.concat([png(2, 2).subarray(0, 8), Buffer.from("<script>")]),
    // 61 bytes that ask for a screen of 65,535 by 65,535 pixels.
    "a GIF that unpacks to gigabytes": Buffer.concat([Buffer.from("GIF89a"), Buffer.from([255, 255, 255, 255, 0x80, 0, 0, 0, 0, 0, 255, 255, 255, 0x2c, 0, 0, 0, 0, 255, 255, 255, 255, 0, 2, 2, 0x44, 1, 0, 0x3b])]),
  };
  const den = await place("Bad pictures");
  for (const [what, bytes] of Object.entries(bad)) await assert.rejects(picture(ann, den, bytes), refusedWith("iconBadPicture"), what);
  await assert.rejects(picture(ann, den, Buffer.alloc(2 * 1024 * 1024 + 1)), refusedWith());
  assert.equal((await iconOf(ann, den))?.icon, null);
});

/** A PNG of a few kilobytes that takes seconds to read: `side` by `side` black pixels. */
const slow = (side: number) => {
  const head = Buffer.alloc(13);
  head.writeUInt32BE(side, 0);
  head.writeUInt32BE(side, 4);
  head.set([1, 0], 8);
  return Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", head), chunk("IDAT", deflateSync(Buffer.alloc((side / 8 + 1) * side))), chunk("IEND", Buffer.alloc(0))]);
};

it("drops the pictures of whoever has gone, and lets only a few wait", async () => {
  const long = slow(24_000);
  const began = performance.now();
  await redrawn(long).catch(() => {});
  const alone = performance.now() - began;
  const callers = Array.from({ length: 6 }, () => new AbortController());
  const asked = callers.map(({ signal }) => redrawn(long, signal).then(() => "drawn", (error) => (signal.aborted ? "gone" : String(error))));
  await assert.rejects(redrawn(png(2, 2)), refusedWith("iconBusy"));
  // One that waits gives its place to another.
  callers[5]!.abort();
  assert.equal(await asked[5], "gone");
  const next = redrawn(png(2, 2));
  for (const caller of callers) caller.abort();
  const left = performance.now();
  await next;
  const waited = performance.now() - left;
  assert.ok(waited < alone / 2, `it waited ${waited} ms for pictures nobody wants, one of which takes ${alone}`);
  assert.deepEqual(await Promise.all(asked), Array(6).fill("gone"));
  await assert.rejects(redrawn(png(2, 2), AbortSignal.abort()));
  // Every turn was given back.
  await Promise.all(Array.from({ length: 6 }, () => redrawn(png(2, 2))));
});

/** `who`'s picture, dropped when `signal` says so. */
const pictureUntil = (signal: AbortSignal, who: PiRoamPrincipal, project: string, bytes: Uint8Array): Promise<string> =>
  pi.as(who, async (ctx) => (await ctx.get(ProjectIcons, {})).choosePicture({ project: project as WorkspaceId, picture: bytes }, withAbortSignal(signal, ctx)));

it("draws one picture at a time for a person, whatever they send from however many devices", async () => {
  const [hers, his] = [await place("Hers"), await place("His")];
  const eve = await person(pi.server, { name: "Eva", in: [hers], role: "editor" }, context);
  const bob = await person(pi.server, { name: "Ben", in: [his], role: "editor" }, context);
  const long = slow(24_000);
  const over = new AbortController();
  let refused = 0;
  const flood = Array.from({ length: 8 }, async (_, device) => {
    while (!over.signal.aborted)
      await pictureUntil(over.signal, { ...eve, signIn: `device-${device % 2}` as never }, hers, long).catch(async (error) => {
        if (refusedWith("iconBusy")(error)) refused += 1;
        // A refusal takes no time here, and a loop of them would leave none for anybody.
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
  });
  try {
    await eventually(async () => refused > 20);
    for (let tries = 0; tries < 5; tries += 1) await picture(bob, his, png(2 + tries, 2));
    assert.equal((await iconOf(bob, his))?.icon?.kind, "image");
  } finally {
    over.abort();
    await Promise.all(flood);
  }
});

it("gives a person's place back however their picture ends", async () => {
  const den = await place("Ends");
  const fine = () => picture(ann, den, png(2, 2));
  await fine();
  await fine();
  await assert.rejects(picture(ann, den, png(300, 300).subarray(0, 60)), refusedWith("iconBadPicture"));
  await fine();
  const call = new AbortController();
  const long = slow(24_000);
  // Again when one of those below came before it.
  const taking = async (): Promise<string> => pictureUntil(call.signal, ann, den, long).then(() => "drawn", (error) => (refusedWith("iconBusy")(error) ? taking() : "gone"));
  const first = taking();
  // Refused beside the first, a second takes nothing from it: a third is refused too.
  await eventually(async () => fine().then(() => false, refusedWith("iconBusy")));
  await assert.rejects(fine(), refusedWith("iconBusy"));
  const before = (await iconOf(ann, den))?.icon;
  call.abort();
  assert.equal(await first, "gone");
  assert.deepEqual((await iconOf(ann, den))?.icon, before);
  await eventually(async () => fine().then(() => true, () => false));
});

it("says that this Pi can't redraw pictures when Pi Roam's image library is gone or another", async () => {
  const wasm = createRequire(import.meta.resolve("@earendil-works/pi-roam/v1")).resolve("@earendil-works/pi-images/pi-images.wasm");
  const others = {
    "without its functions": "export const compileImages = async () => ({});",
    "with another job": "export const compileImages = async () => ({}); export const openImageJob = async () => ({ resize() {} });",
    "that ends the thread": "process.exit(1);",
  };
  for (const [what, code] of Object.entries(others))
    await assert.rejects(redrawn(png(2, 2), undefined, { library: `data:text/javascript,${encodeURIComponent(code)}`, wasm }), refusedWith("iconNoRedraw"), what);
  await assert.rejects(redrawn(png(2, 2), undefined, { library: "file:///nowhere.js", wasm }), refusedWith("iconNoRedraw"));
  await assert.rejects(redrawn(png(300, 300).subarray(0, 60)), refusedWith("iconBadPicture"));
});

it("is turned off by its own file, and keeps what was chosen", async () => {
  const barn = await place("Barn");
  await choose(ann, barn, SEED);
  const file = async (value: object) => {
    writeFileSync(join(pi.server.dataDir, "oppi.mobile.icons.json"), JSON.stringify(value), { mode: 0o600 });
    await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  };
  await file({ off: true });
  // As while they aren't known: the page leaves the rows to Roam.
  await icons(ann, (held, ctx) => until(held.projects, (now) => now === null, ctx));
  await assert.rejects(choose(ann, barn, null), refusedWith("iconOff"));
  await file({});
  assert.deepEqual((await iconOf(ann, barn))?.icon, SEED);
});

/** What an app that draws project icons says it draws. */
const DRAWS = ["file", "page", "dressed", "icon"];

it("changes nothing for an app that doesn't say it draws them", async () => {
  const fen = await place("Fen");
  const hut = await place("Hut", fen);
  const looks = async () => {
    const phone = await pi.phone(ann);
    const tree = await phone.watch("oppi.places", "tree").until((value) => value.places?.some(({ id }: { id: string }) => id === hut));
    const page = await phone.watch("oppi.place.page", fen).until((value) => value.sections?.some(({ id }: { id: string }) => id === "projects"));
    return { tree, page };
  };
  const before = await looks();
  assert.equal(before.page.sections.find(({ id }: { id: string }) => id === "projects").rows[0].symbol, "folder");
  await picture(ann, hut, png(4, 4));
  await choose(ann, fen, SEED);
  assert.deepEqual(await looks(), before);
});

it("gives its symbol's name to an app that draws no icons, in the folder's place", async () => {
  const [bay, pier] = [await place("Bay"), await place("Pier")];
  const [boat, buoy, crab] = [await place("Boat", bay), await place("Buoy", bay), await place("Crab", bay)];
  const old = await pi.phone(ann);
  const [tree, page] = [old.watch("oppi.places", "tree"), old.watch("oppi.place.page", bay)];
  const symbols = (rows: any[]) => Object.fromEntries(rows.filter(({ id }) => [global, bay, pier, boat, buoy, crab].includes(id)).map(({ id, symbol }) => [id, symbol]));
  const global = (await tree.until((value) => value.places?.some(({ id }: { id: string }) => id === crab))).places[0].id;
  await page.until((value) => value.sections?.some(({ id }: { id: string }) => id === "projects"));
  await choose(ann, pier, SEED);
  await choose(ann, bay, { kind: "symbol", name: "leaf" });
  await choose(ann, boat, { kind: "symbol", name: "quote.bubble" });
  await choose(ann, crab, { kind: "symbol", name: "no.such.symbol" });
  // While it looks. The side menu draws its folder for a name iOS doesn't know, a page nothing at all: so it isn't sent there.
  const drawn = await tree.until((value) => value.places?.find(({ id }: { id: string }) => id === crab)?.symbol);
  assert.deepEqual(symbols(drawn.places), { [global]: "globe", [bay]: "leaf", [pier]: undefined, [boat]: "quote.bubble", [buoy]: undefined, [crab]: "no.such.symbol" });
  const rows = (value: any) => value.sections?.find(({ id }: { id: string }) => id === "projects")?.rows ?? [];
  const there = await page.until((value) => rows(value).some(({ symbol }: { symbol: string }) => symbol === "quote.bubble"));
  assert.deepEqual(symbols(rows(there)), { [boat]: "quote.bubble", [buoy]: "folder", [crab]: "folder" });
  assert.ok(!JSON.stringify([drawn, there]).includes('"icon"'));
  // One that draws icons gets them alone, and the folder for where there is none.
  const other = await pi.phone(ann);
  const its = await other.watch("oppi.places", "tree", DRAWS).until((value) => value.places?.some(({ id }: { id: string }) => id === crab));
  assert.deepEqual(symbols(its.places), { [global]: "globe", [bay]: undefined, [pier]: undefined, [boat]: undefined, [buoy]: undefined, [crab]: undefined });
  const itsPage = await other.watch("oppi.place.page", bay, DRAWS).until((value) => rows(value).length === 3);
  assert.deepEqual(symbols(rows(itsPage)), { [boat]: "folder", [buoy]: "folder", [crab]: "folder" });
  assert.deepEqual(rows(itsPage).map(({ title, icon }: any) => [title, icon?.name]), [["Boat", "quote.bubble"], ["Buoy", undefined], ["Crab", "no.such.symbol"]]);
});

it("is on the phone's tree and pages, for who is let in to the project", async () => {
  const pond = await place("Pond");
  const deck = await place("Deck", pond);
  const phone = await pi.phone(ann);
  const tree = phone.watch("oppi.places", "tree", DRAWS);
  await tree.until((value) => value.places?.some(({ id }: { id: string }) => id === deck));
  await choose(ann, deck, SEED);
  const drawn = await tree.until((value) => value.places?.find(({ id }: { id: string }) => id === deck)?.icon);
  assert.deepEqual(drawn.places.find(({ id }: { id: string }) => id === deck).icon, SEED);
  assert.equal("icon" in drawn.places.find(({ id }: { id: string }) => id === pond), false);
  const page = await phone.watch("oppi.place.page", pond, DRAWS).until((value) => value.sections?.some(({ id }: { id: string }) => id === "projects"));
  assert.deepEqual(page.sections.find(({ id }: { id: string }) => id === "projects").rows[0].icon, SEED);
  // Let in to the deck alone: the pond is a name on the way there.
  await choose(ann, pond, { kind: "emoji", value: "🐸" });
  const rob = await person(pi.server, { name: "Rob", in: [deck], role: "viewer" }, context);
  const his = await (await pi.phone(rob)).watch("oppi.places", "tree", DRAWS).until((value) => value.places?.some(({ id }: { id: string }) => id === deck));
  assert.deepEqual(his.places.map(({ id, icon }: { id: string; icon?: unknown }) => [id === pond, icon]).filter(([way, icon]: unknown[]) => way || icon), [[false, SEED], [true, undefined]]);
});

it("forgets a project that was removed while the plugin was off, once it starts again", async () => {
  const cellar = await place("Cellar");
  await choose(ann, cellar, SEED);
  await pi.server.host.root(async (ctx) => (await ctx.get(IconStore, {})).put({ project: "01900000-0000-7000-8000-000000000000" as WorkspaceId, icon: SEED, png: "" }, ctx), context);
  assert.ok((await kept()).includes("01900000-0000-7000-8000-000000000000"));
  appendFileSync(join(pi.dir, "oppi/icons/server.ts"), `Object.assign(globalThis, { oppiTouched: ${Date.now()} });\n`);
  await pi.server.apply(context);
  await eventually(async () => !(await kept()).includes("01900000-0000-7000-8000-000000000000"));
  assert.ok((await kept()).includes(cellar));
});
