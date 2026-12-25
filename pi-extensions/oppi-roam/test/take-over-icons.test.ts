import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { type AddressInfo, connect, createServer as createTcpServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type PiRoamPrincipal, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { MySignIns } from "@earendil-works/pi-roam/v1/sign-in";
import { owner, person, type PagePerson, type TestServer, testServer } from "@earendil-works/pi-roam/v1/testing";
import { type Icon, type PlainIcon, ProjectIcons } from "../icons/contract.ts";
import { type AsPerson, filesIn, Stop, takeOver, undo } from "../scripts/take-over-icons.ts";
import { chunk, png } from "./png.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
/** An Oppi server's data, made up, with the map and the note beside it. */
let oppi = "";
before(async () => {
  pi = await roam();
  await pi.ranBefore();
  ann = await owner(pi.server, context);
});
beforeEach(() => {
  if (oppi) rmSync(oppi, { recursive: true });
  oppi = mkdtempSync(join(tmpdir(), "oppi-made-up-"));
  for (const folder of ["workspaces", "icon-assets/blobs"]) mkdirSync(join(oppi, folder), { recursive: true });
});
after(async () => {
  rmSync(oppi, { recursive: true, force: true });
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const place = async (name: string, inside = GLOBAL) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: pi.server.home } }, ctx))).workspace as WorkspaceId;
const workspace = (id: string, name: string, icon?: object) => writeFileSync(join(oppi, "workspaces", `${id}.json`), JSON.stringify({ id, name, ...(icon ? { icon } : {}) }));
/** Keeps `bytes` as Oppi keeps a picture, and answers its id. */
const asset = (bytes: Uint8Array) => {
  const id = `ia_${createHash("sha256").update(bytes).digest("base64url")}`;
  writeFileSync(join(oppi, "icon-assets/blobs", `${id}.heic`), bytes);
  return id;
};
const as = (who: PiRoamPrincipal): AsPerson => (work) => pi.as(who, (ctx) => work(ctx as never));
const choose = (project: WorkspaceId, icon: PlainIcon) => as(ann)(async (ctx) => (await ctx.get(ProjectIcons, {})).choose({ project, icon }, ctx));
const iconsOf = (...projects: string[]) =>
  as(ann)(async (ctx) => {
    const rows = await until((await ctx.get(ProjectIcons, {})).projects, (now) => now !== null && projects.every((project) => now.some((row) => row.project === project)), ctx);
    return projects.map((project) => rows!.find((row) => row.project === project)!.icon);
  });

/** Runs it with a map of `[workspace, project]`, a line each; answers what it said. */
async function run(moved: readonly (readonly [string, string])[], { yes = false, pairs = [] as string[], who = ann as PiRoamPrincipal, back = false, through = as(who) } = {}) {
  const map = mapOf(moved);
  const lines: string[] = [];
  const job = { as: through, note: note(), yes, say: (line: string) => void lines.push(line) };
  const files = filesIn(back ? { note: job.note } : { oppi, map, note: job.note });
  await (back ? undo(job, files) : takeOver(job, files, pairs));
  return lines.join("\n");
}
const note = () => join(oppi, "note/icons.jsonl");
const mapOf = (moved: readonly (readonly [string, string])[]) => {
  const map = join(oppi, "map.jsonl");
  writeFileSync(map, moved.map(([workspace, project], at) => `${JSON.stringify({ oppi: `chat-${at}`, roam: `session-${at}`, conversation: 1, main: true, project, workspace, movedAt: at })}\n`).join(""));
  return map;
};

const LEAF = { kind: "symbol", name: "leaf" } as const;
const SEED = { kind: "emoji", value: "🌱" } as const;
const SOUP = { kind: "emoji", value: "🍲" } as const;

it("shows what it would do first, does it on a yes, and nothing more the second time", async () => {
  const [orchard, recipes, website] = [await place("Orchard"), await place("Recipes"), await place("Website")];
  workspace("w1", "orchard", { ...LEAF, effect: "wiggle" });
  workspace("w2", "recipes", SOUP);
  workspace("w3", "website", SEED);
  workspace("w4", "plain", { kind: "default" });
  await choose(website, { kind: "symbol", name: "globe" });
  const moved = [["orchard", orchard], ["orchard", orchard], ["recipes", recipes], ["website", website]] as const;

  const shown = await run(moved);
  assert.match(shown, /Would set:\n {2}orchard → Orchard: symbol leaf, standing still\n {2}recipes → Recipes: emoji 🍲\n/);
  assert.match(shown, /website → Website: an icon was chosen in Pi Roam, and stays/);
  assert.match(shown, /1 workspace has no icon in Oppi/);
  assert.match(shown, /movement is not kept[^]*Nothing was changed/);
  assert.deepEqual(await iconsOf(orchard, recipes, website), [null, null, { kind: "symbol", name: "globe" }]);
  assert.equal(existsSync(join(oppi, "note")), false);

  assert.match(await run(moved, { yes: true }), /Set 2\./);
  const set = [LEAF, SOUP, { kind: "symbol", name: "globe" }];
  assert.deepEqual(await iconsOf(orchard, recipes, website), set);
  const again = await run(moved, { yes: true });
  assert.match(again, /orchard → Orchard: has it, from an earlier run[^]*Set 0\./);
  assert.deepEqual(await iconsOf(orchard, recipes, website), set);

  // The folder, chosen in Roam since, is a choice too.
  await choose(orchard, null);
  assert.match(await run(moved, { yes: true }), /orchard → Orchard: got its icon in an earlier run, and the folder was chosen in Pi Roam since/);
  assert.deepEqual(await iconsOf(orchard), [null]);
});

it("takes back what it set and nobody changed since", async () => {
  const [farm, shop, mill] = [await place("Farm"), await place("Shop"), await place("Mill")];
  workspace("w1", "farm", LEAF);
  workspace("w2", "shop", SOUP);
  workspace("w3", "mill", SEED);
  const moved = [["farm", farm], ["shop", shop], ["mill", mill]] as const;
  await choose(mill, LEAF);
  await run(moved, { yes: true });
  await choose(shop, SEED);
  assert.match(await run([], { back: true }), /Farm: would be the folder again\n {2}Shop: chosen anew in Pi Roam since, and stays\nNothing was changed/);
  assert.deepEqual(await iconsOf(farm, shop, mill), [LEAF, SEED, LEAF]);
  assert.match(await run([], { back: true, yes: true }), /Took back 1\./);
  assert.deepEqual(await iconsOf(farm, shop, mill), [null, SEED, LEAF]);
  assert.match(await run([], { back: true, yes: true }), /Took back 0\./);
  // It can be given again.
  await run(moved, { yes: true });
  assert.deepEqual(await iconsOf(farm, shop, mill), [LEAF, SEED, LEAF]);
});

it("sets nothing where it isn't clear which project or whose icon, unless told", async () => {
  const [house, attic, garage] = [await place("House"), await place("Attic"), await place("Garage")];
  const [den, lab, one] = [await place("Den"), await place("Lab"), await place("One")];
  workspace("w1", "split", LEAF);
  workspace("w2", "unmoved", SEED);
  workspace("w3", "removed", SOUP);
  workspace("w4", "twin", LEAF);
  workspace("w5", "twin", SOUP);
  workspace("w6", "first", LEAF);
  workspace("w7", "second", SOUP);
  workspace("w8", "everything", SOUP);
  const global = await as(ann)(async (ctx) => (await ctx.get(Workspace, { workspace: GLOBAL as WorkspaceId })).info.value.workspace);
  const moved = [["split", house], ["split", attic], ["removed", "01900000-0000-7000-8000-000000000000"], ["twin", den], ["first", one], ["second", one], ["everything", global], ["old name", lab]] as const;
  const said = await run(moved, { yes: true });
  assert.match(said, /split: its chats went into 2 projects \(House, Attic\)/);
  assert.match(said, /unmoved: none of its chats was moved/);
  assert.match(said, /removed: its project is gone/);
  assert.match(said, /twin \(w4\): Oppi has more than one workspace of that name/);
  assert.match(said, /first, second → One: chats of 2 workspaces went there \(first, second\)\. Name the one/);
  assert.match(said, /everything: Global has no icon/);
  assert.match(said, /old name: in the map, but Oppi has no workspace of that name/);
  assert.match(said, /Set 0\./);

  await run(moved, { yes: true, pairs: [`split=${attic}`, "unmoved=House", "removed=Garage", "w5=Den", "second=One"] });
  assert.deepEqual(await iconsOf(attic, house, garage, den, one, lab), [LEAF, SEED, SOUP, SOUP, SOUP, null]);
  for (const pairs of [["nobody=House"], ["split=Nowhere"], ["split"], ["twin=Lab"], ["split=Lab", "first=Lab"]]) await assert.rejects(run(moved, { yes: true, pairs }), Stop, pairs.join());
  assert.deepEqual(await iconsOf(lab), [null]);
});

it("changes only what the person who runs it may change", async () => {
  const [open, seen, hidden] = [await place("Open"), await place("Seen"), await place("Hidden")];
  const eve = await person(pi.server, { name: "Eve", in: [open], role: "editor" }, context);
  await pi.at(ann, seen, (held, ctx) => (held as any).setRole({ party: { kind: "person", person: eve.person }, role: "viewer" }, ctx));
  workspace("w1", "open", LEAF);
  workspace("w2", "seen", LEAF);
  workspace("w3", "hidden", LEAF);
  const said = await run([["open", open], ["seen", seen], ["hidden", hidden]], { yes: true, who: eve });
  assert.match(said, /seen → Seen: you may not change it/);
  assert.match(said, /hidden: its project is gone or archived, or you are not let in to it/);
  assert.ok(!said.includes("Hidden"));
  assert.deepEqual(await iconsOf(open, seen, hidden), [LEAF, null, null]);
});

/** An EXIF that says "turn me a quarter to the right", as a PNG keeps it. */
const TURNED = chunk("eXIf", Buffer.from("4d4d002a000000080001011200030000000100060000" + "00000000", "hex"));
const sizeOf = async (icon: Icon | null | undefined) => {
  assert.equal(icon?.kind, "image");
  const bytes = Buffer.from(await as(ann)(async (ctx) => (await ctx.get(ProjectIcons, {})).picture({ picture: (icon as { assetId: string }).assetId }, ctx)));
  return [bytes.readUInt32BE(16), bytes.readUInt32BE(20)];
};

it("takes a picture and a Genmoji upright and small, and says which it can't read", { skip: process.platform !== "darwin" }, async () => {
  const [photo, face, junk, lost] = [await place("Photo"), await place("Face"), await place("Junk"), await place("Lost")];
  const wide = png(400, 200, TURNED);
  // A Genmoji is HEIC, which Pi Roam's own library doesn't read. Made by Apple's writer, turned the same way.
  writeFileSync(join(oppi, "wide.png"), png(400, 200));
  const make = `ObjC.import("Foundation"); ObjC.import("ImageIO");
    function run([from, to]) {
      const at = (path) => $.NSURL.fileURLWithPath(path);
      const file = $.CGImageDestinationCreateWithURL(at(to), $("public.heic"), 1, $());
      $.CGImageDestinationAddImageFromSource(file, $.CGImageSourceCreateWithURL(at(from), $()), 0, $({ Orientation: 6 }));
      $.CGImageDestinationFinalize(file);
    }`;
  execFileSync("osascript", ["-l", "JavaScript", "-e", make, join(oppi, "wide.png"), join(oppi, "face.heic")]);
  workspace("w1", "photo", { kind: "image", assetId: asset(wide) });
  workspace("w2", "face", { kind: "genmoji", assetId: asset(readFileSync(join(oppi, "face.heic"))), contentDescription: "a happy tomato" });
  workspace("w3", "junk", { kind: "image", assetId: asset(Buffer.from("not a picture")) });
  workspace("w4", "lost", { kind: "image", assetId: `ia_${"a".repeat(43)}` });
  const moved = [["photo", photo], ["face", face], ["junk", junk], ["lost", lost]] as const;
  assert.match(await run(moved), /photo → Photo: picture[^]*face → Face: Genmoji, as a picture|face → Face: Genmoji, as a picture[^]*photo → Photo: picture/);
  assert.deepEqual(await iconsOf(photo, face), [null, null]);
  const said = await run(moved, { yes: true });
  assert.match(said, /junk: its picture can't be read/);
  assert.match(said, /lost: its picture is gone from Oppi/);
  const [ofPhoto, ofFace, ...none] = await iconsOf(photo, face, junk, lost);
  assert.deepEqual([await sizeOf(ofPhoto), await sizeOf(ofFace)], [[64, 128], [64, 128]]);
  assert.deepEqual(none, [null, null]);
  await run([], { back: true, yes: true });
  assert.deepEqual(await iconsOf(photo, face), [null, null]);
});

it("asks whose icon a project gets when chats of a workspace without one went there too", async () => {
  const [barn, field] = [await place("Barn"), await place("Field")];
  workspace("w1", "tools", LEAF);
  workspace("w2", "plain");
  workspace("w3", "seeds", SEED);
  // One that Oppi doesn't know any more counts too.
  const moved = [["tools", barn], ["plain", barn], ["seeds", field], ["long gone", field]] as const;
  const said = await run(moved, { yes: true });
  assert.match(said, /tools → Barn: chats of 2 workspaces went there \(tools, plain\)\. Name the one whose icon it gets with --pair/);
  assert.match(said, /seeds → Field: chats of 2 workspaces went there \(seeds, long gone\)/);
  assert.match(await run(moved, { yes: true, pairs: ["plain=Barn"] }), /plain → Barn: plain has no icon in Oppi, so the folder stays/);
  assert.deepEqual(await iconsOf(barn, field), [null, null]);
  await run(moved, { yes: true, pairs: ["tools=Barn", "seeds=Field"] });
  assert.deepEqual(await iconsOf(barn, field), [LEAF, SEED]);
});

it("names the file and the line it can't read, and changes nothing", async () => {
  const hill = await place("Hill");
  workspace("w1", "hill", LEAF);
  const map = mapOf([["hill", hill]]);
  const whole = readFileSync(map, "utf8");
  const read = () => filesIn({ oppi, map, note: note() });
  writeFileSync(map, `${whole}\r\n\n${whole}`);
  assert.equal(read().moved.length, 2);
  for (const bad of ["null", whole.slice(0, 30), "[]", '{"workspace":"hill"}', '{"workspace":7,"project":"x"}']) {
    writeFileSync(map, `${whole}\r\n${bad}\n`);
    assert.throws(read, (error: Error) => error instanceof Stop && error.message.startsWith(`Line 3 of ${map} can't be read.`), bad);
  }
  rmSync(map);
  assert.throws(read, (error: Error) => error instanceof Stop && error.message.startsWith(`${map} can't be opened`));
  writeFileSync(map, whole);
  mkdirSync(join(oppi, "note"));
  writeFileSync(note(), `{"project":"${hill}","workspace":"w1","icon":{"kind":"drawing"}}\n`);
  assert.throws(read, (error: Error) => error.message.startsWith(`Line 1 of ${note()} can't be read.`));
  rmSync(note());
  const file = join(oppi, "workspaces/w2.json");
  for (const bad of ["", "null", '{"id":"w2"}']) {
    writeFileSync(file, bad);
    assert.throws(read, (error: Error) => error instanceof Stop && error.message.startsWith(`${file} can't be read.`), bad);
  }
});

/** `ann`, whose run is cut off for good at its icon number `at`: before it is set, or once it is and nobody wrote it down. */
const cutOff = (at: number, once: "before" | "after"): AsPerson => {
  let calls = 0;
  return async (work) => {
    calls += 1;
    // The projects, then for each icon the projects again and the icon.
    if (calls !== 1 + 2 * at) return as(ann)(work);
    if (once === "after") await as(ann)(work);
    throw new Error("cut off");
  };
};

it("goes on after a run that was cut off, and never guesses whose an icon is", async () => {
  const names = ["a", "b", "c"];
  for (const once of ["before", "after"] as const) {
    const places: WorkspaceId[] = [];
    for (const name of names) {
      places.push(await place(`${name} ${once}`));
      workspace(`w${name}`, name, LEAF);
    }
    const [a, b, c] = places as [WorkspaceId, WorkspaceId, WorkspaceId];
    const moved = names.map((name, at) => [name, places[at]!] as const);
    await assert.rejects(run(moved, { yes: true, through: cutOff(2, once) }), /Stopped at b → b \w+: cut off/);
    assert.deepEqual(await iconsOf(a, b, c), [LEAF, once === "after" ? LEAF : null, null]);
    const next = await run(moved, { yes: true });
    assert.deepEqual(await iconsOf(a, b, c), [LEAF, LEAF, LEAF]);
    if (once === "before") assert.match(next, /Setting:\n {2}b → b before[^]*Set 2\./);
    else assert.match(next, /b → b after: an earlier run was cut off here[^]*Look at it in Pi Roam[^]*Set 1\./);
    const back = await run([], { back: true, yes: true });
    assert.deepEqual(await iconsOf(a, b, c), [null, once === "after" ? LEAF : null, null]);
    if (once === "after") {
      assert.match(back, /b after: an earlier run was cut off here/);
      // Somebody looked at it and chose the folder: that settles it.
      await choose(b, null);
      assert.match(await run([], { back: true, yes: true }), /b after: is the folder already/);
    }
    assert.match(await run([], { back: true, yes: true }), /has no icons/);
  }
});

it("goes on with taking back after that was cut off", async () => {
  const [oak, elm] = [await place("Oak"), await place("Elm")];
  workspace("w1", "oak", LEAF);
  workspace("w2", "elm", SEED);
  await run([["oak", oak], ["elm", elm]], { yes: true });
  let calls = 0;
  const through: AsPerson = async (work) => {
    const answer = await as(ann)(work);
    // The first icon is taken back, and nobody wrote that down.
    if ((calls += 1) === 2) throw new Error("cut off");
    return answer;
  };
  await assert.rejects(run([], { back: true, yes: true, through }), /cut off/);
  assert.match(await run([], { back: true, yes: true }), /is the folder already[^]*Took back 1\./);
  assert.deepEqual(await iconsOf(oak, elm), [null, null]);
  assert.equal(readFileSync(note(), "utf8"), "");
});

// The script itself, as somebody runs it.

/** What stands in for the `pi-roam` command of `server`: it prints a new sign-in link of its owner. */
async function roamOf(server: TestServer) {
  return commandFor((await (await server.host.registry(ServerCommands, context)).value.get("owner-link")!.run(context, {})) as string);
}
const commandFor = (link: string) => {
  const file = join(oppi, "pi-roam");
  writeFileSync(file, `#!/bin/sh\n[ "$1" = status ] || echo "Open ${link}"\n`, { mode: 0o755 });
  return file;
};
const SCRIPT = join(import.meta.dirname, "../scripts/take-over-icons.ts");
type Ended = { readonly code: number | null; readonly out: string };
/** Runs it; `seen` is called with all it has said at each word of it. */
function script(roam: string, args: readonly string[], { path = "", seen = (_said: string, _child: ReturnType<typeof spawn>) => {} } = {}) {
  const child = spawn("bun", [SCRIPT, "--roam", roam, "--dir", oppi, "--oppi", oppi, "--note", note(), ...args], { stdio: ["ignore", "pipe", "pipe"], env: { ...process.env, TMPDIR: oppi, PATH: `${path}${process.env.PATH}` } });
  let out = "";
  for (const stream of [child.stdout, child.stderr]) stream.on("data", (data) => seen((out += String(data)), child));
  return { child, ended: new Promise<Ended>((resolve) => child.on("close", (code) => resolve({ code, out }))) };
}
const signIns = (server = pi.server, who: PagePerson = ann) =>
  server.host.root(async (ctx) => {
    const mine = await ctx.get(MySignIns, {});
    return (await until(mine.list as never, () => true, ctx) as unknown as { rows: readonly unknown[] }).rows.length;
  }, context, { principal: who });

const MANY = Array.from({ length: 12 }, (_, at) => `p${String(at).padStart(2, "0")}`);
/** Twelve workspaces and projects, and the map between them. */
async function many() {
  const projects: WorkspaceId[] = [];
  for (const [at, name] of MANY.entries()) {
    projects.push(await place(`${name} ${oppi.slice(-4)}`));
    workspace(`w${name}`, name, at % 2 ? LEAF : SEED);
  }
  return { projects, map: mapOf(MANY.map((name, at) => [name, projects[at]!] as const)) };
}
type Line = { readonly project: string; readonly icon?: Icon };
const noted = () => (existsSync(note()) ? readFileSync(note(), "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line) as Line) : []);
/** A directory whose `osascript` never answers, and what it writes once it is asked. */
const stuck = () => {
  const folder = join(oppi, "stuck");
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "osascript"), `#!/bin/sh\ntouch "${folder}/asked"\nexec sleep 60\n`, { mode: 0o755 });
  return { path: `${folder}:`, asked: async () => { while (!existsSync(join(folder, "asked"))) await new Promise((resolve) => setTimeout(resolve, 20)); } };
};

for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]] as const) {
  it(`ends on ${signal} with every icon written down and no sign-in left, then goes on`, async () => {
    const { projects, map } = await many();
    const before = await signIns();
    let told = false;
    const { ended } = script(await roamOf(pi.server), ["--map", map, "--yes"], {
      seen: (said, child) => {
        if (told || !said.includes("p03 →")) return;
        told = true;
        // A closed terminal takes no more words either.
        if (signal === "SIGHUP") (child.stdout!.destroy(), child.stderr!.destroy());
        child.kill(signal);
      },
    });
    const { code: left, out } = await ended;
    assert.equal(left, code, out);
    if (signal !== "SIGHUP") assert.match(out, /Set \d+ of 12, written down in [^]*Stopped, as told\. Run it again to go on/);
    assert.equal(await signIns(), before);
    const set = (await iconsOf(...projects)).flatMap((icon, at) => (icon ? [projects[at]!] : []));
    assert.ok(set.length >= 4 && set.length < 12, `${set.length} set`);
    assert.deepEqual(noted().filter(({ icon }) => icon).map(({ project }) => project), set);
    // Each of them has its line before, and none was left at that.
    assert.equal(noted().length, set.length * 2);

    const next = await script(await roamOf(pi.server), ["--map", map, "--yes"]).ended;
    assert.equal(next.code, 0, next.out);
    assert.match(next.out, new RegExp(`Set ${12 - set.length}\\.`));
    assert.ok((await iconsOf(...projects)).every(Boolean));
    const back = await script(await roamOf(pi.server), ["--undo", "--yes"]).ended;
    assert.match(back.out, /Took back 12\./);
    assert.ok((await iconsOf(...projects)).every((icon) => icon === null));
    assert.equal(await signIns(), before);
  });

  it(`ends on ${signal} before the first icon and leaves nothing`, { skip: process.platform !== "darwin" }, async () => {
    const pond = await place(`Pond ${signal}`);
    workspace("w1", "pond", { kind: "image", assetId: asset(png(8, 4)) });
    const map = mapOf([["pond", pond]]);
    const before = await signIns();
    const { path, asked } = stuck();
    const { child, ended } = script(await roamOf(pi.server), ["--map", map, "--yes"], { path });
    await asked();
    assert.equal(await signIns(), before + 1);
    child.kill(signal);
    const { code: left, out } = await ended;
    assert.equal(left, code, out);
    assert.match(out, /Nothing was changed/);
    assert.equal(await signIns(), before);
    assert.deepEqual([await iconsOf(pond), noted()], [[null], []]);
    assert.match((await script(await roamOf(pi.server), ["--undo", "--yes"]).ended).out, /Nothing to take back/);
    assert.match((await script(await roamOf(pi.server), ["--map", map, "--yes"]).ended).out, /Set 1\./);
    assert.match((await script(await roamOf(pi.server), ["--undo", "--yes"]).ended).out, /Took back 1\./);
    assert.deepEqual(await iconsOf(pond), [null]);
  });
}

it("goes on after it was killed, in the middle or before the first icon", async () => {
  const { projects, map } = await many();
  const { child, ended } = script(await roamOf(pi.server), ["--map", map, "--yes"], { seen: (said, child) => void (said.includes("p05 →") && child.kill("SIGKILL")) });
  await ended;
  assert.equal(child.signalCode, "SIGKILL");
  const next = await script(await roamOf(pi.server), ["--map", map, "--yes"]).ended;
  assert.equal(next.code, 0, next.out);
  assert.ok((await iconsOf(...projects)).every(Boolean), next.out);
  // At most the one it was at is nobody's to take back; it is named, and all the others go.
  const back = await script(await roamOf(pi.server), ["--undo", "--yes"]).ended;
  const named = back.out.split("\n").filter((line) => line.includes("was cut off here")).length;
  assert.ok(named <= 1, back.out);
  assert.match(back.out, new RegExp(`Took back ${12 - named}\\.`));
  assert.equal((await iconsOf(...projects)).filter(Boolean).length, named);

  if (process.platform !== "darwin") return;
  const bog = await place("Bog");
  workspace("wbog", "bog", { kind: "image", assetId: asset(png(8, 4)) });
  rmSync(note());
  const only = mapOf([["bog", bog]]);
  const { path, asked } = stuck();
  const second = script(await roamOf(pi.server), ["--map", only, "--yes"], { path });
  await asked();
  second.child.kill("SIGKILL");
  await second.ended;
  assert.deepEqual([await iconsOf(bog), noted()], [[null], []]);
  assert.match((await script(await roamOf(pi.server), ["--map", only, "--yes"]).ended).out, /Set 1\./);
  assert.match((await script(await roamOf(pi.server), ["--undo", "--yes"]).ended).out, /Took back 1\./);
});

it("says at once that a Pi has no icons, or has them off, and leaves no sign-in there", async () => {
  const glen = await place("Glen");
  workspace("w1", "glen", LEAF);
  const map = mapOf([["glen", glen]]);
  const bare = await testServer({}, context);
  try {
    const zoe = await owner(bare, context);
    const before = await signIns(bare, zoe);
    const { code, out } = await script(await roamOf(bare), ["--map", map, "--yes"]).ended;
    assert.deepEqual([code, out.trim()], [1, "This Pi has no project icons: the Oppi plugin isn't there, is older, or hasn't started."]);
    assert.equal(await signIns(bare, zoe), before);
  } finally {
    await bare.close(context);
  }
  const file = async (value: object) => {
    writeFileSync(join(pi.server.dataDir, "oppi.mobile.icons.json"), JSON.stringify(value), { mode: 0o600 });
    await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  };
  const before = await signIns();
  await file({ off: true });
  const { code, out } = await script(await roamOf(pi.server), ["--map", map, "--yes"]).ended;
  await file({});
  assert.equal(code, 1);
  assert.match(out, /Icons are turned off on this Pi/);
  assert.deepEqual([await signIns(), await iconsOf(glen)], [before, [null]]);
});

it("stops when the connection is lost, signs out all the same, and goes on the next time", async () => {
  const { projects, map } = await many();
  const before = await signIns();
  /** The way to Pi Roam, which breaks under what is open and lets new connections through. */
  const open = new Set<Socket>();
  const port = () => (way.address() as AddressInfo).port;
  const way = createTcpServer((near) => {
    const far = connect(pi.server.port, "127.0.0.1");
    for (const [from, to] of [[near, far], [far, near]] as const) {
      open.add(from);
      from.on("error", () => {}).on("close", () => (open.delete(from), to.destroy()));
    }
    far.pipe(near);
    // Pi Roam answers only to its own address.
    near.on("data", (data) => void far.write(Buffer.from(data.toString("latin1").replaceAll(`127.0.0.1:${port()}`, `127.0.0.1:${pi.server.port}`), "latin1")));
  });
  await new Promise<void>((resolve) => way.listen(0, "127.0.0.1", resolve));
  try {
    const link = new URL((await (await pi.server.host.registry(ServerCommands, context)).value.get("owner-link")!.run(context, {})) as string);
    link.port = String(port());
    let broken = false;
    const { code, out } = await script(commandFor(link.href), ["--map", map, "--yes"], {
      seen: (said) => {
        if (broken || !said.includes("p03 →")) return;
        broken = true;
        for (const socket of open) socket.destroy();
      },
    }).ended;
    assert.equal(code, 1, out);
    assert.match(out, /Set \d+ of 12[^]*Stopped at p\d\d → [^]*The connection to Pi Roam was lost\. Run it again to go on/);
    assert.equal(await signIns(), before);
  } finally {
    for (const socket of open) socket.destroy();
    way.close();
  }
  const next = await script(await roamOf(pi.server), ["--map", map, "--yes"]).ended;
  assert.equal(next.code, 0, next.out);
  const icons = await iconsOf(...projects);
  assert.ok(icons.every(Boolean), next.out);
});

it("gives up on a Pi that doesn't answer, and says when its sign-in may still be there", async (test) => {
  workspace("w1", "glen", LEAF);
  const map = mapOf([["glen", "somewhere"]]);
  /** Signs in, never opens the link, and fails to sign out. */
  const silent = createServer((request, answer) => {
    if (request.url === "/_pi-roam/sign-out") answer.writeHead(500).end();
    else answer.end(JSON.stringify({ token: "id.made-up" }));
  });
  const held = new Set<{ destroy(): unknown }>();
  silent.on("upgrade", (_request, socket) => void held.add(socket));
  await new Promise<void>((resolve) => silent.listen(0, "127.0.0.1", resolve));
  test.after(() => {
    for (const socket of held) socket.destroy();
    silent.closeAllConnections();
    silent.close();
  });
  const roam = commandFor(`http://127.0.0.1:${(silent.address() as AddressInfo).port}/_pi-roam/sign-in/owner/#made-up`);
  const { code, out } = await script(roam, ["--map", map, "--yes"]).ended;
  assert.equal(code, 1);
  assert.match(out, /Pi Roam didn't confirm the sign-out\. This script's sign-in may still be there\. End it in Pi Roam: Your settings, Sign-ins/);
  assert.match(out, /Connecting took longer than 10 seconds/);
  // Told to end, it doesn't wait for that.
  const { child, ended } = script(roam, ["--map", map, "--yes"]);
  await new Promise<void>((resolve) => silent.once("upgrade", () => resolve()));
  const from = performance.now();
  child.kill("SIGINT");
  assert.equal((await ended).code, 130);
  assert.ok(performance.now() - from < 5_000);
  // A file that can't be read is found before anybody is asked for a link.
  appendFileSync(map, "null\n");
  assert.equal((await script("/nowhere/pi-roam", ["--map", map, "--yes"]).ended).out.trim(), `Line 2 of ${map} can't be read. Nothing was changed.`);
});
