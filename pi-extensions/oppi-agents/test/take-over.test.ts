// Temporary, with `take-over.ts`: a folder of agents from before is taken in once, whole or not at all.

import assert from "node:assert/strict";
import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx } from "@earendil-works/pi-roam/v1";
import { Launch } from "../launch.ts";
import { webp } from "./orchard.ts";
import { eventually, roam, type Roam } from "./roam.ts";

let r: Roam;
let folder = "";
before(async () => {
  r = await roam({ empty: true });
  folder = join(r.dir, "agents");
});
after(() => r?.close());

const write = (path: string, text: string | Uint8Array) => {
  mkdirSync(dirname(join(folder, path)), { recursive: true });
  writeFileSync(join(folder, path), text);
};
const agent = (id: string, name: string, capabilities: object, more: object = {}) => {
  write(`agents/${id}.json`, JSON.stringify({ name, description: `${name} of the orchard.`, instructions: { mode: "append", files: [`${id}.md`] }, capabilities, sessionDefaults: { model: "orchard/apple", thinkingLevel: "high" }, launchConstraints: { requiredEngine: "durable" }, ...more }));
  write(`agents/${id}.md`, `ROLE ${name}\n`);
};
const files = () => readdirSync(folder, { recursive: true, withFileTypes: true }).filter((each) => each.isFile()).map(({ parentPath, name }) => [join(parentPath, name), readFileSync(join(parentPath, name), "base64")]).sort();
/** As a start of Pi Roam. */
const again = async () => {
  await r.switched(false);
  await r.switched(true);
};
const ids = async () => (await r.list().catch(() => undefined))?.agents.map(({ id }) => id);

it("says that the file naming the folder can't be read, instead of standing there as for somebody new", async () => {
  writeFileSync(join(r.data, "oppi.agents.json"), "{ folder");
  await again();
  await eventually("why", async () => /oppi\.agents\.json can't be read\. Put it right/.test((await r.list().catch(() => undefined))?.problem ?? ""));
});

it("takes nothing while one of them can't be read, says which, and leaves the folder as it is", async () => {
  await r.project("Desk");
  writeFileSync(join(r.data, "oppi.agents.json"), JSON.stringify({ folder }));
  agent("foreman", "Foreman", { tools: ["read", "bash"], subagent: true, notify: true, plugins: ["almanac", "radio"] });
  agent("picker", "Picker", { tools: ["read", "bash", "telescope"], subagent: false, plugins: ["almanac"], mcp: { weather: ["read"] } });
  // The old plugin let neither start: one with what switches off its limits, one with a prompt in place of Pi Roam's.
  agent("hermit", "Hermit", { tools: ["read"], plugins: ["keys"] }, { instructions: { mode: "replace", files: ["hermit.md"] } });
  write("pictures/picker.webp", webp(64, 3));
  write("roam.json", JSON.stringify({
    agents: {
      foreman: { offered: true, lasting: true, whenAgentStarts: "session", worksIn: [join(r.dir, "Desk"), "/srv/gone"], mayStart: ["picker"], chatStyle: "chat" },
      picker: { offered: true, whenAgentStarts: "subagent", worksIn: "everywhere", otherModels: ["meadow/clover"], picture: "picker.webp" },
      hermit: { offered: false, whenAgentStarts: "session", worksIn: "everywhere" },
    },
    plugins: { almanac: ["pi__docs__tools"], keys: ["pi__control__plugins", "pi__docs__tools", "pi__control__tools"] },
  }));
  rmSync(join(folder, "agents/picker.md"));
  await again();
  await eventually("why", async () => /picker: its text picker\.md can't be read\. Put it right/.test((await r.list().catch(() => undefined))?.problem ?? ""));
  assert.deepEqual([(await r.list()).agents, (await r.list()).away], [[], []]);
});

it("takes all of them with ids, order, pictures and who may start whom, once, and says so until somebody has read it", async () => {
  agent("picker", "Picker", { tools: ["read", "bash", "telescope"], subagent: false, plugins: ["almanac"], mcp: { weather: ["read"] } });
  const before = files();
  await r.switched(false);
  await r.switched(true);
  // Whoever asks first waits for it: a schedule may be due that moment.
  const launch = await eventually("the registry", () => r.server.host.usableRegistry(Launch)?.value);
  assert.deepEqual(new Set((await launch.agents({ person: r.ann.person }, context as Ctx)).map(({ id }) => id)), new Set(["foreman", "picker"]));
  const { agents, away, taken, problem } = await r.list();
  assert.deepEqual([agents.map(({ id }) => id), away.map(({ id }) => id), problem], [["foreman", "picker"], ["hermit"], null]);
  const fields = async (id: string) => (await r.page<any>((held, ctx) => held.fields({ agent: id }, ctx))).fields;
  const [desk] = agents[0]!.projects;
  assert.deepEqual(await fields("foreman"), { name: "Foreman", purpose: "Foreman of the orchard.", role: "ROLE Foreman", model: "orchard/apple", thinking: "high", tools: null, projects: [desk!.workspace], mayStart: ["picker"], otherModels: [], whenAgentStarts: "session", lasting: true, chatStyle: "chat" });
  assert.deepEqual(await fields("picker"), { name: "Picker", purpose: "Picker of the orchard.", role: "ROLE Picker", model: "orchard/apple", thinking: "high", tools: ["read", "bash", "pi__docs__tools"], projects: null, mayStart: [], otherModels: ["meadow/clover"], whenAgentStarts: "subagent", lasting: false, chatStyle: null });
  assert.deepEqual((await fields("hermit")).tools, ["read", "pi__docs__tools"]);
  assert.deepEqual(Buffer.from((await r.page<any>((held, ctx) => held.picture({ agent: "picker" }, ctx))).bytes), webp(64, 3));
  for (const words of ["3 agents came over", "Foreman, Picker, Hermit", "Foreman worked in /srv/gone, which is no project here", "radio, notices, telescope, MCP server weather, pi__control__plugins, pi__control__tools, instructions in place of Pi Roam's own (those of Hermit are added to them)"]) assert.ok(taken!.includes(words), taken!);
  assert.deepEqual(files(), before);

  // From now on the folder counts for nothing, whatever becomes of it or of them.
  await r.page((held, ctx) => held.seen({}, ctx));
  for (const id of ["foreman", "picker"]) await r.page((held, ctx) => held.putAway({ agent: id, away: true }, ctx));
  agent("picker", "Changed", { tools: [] });
  await again();
  await eventually("the page", async () => (await ids()) !== undefined);
  await new Promise((resolve) => setTimeout(resolve, 1_000));
  const now = await r.list();
  assert.deepEqual([now.agents, now.away.map(({ name }) => name), now.taken, now.problem], [[], ["Foreman", "Picker", "Hermit"], null, null]);
});
