// A project's Settings on the phone, in a real Pi Roam: a project inside another with settings of its own, inherited,
// overridden and disabled ones, real files, a server that starts a program, and people who may see less.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, isChordError, type ManagedRow, obj, plugin, Server, ThingsList, until, withTicks } from "@earendil-works/pi-roam/v1";
import { messages as agentToAgent } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { messages as backup } from "@earendil-works/pi-roam/v1/backup";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { messages as contextTools } from "@earendil-works/pi-roam/v1/context";
import { messages as control } from "@earendil-works/pi-roam/v1/control";
import { messages as docs } from "@earendil-works/pi-roam/v1/docs";
import { messages as harness } from "@earendil-works/pi-roam/v1/harness";
import { messages as mcp } from "@earendil-works/pi-roam/v1/mcp";
import { messages as modelTools } from "@earendil-works/pi-roam/v1/model-tools";
import { messages as ports } from "@earendil-works/pi-roam/v1/ports";
import { messages as prompt } from "@earendil-works/pi-roam/v1/prompt";
import { messages as subagents } from "@earendil-works/pi-roam/v1/subagents";
import { messages as terminals } from "@earendil-works/pi-roam/v1/terminals";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { CodingToolsKind, messages as tools } from "@earendil-works/pi-roam/v1/tools";
import { messages as vcs } from "@earendil-works/pi-roam/v1/vcs";
import { type Kind, switchesOf, switchFields, titled } from "../inbox/effects.ts";
import type { JsonRecord } from "../core/oppi.js";
import { isGone } from "../phone/follow.ts";
import { AgentsFilesLists, served, SkillsLists, TemplatesLists } from "../phone/found.ts";
import { placesNow } from "../phone/places.ts";
import { plain } from "../phone/rows.ts";
import { inEffect, reachOf, settingsScreen, stateOf, textContent, textPage, type Texts } from "../phone/project-settings.ts";
import { changed } from "../../no-watch.mts";
import { changing, GLOBAL, type Roam, roam } from "./roam.ts";

const CODING = "pi.tools.coding";
const INSTRUCTIONS = "pi.prompt.instructions";
const SERVER = "pi.mcp.server";
/** Made up, in the shapes keys have. None of it may reach a phone. */
const SECRETS = { login: "ann:pear-tree-9", path: "s3cr3tInThePath", query: "tok_made_up_123456", argument: ["sk", "live", "madeupmadeup99"].join("_"), folder: "folderOfKeys" };

let pi: Roam;
let ann: PagePerson;
/** Orchard holds Greenhouse; Shop stands beside them. */
let orchard: string;
let greenhouse: string;
let shop: string;
let folder: string;
/** Exists once the server Pump was started. */
let started: string;
const ids: Record<string, string> = {};
let global: string;

const write = (path: string, text: string) => {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
};
const skill = (name: string, description: string, body: string) => `---\nname: ${name}\ndescription: ${description}\n---\n${body}\n`;
const project = async (name: string, inside: string, at: string) => (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: at } }, ctx))).workspace;
const thing = async (kind: string, name: string, inside: string, input: object = {}) => (ids[name] = (await pi.at(ann, inside, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing);
/** The thing of `kind` that comes to `place`. */
const thingOf = (kind: string, place: string) =>
  pi.as(ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: place as never, kind: kind as never, from: "" })).list, () => true, ctx)).rows.at(-1)!.thing as string);

type Row = { readonly kind: string; readonly id: string; readonly title?: string; readonly label?: string; readonly value?: string; readonly text?: string; readonly subtitle?: string; readonly push?: string; readonly place?: string; readonly placeItem?: string; readonly status?: { readonly text: string } };
type Page = { readonly title: string; readonly note?: string; readonly sections: readonly { readonly id: string; readonly header?: string; readonly footer?: string; readonly rows: readonly Row[] }[] };
const rowsIn = (page: Page, id: string): readonly Row[] => page.sections?.find((section) => section.id === id)?.rows ?? [];
/** A section's rows, a line each: the name, what is said of it, and what is wrong with it. */
const linesIn = (page: Page, id: string): string[] => rowsIn(page, id).map(({ title, label, text, subtitle, value, status }) => [title ?? label ?? text, (subtitle ?? value)?.replaceAll("\n", " / "), status?.text].filter(Boolean).join(" | "));
const isRead = (page: Page) => Boolean(page.sections?.length) && !JSON.stringify(page).includes("Reading…");
const settings = async (who: PagePerson, place: string, part = "", options: Parameters<Roam["phone"]>[1] = {}): Promise<Page> =>
  (await pi.phone(who, options)).watch("oppi.place.page", `${place}/settings${part}`).until(isRead);
const setting = async (who: PagePerson, place: string, id: string, is: (page: Page) => unknown = isRead): Promise<Page> => (await pi.phone(who)).watch("oppi.place.page", `${place}/setting/${id}`).until(is);

const stand = (over: Partial<Texts> = {}): Texts => ({ ...pi.kinds, settings: changing(false), webPages: () => false, local: () => ({ home: pi.server.home, dataDir: pi.server.dataDir }), ...over });
/** The first that page `name` tells `who`, with `over` in place of what Roam has. */
async function firstOf(who: PagePerson, name: string, over: Partial<Texts>): Promise<Page> {
  class Told extends Error {}
  let first: JsonRecord | undefined;
  await pi.as(who, async (ctx) => {
    for (let tries = 0; first === undefined && tries < 10; tries += 1)
      await settingsScreen(name, stand(over))!(ctx, (value) => {
        first = value;
        throw new Told();
      }, tries).catch((error: unknown) => {
        if (!(error instanceof Told)) throw error;
      });
  });
  return first as unknown as Page;
}

before(async () => {
  pi = await roam("recipes", "plants", "hives");
  ann = await owner(pi.server, context);
  folder = realpathSync(mkdtempSync(join(tmpdir(), "oppi-orchard-")));
  const glass = join(folder, "glass");
  write(join(folder, "AGENTS.md"), "# Orchard\n\nWater early.\n");
  write(join(glass, ".env"), `KEY=${SECRETS.query}\n`);
  symlinkSync(join(glass, ".env"), join(glass, "AGENTS.md"));
  write(join(glass, ".pi/skills/prune/SKILL.md"), skill("prune", `Prune a tree. The key is ${SECRETS.argument}`, "Cut above a bud."));
  write(join(glass, ".pi/skills/nothing/SKILL.md"), "No description.\n");
  write(join(glass, ".pi/skills/water/SKILL.md"), skill("water", "Water the beds.", "Ten litres."));
  write(join(pi.server.home, ".config/pi/skills/water/SKILL.md"), skill("water", "Water anything.", "Some."));
  write(join(pi.server.home, ".config/pi/skills/weigh/SKILL.md"), skill("weigh", "Weigh the harvest.", "In crates."));
  write(join(glass, ".pi/prompts/review.md"), "---\ndescription: Look over a part\nargument-hint: <part>\n---\nLook over $1");
  started = join(folder, "pump-started");
  const program = join(folder, SECRETS.folder, "pump.sh");
  write(program, `#!/bin/sh\ntouch '${started}'\nsleep 30\n`);
  chmodSync(program, 0o755);

  [global = ""] = (await pi.as(ann, placesNow)).keys();
  orchard = await project("Orchard", GLOBAL, folder);
  greenhouse = await project("Greenhouse", orchard, glass);
  shop = await project("Shop", GLOBAL, pi.server.home);
  await thing(INSTRUCTIONS, "House rules", GLOBAL, { text: "Be brief." });
  await thing(INSTRUCTIONS, "Old rules", GLOBAL, { text: "Be long." });
  await thing(INSTRUCTIONS, "Tree names", orchard, { text: "Say which tree." });
  await thing(INSTRUCTIONS, "Glass", greenhouse, { text: "Close the vents at night." });
  await thing(CODING, "Orchard's coding tools", orchard, { disabled: ["bash"] });
  await thing(SERVER, "Weather", GLOBAL, { transport: { kind: "http", url: `http://${SECRETS.login}@127.0.0.1:9/mcp/${SECRETS.path}?key=${SECRETS.query}` } });
  await thing(SERVER, "Pump", greenhouse, { transport: { kind: "stdio", command: program, args: ["--key", SECRETS.argument] } });
  await thing("acme.hives.hive", "Hive", GLOBAL);
  await thing("pi.markdown-documents.document", "Planting plan", orchard, { markdown: "# Plan" });
  await thing("pi.markdown-documents.document", "Vents", greenhouse, { markdown: "# Vents" });
  await pi.at(ann, greenhouse, (held, ctx) => held.hideThing({ thing: ids["Old rules"]!, shown: false }, ctx));
  ids.docs = await thingOf("pi.docs.tools", greenhouse);
  await pi.at(ann, greenhouse, (held, ctx) => held.hideThing({ thing: ids.docs!, shown: false }, ctx));
});
after(async () => {
  await pi.close();
  rmSync(folder, { recursive: true, force: true });
  assert.deepEqual(pi.errors(), []);
});

it("says of each setting whether it is on and where it is set: here, or in which place above", async () => {
  const page = await settings(ann, greenhouse);
  assert.deepEqual([page.title, page.note], ["Settings", "What agents here get, and where it is set. To change it, use Pi Roam on your computer."]);
  assert.deepEqual(page.sections.map(({ header }) => header), ["Instructions", "Skills", "Prompts", "Plugins", "MCP servers", "Tools", "Models and providers", "Other settings", "Things from above", "Who has access", "Disabled here", undefined]);
  assert.deepEqual(linesIn(page, "instructions"), ["Glass | On · Set here", "AGENTS.md | On · From the project's folder", "Tree names | On · From Orchard", "House rules | On · From Global", `AGENTS.md | On · From ${folder}`, "Folders for AGENTS.md files | On · From Global"]);
  assert.deepEqual(linesIn(page, "mcp"), ["Pump | On · Set here", "mcp.json | 1 of 2 on · From Global", "Weather | On · From Global"]);
  assert.deepEqual(linesIn(page, "models"), ["Hive | 1 model · From Global"]);
  // What is no more than a name here, and nothing agents get, stands behind one row, last.
  assert.deepEqual([linesIn(page, "rest"), linesIn(page, "other")], [["5 more from above | On your computer"], ["Session defaults | Set here"]]);
  const rest: Page = await (await pi.phone(ann)).watch("oppi.place.page", rowsIn(page, "rest")[0]!.push!).until(isRead);
  assert.deepEqual(linesIn(rest, "rest"), ["This device", "Backup", "Public address", "Radius", "Vault"].map((name) => `${name} | From Global · on your computer`));
  // What lives here stands on the project's own page.
  assert.deepEqual(linesIn(page, "above"), ["Planting plan | Document · From Orchard"]);
  assert.deepEqual([linesIn(page, "other")[0], rowsIn(page, "other")[0]!.push], ["Session defaults | Set here", `${greenhouse}/defaults`]);
});

it("doesn't show as in effect what a nearer one replaces, or what is disabled here", async () => {
  const [page, all] = [await settings(ann, greenhouse), await settings(ann, greenhouse, "/tools")];
  assert.deepEqual(linesIn(page, "tools").slice(0, 3), ["Oppi Notices | Off · From Global", "Oppi Phone | Off · From Global", "Orchard's coding tools | 3 of 4 on · From Orchard"]);
  const names = rowsIn(all, "tools").map(({ title }) => title);
  assert.ok(!names.includes("Coding tools") && !names.includes("Docs"), names.join());
  assert.deepEqual(linesIn(page, "off"), ["Docs | From Global", "Old rules | From Global"]);
  assert.ok(linesIn(await settings(ann, shop, "/tools"), "tools").includes("Coding tools | On · From Global"));
  // One set right there wins over the nearer of those above.
  const own = await thing(CODING, "Glass tools", greenhouse, { disabled: ["bash", "write", "edit", "read"] });
  assert.equal(linesIn(await settings(ann, greenhouse), "tools")[0], "Glass tools | Off · Set here");
  await pi.at(ann, greenhouse, (held, ctx) => held.removeThing({ thing: own }, ctx));
});

it("lists the skills and prompts agents get, one by one, and says why a file is left out", async () => {
  const page = await settings(ann, greenhouse);
  assert.deepEqual(linesIn(page, "skills"), [
    "prune | Prune a tree. The key is [REDACTED] / On · From the project's folder",
    "water | Water the beds. / On · From the project's folder",
    "weigh | Weigh the harvest. / On · From the home folder",
    "2 files left out",
    "Folders for skills | On · From Global",
  ]);
  assert.deepEqual(linesIn(page, "prompts"), ["/review | <part> · Look over a part / On · From the project's folder", "Folders for prompts | On · From Global"]);
  const all = await settings(ann, greenhouse, "/skills");
  assert.deepEqual([rowsIn(all, "skills").length, rowsIn(all, "left").map(({ title, subtitle }) => [title, subtitle?.split("\n")[0]])], [3, [["nothing", "It has no description"], ["water", `Its name is taken by ${join(folder, "glass/.pi/skills/water/SKILL.md")}`]]]);
  // Without the project's own, the home folder's of the same name counts.
  const own = await thing("pi.prompt.skills", "Skills", greenhouse, { project: false });
  const less = await settings(ann, greenhouse);
  assert.deepEqual(linesIn(less, "skills"), ["water | Water anything. / On · From the home folder", "weigh | Weigh the harvest. / On · From the home folder", "Folders for skills | 1 of 2 on · Set here"]);
  await pi.at(ann, greenhouse, (held, ctx) => held.removeThing({ thing: own }, ctx));
});

it("opens the text of instructions, skills, prompts and AGENTS.md files in the app's reader, and follows it", async () => {
  const phone = await pi.phone(ann);
  const page = await settings(ann, orchard);
  const said = (item: string, who = ann) => pi.as(who, async (ctx) => {
    const content = await textContent(item, stand(), ctx);
    return content?.kind === "bytes" ? Buffer.from(await content.read(0, 10_000, ctx)).toString() : undefined;
  });
  const row = (section: string, title: string, at = page) => rowsIn(at, section).find((each) => each.title === title)!;
  const rules = row("instructions", "House rules");
  assert.deepEqual([rules.place, rules.push], [orchard, undefined]);
  const reader = phone.watch("oppi.item", rules.placeItem!);
  const first = await reader.until(({ show }) => show === "file");
  assert.deepEqual([first.title, first.name, first.bytes, await said(rules.placeItem!)], ["House rules", "House rules.md", 9, "Be brief."]);
  // The page says of each such text that it takes no pin, and of a thing of Roam's nothing.
  for (const [part, title] of [["instructions", "House rules"], ["instructions", "AGENTS.md"], ["skills", "weigh"], ["prompts", "/review"]] as const)
    for (const draws of [["file"], []]) await phone.watch("oppi.item", row(part, title, await settings(ann, greenhouse)).placeItem!, draws).until(({ show, pinnable }) => show && pinnable === false);
  await phone.watch("oppi.item", ids["Planting plan"]!).until((value) => value.show && !("pinnable" in value));
  await pi.as(ann, async (ctx) => {
    const kind = pi.kinds.kinds.value.get(INSTRUCTIONS as never)!.value;
    const held = withTicks((await ctx.get(kind.contract, { workspace: orchard, thing: ids["House rules"] } as never)) as never, "edit" as never) as unknown as { set(args: object, ctx: object): Promise<unknown> };
    await held.set({ text: "Be very brief." }, ctx);
  });
  await reader.until(({ rev, bytes }) => rev !== first.rev && bytes === 14);
  assert.equal(await said(row("instructions", "AGENTS.md").placeItem!), "# Orchard\n\nWater early.\n");
  const inside = await settings(ann, greenhouse);
  assert.match((await said(row("skills", "weigh", inside).placeItem!))!, /^In crates\.\n$/);
  assert.match((await said(row("prompts", "/review", inside).placeItem!))!, /^Look over \$1$/);
  // A file that names a list's file by a link to one with keys.
  const linked = row("instructions", "AGENTS.md", inside).placeItem!;
  assert.equal(await said(linked), undefined);
  const shown = await phone.watch("oppi.item", linked).until(({ show }) => show);
  assert.deepEqual([shown.show, shown.message], ["elsewhere", "This file holds credentials, so it isn't shown here."]);
  // No path, and nothing else that a list doesn't have at that moment.
  for (const item of [`skill.${orchard}.AAAAAAAAAAAAAAAA`, `text.${orchard}.${ids["Planting plan"]}`, `text.${orchard}.${ids.Weather}`, `skill.${orchard}`, `agents.x.y`])
    await phone.watch("oppi.item", item).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("shows a setting's switches in Roam's words, its limits, and where it is set", async () => {
  const page = await setting(ann, greenhouse, ids["Orchard's coding tools"]!);
  assert.equal(page.title, "Orchard's coding tools");
  assert.deepEqual(linesIn(page, "setting"), ["State | 3 of 4 on", "Set in | Orchard"]);
  assert.deepEqual(linesIn(page, "switches"), ["Read files | On", "Write files | On", "Edit files | On", "Run commands | Off", "Agents pick their own tools | On"]);
  assert.deepEqual(linesIn(page, "limits"), ["Lines | 2,000", "Size | 50 KB"]);
  // One that doesn't count here has no page here.
  const phone = await pi.phone(ann);
  for (const id of [ids.docs!, await thingOf(CODING, shop), "nothing"]) await phone.watch("oppi.place.page", `${greenhouse}/setting/${id}`).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  const hive = await setting(ann, greenhouse, ids.Hive!);
  assert.deepEqual([linesIn(hive, "setting"), linesIn(hive, "models")], [["State | Signed in with an API key", "Set in | Global", "Provider | Hive"], ["honey"]]);
});

it("connects to an MCP server only once its own page is open, and shows no more of its address than the host", async () => {
  await settings(ann, greenhouse);
  await settings(ann, greenhouse, "/mcp");
  assert.equal(existsSync(started), false);
  const pump = await setting(ann, greenhouse, ids.Pump!, (page) => isRead(page) && existsSync(started));
  assert.deepEqual(linesIn(pump, "setting").slice(1), ["Set in | This project", "Program | pump.sh"]);
  const weather = await setting(ann, greenhouse, ids.Weather!, (page) => linesIn(page, "setting")[0] === "State | Can't connect");
  assert.deepEqual(linesIn(weather, "setting"), ["State | Can't connect", "Set in | Global", "Address | http://127.0.0.1:9"]);
});

it("connects to another machine only where somebody asked to see its files", async (t) => {
  // A computer that takes every call and hangs up.
  let calls = 0;
  const attic = createServer((socket) => {
    calls += 1;
    socket.destroy();
  });
  await new Promise<void>((resolve) => attic.listen(0, "127.0.0.1", resolve));
  // Also when a check fails: a listener left open keeps the test process running for good.
  t.after(() => attic.close());
  const { port } = attic.address() as { port: number };
  const yard = await project("Yard", orchard, pi.server.home);
  const machine = await thing("pi.ssh.host", "Attic", GLOBAL, {
    address: { host: "127.0.0.1", port, user: "ann" },
    hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"],
    signIn: { kind: "system" },
  });
  t.after(() => pi.at(ann, GLOBAL, (held, ctx) => held.removeThing({ thing: machine }, ctx)));
  const phone = await pi.phone(ann);
  const defaults = await thingOf(SessionDefaultsKind.name, yard);
  await pi.as(ann, async (ctx) => {
    const held = withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace: yard as never, thing: defaults as never }), "edit")!;
    await held.setFields({ location: { kind: "scratch", machine: machine as never } }, ctx);
  });
  const settle = () => new Promise((resolve) => setTimeout(resolve, 1500));
  await settle();
  calls = 0;
  const page: Page = await phone.watch("oppi.place.page", `${yard}/settings`).until(isRead);
  await settle();
  assert.equal(calls, 0);
  const rows = ["instructions", "skills", "prompts"].map((part) => rowsIn(page, part).filter(({ push }) => push === `${yard}/settings/${part}`));
  assert.deepEqual(rows.map((found) => found.map(({ title, subtitle }) => [title, subtitle])), [[["AGENTS.md files on Attic", "Open to look"]], [["Skills on Attic", "Open to look"]], [["Prompts on Attic", "Open to look"]]]);
  assert.deepEqual(linesIn(page, "instructions").slice(0, 2), ["Tree names | On · From Orchard", "House rules | On · From Global"]);
  assert.equal(page.sections.find(({ id }) => id === "skills")?.footer, "Looking connects to Attic.");
  await phone.watch("oppi.place.page", `${yard}/settings/skills`).until((value: Page) => linesIn(value, "skills").includes("The skills couldn't be read."));
  assert.ok(calls > 0);
  // A text that is there while its computer isn't.
  const reader = phone.watch("oppi.item", `skill.${yard}.AAAAAAAAAAAAAAAA`);
  assert.deepEqual(await reader.until(({ show }) => show), { title: "Skill", pinnable: false, show: "elsewhere", message: "It can't be read now." });
});

/** `real`, but `get` answers what `other` does where that gives something. */
const instead = (real: Ctx, other: (kind: unknown, args: never, options: never) => Promise<unknown> | undefined): Ctx =>
  new Proxy(real, {
    get(target, name) {
      if (name === "get") return (kind: never, args: never, options: never) => other(kind, args, options) ?? target.get(kind, args, options);
      const value = Reflect.get(target, name, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });

// Made up in both: only one version is served by the Pi Roam this runs on.
for (const version of [1, 2] as const)
  it(`keeps an open text while its computer is away, and ends it once the file is gone: lists in version ${version}`, async (t) => {
    const path = join(folder, "glass/.pi/skills/prune/SKILL.md");
    const item = rowsIn(await settings(ann, greenhouse), "skills").find(({ title }) => title === "prune")!.placeItem!;
    const skill = { name: "prune", description: "Prune", path, source: "project", disableModelInvocation: false };
    const status = changing("found");
    const skills = changing({ rows: [{ position: 0, ...skill }] });
    const looked = changing<object>({ kind: "found", skills: [skill], skipped: [] });
    const lists = { 1: { status, skills, skipped: changing({ rows: [] }) }, 2: { looked } }[version];
    const show = (kind: string, rows: readonly (typeof skill)[]) => {
      if (version === 2) return looked.set(kind === "found" ? { kind, skills: rows, skipped: [] } : { kind });
      skills.value = { rows: rows.map((row, position) => ({ position, ...row })) };
      status.set(kind);
    };
    const told: JsonRecord[] = [];
    const next = async (count: number) => {
      for (const end = Date.now() + 5_000; told.length < count; await new Promise((resolve) => setTimeout(resolve, 20))) assert.ok(Date.now() < end, JSON.stringify(told));
      return told.at(-1)!;
    };
    const running = pi.as(ann, async (real) => {
      // The other version is never answered: the page doesn't wait for it.
      const ctx = instead(real as Ctx, (kind) => (kind === SkillsLists[version] ? Promise.resolve({ ...lists, release: () => {} }) : kind === SkillsLists[version === 1 ? 2 : 1] ? new Promise(() => {}) : undefined));
      // Anew each time it ends, as the phone's socket has it.
      for (;;) await textPage(item, ["file"], stand())!(ctx, (value) => void told.push(value), 0);
    });
    // Its made-up values never end by themselves, and the Pi waits for the page when it is closed.
    t.after(() => (version === 1 ? status : looked).fail(new Error("the test is over")));
    const ended = running.then(() => "over", (error: unknown) => (isGone(error) ? "gone" : String(error)));
    assert.equal((await next(1)).show, "file");
    show("failed", []);
    assert.deepEqual(await next(2), { title: "prune", pinnable: false, show: "elsewhere", message: "It can't be read now." });
    show("found", [skill]);
    assert.equal((await next(3)).show, "file");
    show("found", []);
    assert.equal(await ended, "gone");
  });

it("says that skills, prompts and AGENTS.md files couldn't be read where Roam gives them in no version known here, and shows the rest", async () => {
  // Held for real: Roam lets a version it doesn't serve wait.
  const unknown = plugin("pi.prompt").remote("skills-list", { version: 99, params: {}, hostAddress: () => Server(), admission: obj({}), state: {} });
  const known: unknown[] = [SkillsLists, TemplatesLists, AgentsFilesLists].flatMap((lists) => [lists[1], lists[2]]);
  class Told extends Error {}
  let page: Page | undefined;
  await pi.as(ann, async (real) => {
    const ctx = instead(real as Ctx, (kind, _args, options) => (known.includes(kind) ? real.get(unknown, {}, options) : undefined));
    await assert.rejects(ctx.get(unknown, {}, { readyTimeout: 100 }), (error) => isChordError(error, "contract_mismatch"));
    await settingsScreen(`${greenhouse}/settings`, stand())!(ctx, (value) => {
      page = value as unknown as Page;
      if (isRead(page)) throw new Told();
    }, 0).catch((error: unknown) => {
      if (!(error instanceof Told)) throw error;
    });
  });
  for (const [part, files] of [["instructions", "AGENTS.md files"], ["skills", "skills"], ["prompts", "prompt templates"]] as const) assert.ok(linesIn(page!, part).includes(`The ${files} couldn't be read.`), JSON.stringify(page));
  assert.ok(linesIn(page!, "instructions").some((line) => line.startsWith("House rules")));
});

it("asks again a few seconds after Roam gave no list, and shows it on the open page", async () => {
  class Told extends Error {}
  const unserved = plugin("pi.prompt").remote("skills-list", { version: 99, params: {}, hostAddress: () => Server(), admission: obj({}), state: {} });
  let asked = 0;
  const seen: string[][] = [];
  await pi.as(ann, async (real) => {
    // Neither version at first, as while a Pi is still starting.
    const ctx = instead(real as Ctx, (kind) => ((kind === SkillsLists[1] || kind === SkillsLists[2]) && (asked += 1) <= 2 ? real.get(unserved, {}, { readyTimeout: 50 }) : undefined));
    for (let run = 0; run < 3; run += 1)
      await settingsScreen(`${greenhouse}/settings/skills`, stand())!(ctx, (value) => {
        seen.push(linesIn(value as unknown as Page, "skills"));
        if (seen.at(-1)!.some((line) => line.startsWith("prune"))) throw new Told();
      }, run).catch((error: unknown) => {
        if (!(error instanceof Told)) throw error;
        run = 3;
      });
  });
  assert.ok(seen[0]?.includes("The skills couldn't be read."), JSON.stringify(seen));
  assert.ok(seen.at(-1)?.some((line) => line.startsWith("prune")), JSON.stringify(seen));
});

it("takes the version that is served, whatever is wrong with the other", async () => {
  const late = <T>(work: () => T) => new Promise<void>((resolve) => setTimeout(resolve, 20)).then(work);
  const no = (code: string) => () => Promise.reject(Object.assign(new Error(code), { code }));
  assert.equal(await served([no("broken")(), late(() => "one")]), "one");
  assert.equal(await served([late(() => "two"), new Promise<string>(() => {})]), "two");
  await assert.rejects(served([no("broken")(), late(no("other"))]), /broken/);
});

it("names the folder above a project's that a skill comes from", async (t) => {
  // A folder of its own: all is there before anybody looks.
  const vineyard = realpathSync(mkdtempSync(join(tmpdir(), "oppi-vineyard-")));
  t.after(() => rmSync(vineyard, { recursive: true, force: true }));
  execFileSync("git", ["init", "-q", vineyard]);
  write(join(vineyard, ".agents/skills/graft/SKILL.md"), skill("graft", "Graft a branch.", "Bind it."));
  write(join(vineyard, "rows/.agents/skills/mist/SKILL.md"), skill("mist", "Mist the leaves.", "Early."));
  const lines = linesIn(await settings(ann, await project("Vineyard", GLOBAL, join(vineyard, "rows")), "/skills"), "skills");
  // Those of the project itself stand first.
  assert.deepEqual(lines.slice(0, 1), ["mist | Mist the leaves. / On · From the project's folder"]);
  assert.ok(lines.includes(`graft | Graft a branch. / On · From ${vineyard}`), lines.join("\n"));
});

it("says that a plugin's state it doesn't know needs a look", () => {
  assert.deepEqual(stateOf({ state: { kind: "asleep" } } as never), ["Look at it on your computer", true]);
  assert.deepEqual(stateOf({ state: { kind: "loaded" } } as never), ["On"]);
});

it("cuts the login and the query from every address in people's words", () => {
  for (const [said, shown] of [
    ["Look at https://t0ken@bed.example/a and wss://ann:pear@bed.example:81?secret=abc now", "Look at https://bed.example/a and wss://bed.example:81 now"],
    ["(https://bed.example/x?secret=(abc)&b=1)", "(https://bed.example/x"],
    ["https://ann:pe/a?r@bed.example/x", "https://bed.example/x"],
    ["https://bed.example/x#token=abc", "https://bed.example/x"],
    ["https://bed.example/@ann, or mail ann@bed.example?", "https://bed.example/@ann, or mail ann@bed.example?"],
  ] as const)
    assert.equal(plain(said), shown);
});

it("lets no secret through, whatever field holds it", async () => {
  const phone = await pi.phone(ann, { webPages: changing(true) });
  const plain = await pi.phone(ann);
  await thing(SERVER, `https://${SECRETS.login}@weather.example/?token=${SECRETS.query}`, orchard, { transport: { kind: "http", url: "http://127.0.0.1:9/" } });
  for (const held of [phone, plain])
    for (const place of [global, orchard, greenhouse]) {
      const read = async (name: string): Promise<Page> => {
        const page = held.watch("oppi.place.page", name);
        const value = await page.until(isRead);
        page.end();
        return value;
      };
      const { sections } = await read(`${place}/settings`);
      const lists = await Promise.all(sections.flatMap(({ id }) => (["off", "access"].includes(id) ? [] : [read(`${place}/settings/${id}`)])));
      for (const { push } of lists.flatMap((list) => list.sections.flatMap(({ rows }) => rows))) if (push?.includes("/setting/")) await read(push);
    }
  await setting(ann, greenhouse, ids.Weather!, (page) => linesIn(page, "setting")[0] === "State | Can't connect");
  const sent = JSON.stringify([...phone.frames, ...plain.frames]);
  assert.ok(sent.includes("weather.example"));
  for (const secret of [...Object.values(SECRETS), "pear-tree-9"]) assert.ok(!sent.includes(secret), secret);
  assert.deepEqual(reachOf({ kind: "http", url: "https://key@mcp.example:8443/a/b?c=d#e" })?.slice(0, 2), ["Address", "https://mcp.example:8443"]);
  assert.deepEqual(reachOf({ kind: "stdio", command: "/opt/tools/npx", args: ["x"] })?.slice(0, 2), ["Program", "npx"]);
  for (const odd of [undefined, null, {}, { kind: "http", url: "no address" }, { kind: "stdio", command: "KEY=1 run" }, { kind: "stdio", command: `/x/${SECRETS.argument}` }, { kind: "socket", url: "https://a.example" }]) assert.equal(reachOf(odd), undefined);
});

it("shows somebody else what Roam shows them, and nothing to who has no role there", async () => {
  const bob = await person(pi.server, { name: "Bob", in: [greenhouse as never], role: "viewer" }, context);
  const page = await settings(bob, greenhouse);
  // Plugins are the owners' alone. What is disabled here is told to who may enable it.
  assert.deepEqual(page.sections.map(({ id }) => id).filter((id) => ["plugins", "off"].includes(id)), []);
  // Nor does Roam look into a project's folder for who may only see the computer: its page says the same.
  assert.deepEqual(linesIn(page, "instructions"), ["Glass | On · Set here", "Tree names | On · From Orchard", "House rules | On · From Global", "The AGENTS.md files couldn't be read.", "Folders for AGENTS.md files | On · From Global"]);
  const pump = await setting(bob, greenhouse, ids.Pump!);
  assert.deepEqual(linesIn(pump, "setting").map((line) => line.split(" | ")[0]), ["State", "Set in"]);
  const phone = await pi.phone(bob);
  for (const [entry, name] of [["oppi.place.page", `${orchard}/settings`], ["oppi.place.page", `${orchard}/setting/${ids["Tree names"]}`], ["oppi.place.page", `${greenhouse}/settings/plugins`], ["oppi.place.page", `${shop}/settings`], ["oppi.item", `skill.${orchard}.AAAAAAAAAAAAAAAA`]] as const)
    await phone.watch(entry, name).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  const eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "viewer" }, context);
  const glass = `text.${greenhouse}.${ids.Glass}`;
  assert.equal(await pi.as(eve, (ctx) => textContent(glass, stand(), ctx)), undefined);
  assert.equal(await pi.as(eve, (ctx) => textContent(`text.${shop}.${ids.Glass}`, stand(), ctx)), undefined);
  await (await pi.phone(eve)).watch("oppi.item", glass).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("falls back to a setting's name once its kind has another shape", async () => {
  const table = pi.kinds.kinds.value;
  const changed = (name: string, change: (kind: Kind) => object) => {
    const item = table.get(name as never)!;
    const kinds = new Map([...table, [name, { ...item, value: { ...item.value, ...change(item.value) } }]]);
    return { kinds: { value: kinds, watch: pi.kinds.kinds.watch.bind(pi.kinds.kinds) } } as unknown as Partial<Texts>;
  };
  const more = changed(CODING, ({ input }) => ({ input: { ...input, properties: { ...(input as { properties: object }).properties, network: {} } } }));
  const row = rowsIn(await firstOf(ann, `${greenhouse}/settings/tools`, more), "tools").find(({ title }) => title === "Orchard's coding tools")!;
  assert.deepEqual([row.subtitle, row.placeItem, row.push], ["Coding tools · From Orchard · on your computer", ids["Orchard's coding tools"], undefined]);
  assert.deepEqual(linesIn(await firstOf(ann, `${greenhouse}/setting/${ids["Orchard's coding tools"]}`, more), "setting"), ["Set in | Orchard", "Open it in Pi Roam on your computer."]);
  // Another thing altogether under a name these words know: none of its values is taken for one of them.
  const recipe = table.get("acme.recipes.recipe" as never)!.value.contract;
  const other = await firstOf(ann, `${greenhouse}/settings`, changed(SERVER, () => ({ contract: recipe })));
  assert.deepEqual(linesIn(other, "mcp").slice(0, 1), ["Pump | MCP server · Set here · on your computer"]);
  // With Roam's own pages, the same row opens one, as it did before.
  const web = rowsIn(await firstOf(ann, `${greenhouse}/settings/tools`, { ...more, webPages: () => true }), "tools").find(({ title }) => title === "Orchard's coding tools")!;
  assert.equal(web.subtitle, "Coding tools · From Orchard");
});

it("leads to Roam's own page of a setting where those may show", async () => {
  const web = { webPages: changing(true) };
  const page = await settings(ann, greenhouse, "", web);
  assert.equal(page.note, "What agents here get, and where it is set. To change it, use Pi Roam.");
  const rules = rowsIn(page, "instructions").find(({ title }) => title === "House rules")!;
  assert.equal(rules.push, `${greenhouse}/setting/${ids["House rules"]}`);
  const phone = await pi.phone(ann, web);
  const own: Page = await phone.watch("oppi.place.page", rules.push!).until(isRead);
  assert.deepEqual([rowsIn(own, "text")[0]?.placeItem, rowsIn(own, "roam")[0]?.placeItem], [`text.${greenhouse}.${ids["House rules"]}`, ids["House rules"]]);
  await phone.watch("oppi.item", ids["House rules"]!).until(({ show }) => show === "dressed");
  assert.deepEqual(linesIn(page, "rest"), ["5 more from above"]);
  // An app that draws no such page is told it is on the computer, and gets no way there.
  const older: Page = await phone.watch("oppi.place.page", `${greenhouse}/settings`, ["file", "page"]).until(isRead);
  assert.equal(older.note, "What agents here get, and where it is set. To change it, use Pi Roam on your computer.");
  assert.deepEqual(linesIn(older, "rest"), ["5 more from above | On your computer"]);
  const olderOwn: Page = await phone.watch("oppi.place.page", rules.push!, ["file", "page"]).until(isRead);
  assert.deepEqual(rowsIn(olderOwn, "roam"), []);
});

it("follows changes while it is open", async () => {
  const phone = await pi.phone(ann);
  const page = phone.watch("oppi.place.page", `${shop}/settings`);
  await page.until((value: Page) => isRead(value) && !linesIn(value, "instructions").some((line) => line.startsWith("Till")));
  const till = await thing(INSTRUCTIONS, "Till", shop, { text: "Count twice." });
  await page.until((value: Page) => linesIn(value, "instructions")[0] === "Till | On · Set here");
  await pi.at(ann, shop, (held, ctx) => held.renameThing({ thing: till, name: "The till" }, ctx));
  await page.until((value: Page) => linesIn(value, "instructions")[0] === "The till | On · Set here");
  const tool = await thing(CODING, "Shop tools", shop, { disabled: [] });
  await page.until((value: Page) => linesIn(value, "tools")[0] === "Shop tools | On · Set here");
  await pi.as(ann, async (ctx) => {
    const held = withTicks(await ctx.get(CodingToolsKind.contract, { workspace: shop as never, thing: tool as never }), "edit")!;
    await held.switchTool({ tool: "bash", on: false }, ctx);
  });
  await page.until((value: Page) => linesIn(value, "tools")[0] === "Shop tools | 3 of 4 on · Set here");
  const sell = join(pi.server.home, ".pi/skills/sell/SKILL.md");
  write(sell, skill("sell", "Sell the pears.", "By weight."));
  changed(sell);
  await page.until((value: Page) => linesIn(value, "skills").includes("sell | Sell the pears. / On · From the project's folder"));
  await pi.at(ann, shop, (held, ctx) => held.removeThing({ thing: tool }, ctx));
  await page.until((value: Page) => !linesIn(value, "tools").some((line) => line.startsWith("Shop tools")));
  // Between one state and the next it said nothing else.
  assert.ok(page.frames().every(({ type }) => type === "value"));
});

it("counts long lists and gives them whole, in parts", async () => {
  const farm = await project("Farm", GLOBAL, pi.server.home);
  await Promise.all(Array.from({ length: 103 }, (_, at) => thing(INSTRUCTIONS, `Rule ${String(at).padStart(3, "0")}`, farm, { text: "x" })));
  const page = await settings(ann, farm);
  assert.deepEqual(linesIn(page, "instructions").slice(0, 5), ["Rule 000 | On · Set here", "Rule 001 | On · Set here", "Rule 002 | On · Set here", "Rule 003 | On · Set here", `All ${103 + 2} instructions`]);
  const all = await settings(ann, farm, "/instructions");
  const [section] = all.sections as unknown as { rows: Row[]; more: { page: string } }[];
  assert.deepEqual([section!.rows.length, section!.more.page], [100, `${farm}/settings/instructions/100`]);
  assert.equal(rowsIn(await settings(ann, farm, "/instructions/100"), "instructions").length, 5);
  assert.equal(settingsScreen(`${farm}/settings/secrets`, stand()), undefined);
  assert.equal(settingsScreen(`${farm}/settings/skills/-1`, stand()), undefined);
});

it("names plugins with their version and state, to an owner", async () => {
  const page = await settings(ann, shop);
  assert.deepEqual(linesIn(page, "plugins").slice(0, 1), ["Hives | On · 0.1.0"]);
  const all = await settings(ann, shop, "/plugins");
  const about: Page = await (await pi.phone(ann)).watch("oppi.place.page", rowsIn(all, "plugins")[0]!.push!).until(isRead);
  assert.deepEqual(linesIn(about, "plugin"), ["State | On", "Version | 0.1.0", "From | Yours, in a folder"]);
});

it("calls each of Roam's kinds and switches as Roam's own page does", () => {
  const catalogs = [agentToAgent, backup, contextTools, control, docs, harness, mcp, modelTools, ports, prompt, subagents, terminals, tools, vcs] as unknown as { namespace: string; translations: { messages: Record<string, unknown> }[] }[];
  const words = new Map(catalogs.map(({ namespace, translations }) => [namespace, new Set(Object.values(translations[0]!.messages))]));
  const shared = words.get("pi.harness")!;
  let checked = 0;
  for (const { value: kind } of pi.kinds.kinds.value.values()) {
    const roams = words.get(kind.name.slice(0, kind.name.lastIndexOf(".")));
    const { title, part } = titled(kind.name);
    if (roams === undefined || part === undefined) continue;
    assert.ok(roams.has(title), `${kind.name}: ${title}`);
    const fields = switchFields(kind.name);
    if (fields === undefined) continue;
    const { properties } = kind.input as { properties: Record<string, { type?: string }> };
    const values = Object.fromEntries(fields.map((name) => [name, name === "disabled" ? [] : properties[name]?.type === "integer" ? 1024 : true]));
    const found = switchesOf(kind, values);
    assert.ok(found, `${kind.name} has other fields now`);
    for (const { label } of [...found.switches, ...found.limits]) assert.ok(roams.has(label), `${kind.name}: ${label}`);
    if (found.pick) assert.ok(shared.has(found.pick.label));
    checked += 1;
  }
  assert.equal(checked, 16);
});

it("takes the nearest one the person is let in on, and none that is disabled", () => {
  const row = (thing: string, more: object = {}) => ({ thing, kind: "k", from: null, hidden: false, letIn: true, ...more }) as unknown as ManagedRow;
  const of = (...rows: ManagedRow[]) => {
    const { rows: counts, off } = inEffect(rows, () => true);
    return [counts.map(({ row, idle }) => `${row.thing}${idle ? " idle" : ""}`), off.map(({ thing }) => thing as string)];
  };
  assert.deepEqual(of(row("global", { from: "g" }), row("orchard", { from: "o" })), [["orchard"], []]);
  assert.deepEqual(of(row("global", { from: "g" }), row("own", { letIn: false })), [["global", "own idle"], []]);
  assert.deepEqual(of(row("global", { from: "g", hidden: true }), row("orchard", { from: "o", hidden: true })), [[], ["global", "orchard"]]);
  assert.deepEqual(of(row("global", { from: "g", letIn: false })), [[], []]);
});
