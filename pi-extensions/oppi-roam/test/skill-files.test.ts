// What a skill's SKILL.md links to beside it, on the phone: through the page that lists the project's skills, and from a
// chat whose message names the SKILL.md. The skill's folder is a link, as when one collection serves several agents.

import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { placesNow } from "../phone/places.ts";
import { NAMED_MAX } from "../phone/named.ts";
import { skillFolders, type Texts } from "../phone/project-settings.ts";
import { openSession } from "../phone/session.ts";
import { manyOrInSkill, namedOrInSkill, OUTSIDE_PROJECT, readFull } from "../phone/skill-files.ts";
import { changing, GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let mallory: PagePerson;
let dir: string;
let project: string;
/** Global: a place without a folder. */
let everywhere: string;
let chat: string;
/** Where the skill is listed: `.config/pi/skills/prune`, a link to `shared/prune`. */
let skill: string;

const write = (path: string, text: string) => {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
};
const own = () => {
  const local = () => ({ home: pi.server.home, dataDir: pi.server.dataDir });
  const texts: Texts = { ...pi.kinds, settings: changing(false), webPages: () => false, local };
  return { local: local(), skills: (ctx: Ctx, place: string) => skillFolders(ctx, place, texts) };
};
const request = (query: Record<string, string>) => ({ method: "GET", path: "", params: {}, query: new URLSearchParams(query), headers: new Headers() }) as unknown as HttpRequest;
const names = (path: string, { place = project, session = "", who = ann } = {}) =>
  pi.as(who, async (ctx) => {
    const { status, value } = (await namedOrInSkill(request({ path, ...(session ? { sessionId: session } : {}) }), ctx as Ctx, place as never, own())) as unknown as { status?: number; value: JsonRecord };
    return status === undefined ? value : { status, ...value };
  });
const reads = (path: string, from: Record<string, string> = { origin: "workspace", workspaceId: project }, who = ann) =>
  pi.as(who, async (ctx) => {
    const answer = (await readFull(request({ ...from, path }), pi.server.port, ctx as Ctx, own())) as HttpResponse & { status?: number; value?: JsonRecord; headers?: object };
    if (answer.kind !== "bytes") return `${answer.status} ${answer.value?.error}`;
    assert.equal("ETag" in (answer.headers ?? {}), false, "it is to read, not to change");
    return Buffer.from(await answer.read(0, answer.size!, ctx as Ctx)).toString();
  });
/** What the app marks: which of `paths` name something. */
const marks = (paths: string[], { place = project, session = "", who = ann } = {}) =>
  pi.as(who, async (ctx) => {
    const json = async () => ({ paths: paths.map((path) => ({ path })), ...(session ? { sessionId: session } : {}) });
    const { status, value } = (await manyOrInSkill({ ...request({}), json } as HttpRequest, ctx as Ctx, place as never, own())) as unknown as { status?: number; value: JsonRecord };
    return status ?? value.kinds;
  });
const file = (path: string, origin = "workspace") => ({ matches: [{ origin, path, kind: "file" }] });
const [NOTHING, OUTSIDE] = [{ matches: [] }, { matches: [], outside: true }];

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  // A file is read as a phone's sign-in.
  const signIn = (who: PagePerson, subject: string) =>
    pi.as(ann, async (ctx) => ({ ...who, signIn: (await (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "oppi.mobile", subject, label: subject, kind: "device" }, ctx)).signIn }) as PagePerson);
  ann = await signIn(ann, "ann-phone");
  mallory = await signIn(await person(pi.server, { name: "Mallory", in: [], role: "viewer" }, context), "mallory-phone");
  dir = realpathSync(mkdtempSync(join(tmpdir(), "oppi-skill-files-")));
  const shared = join(dir, "shared");
  const said = (name: string) => `---\nname: ${name}\ndescription: ${name} the trees\n---\nSee [how](references/read-only.md).\n`;
  write(join(shared, "prune/SKILL.md"), said("prune"));
  write(join(shared, "prune/references/read-only.md"), "Look, don't cut.\n");
  write(join(shared, "prune/references/my file.md"), "Spaced.\n");
  write(join(shared, "prune/.env"), "KEY=made-up\n");
  write(join(shared, "prune/tokens.json"), "{}\n");
  write(join(shared, "graft/SKILL.md"), said("graft"));
  write(join(shared, "nobody.md"), "In no skill.\n");
  symlinkSync(join(shared, "nobody.md"), join(shared, "prune/leads-out.md"));
  const skills = join(realpathSync(pi.server.home), ".config/pi/skills");
  skill = join(skills, "prune");
  mkdirSync(skills, { recursive: true });
  symlinkSync(join(shared, "prune"), skill);
  symlinkSync(join(shared, "graft"), join(skills, "graft"));
  write(join(skills, "stray.md"), "No skill.\n");
  // Skills of a folder above the project: one is a link to the home folder.
  const above = join(dir, ".agents/skills");
  mkdirSync(above, { recursive: true });
  write(join(pi.server.home, "SKILL.md"), said("house"));
  write(join(pi.server.home, "letter.md"), "Dear Bob.\n");
  symlinkSync(realpathSync(pi.server.home), join(above, "house"));
  write(join(dir, "orchard/AGENTS.md"), "See [the plan](docs/plan.md).\n");
  write(join(dir, "orchard/docs/plan.md"), "Plan.\n");
  project = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: join(dir, "orchard") } }, ctx))).workspace;
  [everywhere = ""] = (await pi.as(ann, placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: everywhere as never, by: ann as never, script: ["Fine."], name: "Faux" }, context);
  chat = (await pi.at(ann, project, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Prune", input: { model: { provider, model: "faux-1", thinking: "off" } } }, ctx))).workspace;
  await pi.as(ann, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, chat)).feed, "send")?.submit({ parts: [`Read \`${skill}/SKILL.md\`.`], whenBusy: "followUp", requestId: "one" as never }, ctx)));
});
after(async () => {
  await pi.close();
  rmSync(dir, { recursive: true, force: true });
  assert.deepEqual(pi.errors(), []);
});

/** The page item of the text `title` in place `at`'s list `section`. */
const itemIn = async (section: string, title: string, at = project) => {
  const phone = await pi.phone(ann);
  const page = await phone.watch("oppi.place.page", `${at}/settings`).until((value) => JSON.stringify(value).includes(`"${title}"`));
  const { placeItem } = (page.sections as { id: string; rows: JsonRecord[] }[]).find(({ id }) => id === section)!.rows.find((row) => row.title === title)!;
  return phone.watch("oppi.item", String(placeItem)).until(({ show }) => show === "file");
};

it("says where a skill it shows is, and opens what is beside it, in a project and in Global", async () => {
  for (const place of [project, everywhere]) {
    const { path } = await itemIn("skills", "prune", place);
    assert.equal(path, join(skill, "SKILL.md"));
    const beside = join(dirname(String(path)), "references/read-only.md");
    assert.deepEqual(await names(beside, { place }), file(beside));
    assert.equal(await reads(beside, { origin: "workspace", workspaceId: place }), "Look, don't cut.\n");
  }
  assert.equal(await reads(join(skill, "references/my file.md")), "Spaced.\n");
  // "../graft/SKILL.md": another skill they see.
  assert.deepEqual(await names(join(skill, "../graft/SKILL.md")), file(join(dirname(skill), "graft/SKILL.md")));
  assert.deepEqual(await names(join(skill, "references/none.md")), NOTHING);
  assert.match(await reads(join(skill, "references/none.md")), /^404 /);
});

it("opens the project's file beside its AGENTS.md as the project's", async () => {
  const { path } = await itemIn("instructions", "AGENTS.md");
  const beside = join(dirname(String(path)), "docs/plan.md");
  assert.deepEqual(await names(beside), file("docs/plan.md"));
  // A picture there is read by the same path.
  const answer = await pi.as(ann, async (ctx) => (await readFull(request({ origin: "workspace", workspaceId: project, path: beside }), pi.server.port, ctx as Ctx, own()))!.kind);
  assert.equal(answer, "bytes");
});

it("opens it from a chat that names the skill", async () => {
  const beside = join(skill, "references/read-only.md");
  assert.deepEqual(await names(beside, { session: chat }), file(beside, "session"));
  assert.equal(await reads(beside, { origin: "session", sessionId: chat }), "Look, don't cut.\n");
});

it("marks as files the paths a tap opens, and no others", async () => {
  const beside = join(skill, "references/read-only.md");
  const others = [join(skill, "references/none.md"), join(skill, "references"), join(skill, "leads-out.md"), join(skill, ".env"), "/etc/hosts"];
  for (const where of [{}, { place: everywhere }]) assert.deepEqual(await marks([beside, ...others], where), ["file", ...others.map(() => "none")], JSON.stringify(where));
  // In a chat Ann, who has Use on the computer, opens any file by its full path.
  assert.deepEqual(await marks([beside, ...others], { session: chat }), ["file", "none", "none", "file", "none", "file"]);
  assert.deepEqual(await marks([beside, join(dir, "orchard/docs/plan.md"), "docs/plan.md"]), ["file", "file", "file"]);
  assert.equal(await marks([beside], { who: mallory }), 404);
  assert.equal(await marks([""]), 400);
  const noJson = { ...request({}), json: () => Promise.reject(new SyntaxError("no JSON")) } as unknown as HttpRequest;
  assert.equal(await pi.as(ann, async (ctx) => ((await manyOrInSkill(noJson, ctx as Ctx, project as never, own())) as { status?: number }).status), 400);
});

it("opens no home folder for a skill that is a link to it", async () => {
  await itemIn("skills", "house");
  const letter = join(dir, ".agents/skills/house/letter.md");
  assert.deepEqual(await names(letter), OUTSIDE);
  assert.match(await reads(letter), /^403 /);
  assert.deepEqual(await marks([letter]), ["none"]);
});

it("opens nothing else on the computer: no neighbour of a skill, no way out by a link, no secret, no folder", async () => {
  for (const session of ["", chat]) {
    const from: Record<string, string> = session ? { origin: "session", sessionId: session } : { origin: "workspace", workspaceId: project };
    // In a chat who has Use on the computer opens any file by its full path, a skill's or not.
    for (const path of session ? [] : [join(dirname(skill), "stray.md"), join(dirname(skill), "none.md"), join(dir, "shared/nobody.md"), join(dir, "shared/prune/references/read-only.md"), join(skill, "leads-out.md"), "/etc/hosts"]) {
      assert.deepEqual(await names(path, { session }), OUTSIDE, path);
      assert.match(await reads(path, from), /^403 /, path);
    }
    assert.deepEqual(await names(join(skill, "references"), { session }), OUTSIDE);
    for (const name of [".env", "tokens.json"]) {
      assert.equal((await names(join(skill, name), { session })).code, "credential_file");
      assert.match(await reads(join(skill, name), from), /^403 This file holds credentials/);
    }
  }
  // Longer than a phone reads from outside a project.
  write(join(dir, "shared/prune/big.bin"), "");
  truncateSync(join(dir, "shared/prune/big.bin"), NAMED_MAX + 1);
  assert.match(await reads(join(skill, "big.bin")), /^413 /);
  assert.equal(await reads("/etc/hosts"), `403 ${OUTSIDE_PROJECT}`);
  const beside = join(skill, "references/read-only.md");
  for (const session of ["", chat]) assert.equal((await names(beside, { session, who: mallory })).status, 404);
  assert.match(await reads(beside, undefined, mallory), /^404 /);
});
