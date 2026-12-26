// Who has access, on a place's Settings, in a real Pi Roam: Orchard with Greenhouse inside it, people, a group and
// sessions' agents, Private, somebody taken out, and invite links.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, compareNames, type Ctx, forbidden, Group, InviteLinks, type PiRoamPrincipal, RUNGS, ShareList, type ShareRow, until, withTicks, Workspace } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { picked } from "../phone/follow.ts";
import { placesNow } from "../phone/places.ts";
import { accessScreen } from "../phone/access.ts";
import { settingsScreen, type Texts } from "../phone/project-settings.ts";
import { changing, GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let ben: PagePerson;
let cleo: PagePerson;
let dora: PagePerson;
let global: string;
let orchard: string;
let greenhouse: string;
let packing: string;
/** Every address an invite link was given, and its id. */
const links: { url: string; invite: string }[] = [];

type Row = { readonly kind: string; readonly title?: string; readonly text?: string; readonly subtitle?: string; readonly push?: string };
type Page = { readonly title: string; readonly sections: readonly { readonly id: string; readonly header?: string; readonly rows: readonly Row[]; readonly more?: { readonly page?: string } }[] };
const place = async (name: string, inside: string, kind: string = Project.name) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input: kind === Project.name ? { folder: pi.server.home } : {} }, ctx))).workspace;
type Share = {
  setRole(args: object, ctx: Ctx): Promise<unknown>;
  setPrivate(args: { private: boolean }, ctx: Ctx): Promise<unknown>;
  makeGroup(args: { name: string }, ctx: Ctx): Promise<string>;
  invite(args: object, ctx: Ctx): Promise<{ url: string; invite: string }>;
};
const share = <T>(at: string, work: (held: Share, ctx: Ctx) => Promise<T>): Promise<T> =>
  pi.as(ann, async (ctx) => work(withTicks(await ctx.get(Workspace, { workspace: at as never }), "share") as unknown as Share, ctx));
const role = (at: string, party: object, rung: string) => share(at, (held, ctx) => held.setRole({ party, role: rung }, ctx));
const linesOf = (rows: readonly Row[] = []) => rows.map(({ title, text, subtitle }) => [title ?? text, subtitle].filter(Boolean).join(" | "));
const section = (page: Page, id: string) => page.sections?.find((each) => each.id === id);
const isRead = (page: Page) => Boolean(page.sections?.length) && !JSON.stringify(page).includes("Reading…");
const settings = async (who: PagePerson, at: string, is: (page: Page) => unknown = isRead): Promise<Page> => (await pi.phone(who)).watch("oppi.place.page", `${at}/settings`).until(is);
const access = async (who: PagePerson, at: string) => linesOf(section(await settings(who, at), "access")?.rows);

before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  await pi.as(ann, async (ctx) => {
    [global = ""] = (await placesNow(ctx as Ctx)).keys();
  });
  orchard = await place("Orchard", GLOBAL);
  greenhouse = await place("Greenhouse", orchard);
  ben = await person(pi.server, { name: "Ben", in: [orchard as never], role: "editor" }, context);
  cleo = await person(pi.server, { name: "Cleo", in: [greenhouse as never], role: "viewer" }, context);
  dora = await person(pi.server, { name: "Dora", in: [orchard as never], role: "participant" }, context);
  const pickers = await share(orchard, (held, ctx) => held.makeGroup({ name: "Pickers" }, ctx));
  await pi.as(ann, async (ctx) => {
    const group = withTicks(await ctx.get(Group, { group: pickers as never }), "change") as unknown as { addMember(args: object, ctx: Ctx): Promise<unknown> };
    await group.addMember({ person: cleo.person }, ctx as Ctx);
  });
  await role(orchard, { kind: "group", group: pickers }, "participant");
  packing = await place("Packing", orchard, SessionWorkspace.name);
  await role(greenhouse, { kind: "agent", session: packing }, "participant");
  // Dora has a role above, and none here.
  await role(greenhouse, { kind: "person", person: dora.person }, "none");
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

it("lists people, groups and sessions' agents with their role and where it is set", async () => {
  const page = await settings(ann, greenhouse);
  const ids = page.sections.map(({ id }) => id);
  assert.equal(section(page, "access")?.header, "Who has access");
  // Last, before what comes from above as a mere name.
  assert.deepEqual(ids.slice(-2), ["access", "rest"]);
  const lines = linesOf(section(page, "access")!.rows);
  assert.ok(lines.includes("Ben | Editor · From Orchard"), lines.join("\n"));
  assert.ok(lines.includes("Cleo | Viewer · Set here"));
  assert.ok(lines.includes("Pickers | Group · Participant · From Orchard"));
  assert.ok(lines.includes("Packing | A session's agents · Participant · Set here"));
  assert.ok(lines[0]!.endsWith("| Owner · From Global"));
  // Whoever has the role None here isn't among those who have access, in Roam's Share neither.
  assert.ok(!lines.some((line) => line.startsWith("Dora")));
  assert.ok((await access(ann, orchard)).includes("Dora | Participant · Set here"));
});

it("says the same of everybody as Roam's Share", async () => {
  const words: Record<string, string> = { admin: "Admin", editor: "Editor", participant: "Participant", viewer: "Viewer" };
  const titles: Record<string, string> = { [orchard]: "Orchard", [global]: "Global" };
  const lineOf = (row: ShareRow) =>
    `${row.name || "An agent"} | ${[row.party.kind === "group" ? "Group" : row.party.kind === "agent" ? "A session's agents" : "", row.owner ? "Owner" : words[row.role], row.from === null ? "Set here" : `From ${titles[row.from]}`].filter(Boolean).join(" · ")}`;
  for (const [who, at] of [[ann, global], [ann, orchard], [ann, greenhouse], [ben, orchard], [cleo, greenhouse]] as const) {
    const rows = await pi.as(who, async (ctx) => (await until((await ctx.get(ShareList, { workspace: at as never, thing: "" as never })).list, () => true, ctx)).rows);
    const agentsLast = (row: ShareRow) => Number(row.party.kind === "agent");
    const shared = [...rows].sort((a, b) => agentsLast(a) - agentsLast(b) || Number(b.owner) - Number(a.owner) || RUNGS.indexOf(b.role) - RUNGS.indexOf(a.role) || compareNames(a, b)).map(lineOf);
    assert.deepEqual(await access(who, at), shared);
  }
});

it("says what Private does, and follows it", async () => {
  const phone = await pi.phone(ann);
  const page = phone.watch("oppi.place.page", `${greenhouse}/settings`);
  await page.until((value: Page) => isRead(value) && linesOf(section(value, "access")?.rows).includes("Ben | Editor · From Orchard"));
  await share(greenhouse, (held, ctx) => held.setPrivate({ private: true }, ctx));
  const value: Page = await page.until((value: Page) => linesOf(section(value, "access")?.rows)[0]?.startsWith("Private"));
  const lines = linesOf(section(value, "access")!.rows);
  assert.equal(lines[0], "Private: roles from above stop here, except Admin. You still get in.");
  // Those who had their role from above are out; the owner and who has one here are not.
  assert.ok(!lines.some((line) => line.startsWith("Ben") || line.startsWith("Pickers")));
  assert.ok(lines.includes("Cleo | Viewer · Set here"));
  await share(greenhouse, (held, ctx) => held.setPrivate({ private: false }, ctx));
  await page.until((value: Page) => linesOf(section(value, "access")?.rows).includes("Ben | Editor · From Orchard"));
});

it("counts many people, and puts more than two sessions' agents behind one row", async () => {
  const farm = await place("Farm", GLOBAL);
  for (const name of ["Eli", "Fay", "Gus", "Hal", "Ida"]) await person(pi.server, { name, in: [farm as never], role: "viewer" }, context);
  for (const name of ["Sorting", "Washing", "Weighing"]) await role(farm, { kind: "agent", session: await place(name, orchard, SessionWorkspace.name) }, name === "Washing" ? "editor" : "viewer");
  const { rows } = section(await settings(ann, farm), "access")!;
  assert.deepEqual(linesOf(rows).slice(1), ["Eli | Viewer · Set here", "Fay | Viewer · Set here", "Gus | Viewer · Set here", "All 6 people and groups", "Agents of 3 sessions | Editor, Viewer"]);
  const phone = await pi.phone(ann);
  const people: Page = await phone.watch("oppi.place.page", rows[4]!.push!).until((value: Page) => value.sections);
  assert.deepEqual([people.title, people.sections[0]!.rows.length], ["Who has access", 6]);
  const agents: Page = await phone.watch("oppi.place.page", rows[5]!.push!).until((value: Page) => value.sections);
  assert.deepEqual([agents.title, linesOf(agents.sections[0]!.rows)], ["Sessions' agents", ["Washing | Editor · Set here", "Sorting | Viewer · Set here", "Weighing | Viewer · Set here"]]);
  await phone.watch("oppi.place.page", `${farm}/access/x`).until((_value, frame) => frame.reason === "gone");
});

it("tells of open invite links only that there are some and until when, to who may see them", async () => {
  const day = 24 * 60 * 60 * 1000;
  const make = (args: object) => share(orchard, async (held, ctx) => void links.push(await held.invite({ role: "viewer", note: "for the pickers' cousin", ...args }, ctx)));
  await make({ expires: 2 * day });
  const one = (await access(ann, orchard)).at(-1)!;
  assert.match(one, /^1 invite link is open \| Until [A-Z][a-z]{2} \d+/);
  await make({ expires: 5 * day, uses: "unlimited" });
  assert.match((await access(ann, orchard)).at(-1)!, /^2 invite links are open \| The last until [A-Z][a-z]{2} \d+/);
  // Ben is no Admin there: Roam tells him of none.
  assert.ok(!(await access(ben, orchard)).some((line) => line.includes("invite")));
  const phone = await pi.phone(ann);
  for (const name of [`${orchard}/settings`, `${orchard}/access`, `${orchard}/access-agents`, `${global}/settings`]) await phone.watch("oppi.place.page", name).until((value: Page) => value.sections);
  const sent = JSON.stringify(phone.frames);
  // Each address ends with the link's secret, whatever stands before it.
  const secrets = links.flatMap(({ url, invite }) => [url, url.split(/[/#=]/).at(-1)!, invite]);
  assert.ok(secrets.every((secret) => secret.length > 15), secrets.join());
  for (const part of [...secrets, "cousin"]) assert.ok(!sent.includes(part), part);
});

it("doesn't call an invite link open once its time is over, which Roam's list doesn't tell", async (t) => {
  // Roam keeps one that ended while somebody is there by it.
  const link = (expiresAt: number) => ({ invite: `made-up-${expiresAt}`, note: "", role: "viewer", target: null, uses: "unlimited", used: 1, group: null, expiresAt, by: { kind: "removed" } });
  const rows = changing({ rows: [link(Date.now() + 700), link(Date.now() + 1_400)] });
  t.after(() => rows.fail(new Error("the test is over")));
  const told: string[] = [];
  const running = pi.as(ann, async (real: Ctx<PiRoamPrincipal>) => {
    const ctx = new Proxy(real, {
      get(target, member) {
        if (member === "get") return async (kind: unknown, args: never) => (kind === InviteLinks ? { list: rows } : target.get(kind as never, args));
        const value = Reflect.get(target, member, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const kinds: Texts = { ...pi.kinds, settings: rows as never, webPages: () => false, local: () => ({ home: pi.server.home, dataDir: pi.server.dataDir }) };
    await settingsScreen(`${orchard}/settings`, kinds)!(ctx as Ctx, (value) => void told.push(linesOf(section(value as unknown as Page, "access")!.rows).find((line) => line.includes("invite"))?.split(" |")[0] ?? "none"), 0);
  });
  running.catch(() => {});
  for (const end = Date.now() + 5_000; told.at(-1) !== "none"; await new Promise((resolve) => setTimeout(resolve, 20))) assert.ok(Date.now() < end, told.join());
  assert.deepEqual([...new Set(told)], ["2 invite links are open", "1 invite link is open", "none"]);
});

it("shows no such section to whom Roam doesn't show its Share", async () => {
  // A Pi Roam that tells this person of the place, and not who else is there.
  const kinds: Texts = { ...pi.kinds, settings: changing(false), webPages: () => false, local: () => ({ home: pi.server.home, dataDir: pi.server.dataDir }) };
  class Told extends Error {}
  const first = async (name: string) => {
    let told: JsonRecord | undefined;
    const outcome = await pi.as(ann, async (real: Ctx<PiRoamPrincipal>) => {
      const ctx = new Proxy(real, {
        get(target, member) {
          if (member === "get")
            return async (kind: unknown, args: never) => {
              if (kind === ShareList || kind === InviteLinks) throw forbidden("not theirs");
              return target.get(kind as never, args);
            };
          const value = Reflect.get(target, member, target);
          return typeof value === "function" ? value.bind(target) : value;
        },
      });
      await (settingsScreen(name, kinds) ?? accessScreen(name))!(ctx as Ctx, (value) => {
        told = value;
        throw new Told();
      }, 0);
    }).catch((error: unknown) => error);
    return { page: told as unknown as Page, outcome: outcome as Error };
  };
  const { page } = await first(`${greenhouse}/settings`);
  assert.ok(page.sections.length > 3);
  assert.equal(section(page, "access"), undefined);
  assert.equal((await first(`${greenhouse}/access`)).outcome.constructor.name, "Gone");
  const bens = await pi.phone(ben);
  await bens.watch("oppi.place.page", `${global}/access`).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("says in the list of places which are Private, themselves", async () => {
  const phone = await pi.phone(ann);
  const tree = phone.watch("oppi.places", "tree");
  const marked = (places: { id: string; private?: boolean }[] = []) => places.filter((each) => each.private).map(({ id }) => id);
  await tree.until(({ places }) => places?.length);
  await share(orchard, (held, ctx) => held.setPrivate({ private: true }, ctx));
  const { places } = await tree.until(({ places }) => marked(places).length);
  // Greenhouse is inside it, and not Private itself.
  assert.deepEqual(marked(places), [orchard]);
  // Said of each place, so that an app can tell one that isn't from a list that doesn't say; Global has no place above.
  assert.deepEqual(new Map(places.map((each: { id: string; private?: boolean }) => [each.id, each.private])).get(greenhouse), false);
  assert.deepEqual(places.filter((each: object) => !("private" in each)).map(({ title }: { title: string }) => title), ["Global"]);
  const shed = await place("Shed", orchard);
  await share(shed, (held, ctx) => held.setPrivate({ private: true }, ctx));
  await tree.until(({ places }) => marked(places).sort().join() === [orchard, shed].sort().join());
  await share(orchard, (held, ctx) => held.setPrivate({ private: false }, ctx));
  await tree.until(({ places }) => marked(places).join() === shed);
  // Who only passes through on the way to a place inside isn't told of it.
  await share(orchard, (held, ctx) => held.setPrivate({ private: true }, ctx));
  const kit = await person(pi.server, { name: "Kit", in: [greenhouse as never], role: "viewer" }, context);
  const way = await (await pi.phone(kit)).watch("oppi.places", "tree").until(({ places }) => places?.some(({ id }: { id: string }) => id === greenhouse));
  assert.deepEqual([way.places.some(({ id }: { id: string }) => id === orchard), marked(way.places)], [true, []]);
  assert.ok(!("private" in way.places.find(({ id }: { id: string }) => id === orchard)));
  await share(orchard, (held, ctx) => held.setPrivate({ private: false }, ctx));
  assert.ok(tree.frames().every(({ type }) => type === "value"));
});

it("tells of a list only when what is picked from it changed", async () => {
  const list = changing([{ id: "a", at: 1 }]);
  const told: string[] = [];
  (await picked(list, (rows) => rows.map(({ id }) => id).join()).watch(context)).start(async (call) => void told.push(call.kind === "value" ? call.value : "failed"));
  list.set([{ id: "a", at: 2 }]);
  list.set([{ id: "a", at: 3 }, { id: "b", at: 3 }]);
  list.set([{ id: "a", at: 4 }, { id: "b", at: 4 }]);
  list.fail(new Error("gone"));
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.deepEqual(told, ["a,b", "failed"]);
});
