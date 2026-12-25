// Roam's own spawn with the name of an agent, seen in the requests a model really got.

import assert from "node:assert/strict";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, ThingKindsView, until } from "@earendil-works/pi-roam/v1";
import { AgentsKind } from "../contract.ts";
import { eventually, roam, rolesIn, type Roam } from "./roam.ts";

let r: Roam;
let [orchard, grower] = ["", ""];
before(async () => {
  r = await roam();
  orchard = await r.project("Orchard");
  grower = await r.start("grower", orchard, "grower-begins");
});
after(() => r?.close());

const spawn = (asked: object) => `return await tools.pi__subagents__tools__spawn(${JSON.stringify(asked)})`;
const refused = async (asked: object): Promise<string> => (await r.run(grower, spawn({ name: "never", task: "never-asked", ...asked }))).refused ?? "It was started.";
/** Model `model` as an agent names it. */
const choice = async (name: string, thinking = "low") => ({ provider: (await r.things(orchard)).find((each) => each.name === name.split("/")[0]).thing as string, model: name.split("/")[1], thinking });

describe("spawn with an agent's name", () => {
  it("gives the subagent that agent's role, model, thinking level and tools, in the folder named", async () => {
    const folder = join(r.dir, "worktree");
    mkdirSync(folder);
    const given = await r.run(grower, spawn({ name: "picker-1", agent: "Picker", task: "pick-one", location: { folder } }));
    const request = await r.first("pick-one");
    assert.deepEqual([request.model, request.thinking, request.tools.toSorted(), rolesIn(request)], ["apple", "high", ["bash", "codemode", "edit", "read"], ["ROLE-PICKER"]]);
    assert.ok(request.system.includes(folder));
    assert.equal(given.name, "Picker: 1");
    assert.ok(given.tools.includes("pi__docs__tools"));
    // Whoever started it keeps its own role.
    assert.deepEqual(rolesIn(r.model.of("grower-begins").at(-1)!), ["ROLE-GROWER"]);
  });

  it("takes another thinking level, and a model of its own provider, of the caller's, or one the owner wrote down", async () => {
    await r.run(grower, spawn({ name: "a", agent: "Picker", task: "pick-slowly", thinking: "low" }));
    await r.run(grower, spawn({ name: "b", agent: "Picker", task: "pick-pear", model: await choice("orchard/pear") }));
    await r.run(grower, spawn({ name: "c", agent: "Taster", task: "taste-pear", model: await choice("orchard/pear") }));
    await r.run(grower, spawn({ name: "d", agent: "Picker", task: "pick-clover", model: await choice("meadow/clover") }));
    const sent = async (words: string) => {
      const { model, thinking, system } = await r.first(words);
      return [model, thinking, /ROLE-\w+/.exec(system)?.[0], ...[...system.matchAll(/You run on ([^\n]*)\./g)].map(([, told]) => told)];
    };
    assert.deepEqual([await sent("pick-slowly"), await sent("pick-pear"), await sent("taste-pear"), await sent("pick-clover")], [
      ["apple", "low", "ROLE-PICKER", "orchard/apple, thinking low"], ["pear", "low", "ROLE-PICKER", "orchard/pear, thinking low"], ["pear", "low", "ROLE-TASTER", "orchard/pear, thinking low"], ["clover", "low", "ROLE-PICKER", "meadow/clover, thinking low"],
    ]);
  });

  it("sends nothing to a provider that nobody allowed for it, and says what would", async () => {
    const words = await refused({ agent: "Picker", model: await choice("faraway/fig") });
    assert.match(words, /Picker may not run on faraway\/fig.*add “faraway\/fig” to “otherModels” of “picker” in roam\.json/);
    assert.deepEqual(r.model.asked.filter(({ model }) => model === "fig"), []);
  });

  it("starts nothing for a name that isn't its to start, another tool list, or an agent that can't work here", async () => {
    assert.match(await refused({ agent: "Nobody" }), /You may start no agent named “Nobody”\. You may start: Picker, Taster\./);
    assert.match(await refused({ agent: "Hermit" }), /You may start no agent named “Hermit”/);
    assert.match(await refused({ agent: "Picker", tools: ["write"] }), /leave `tools` out/);
    r.write({ picker: { entry: { worksIn: [r.dir] } } });
    assert.match(await refused({ agent: "Picker" }), /Picker doesn't work in this project/);
    r.write({ picker: { file: { name: "Taster" } } });
    assert.match(await refused({ agent: "Taster" }), /can't start\. Two agents are named Taster/);
    r.write();
    assert.equal(r.model.of("never-asked").length, 0);
  });

  it("shows whom this session may start, and nobody else", async () => {
    // The files were changed a moment ago.
    const shown = await eventually("both by their names", async () => {
      const text: string = await r.run(grower, `return await api("pi__subagents__tools__spawn")`);
      return text.includes("Picker (Picker of the orchard); Taster (Taster of the orchard)") && text;
    });
    assert.doesNotMatch(shown, /Hermit|Foreman/);
  });
});

it("gives an unnamed subagent nothing of the role of whoever starts it", async () => {
  for (const from of ["fresh", "fork"]) {
    await r.run(grower, spawn({ name: `plain-${from}`, task: `plain-${from}`, context: from }));
    const request = await eventually(`the request of ${from}`, () => r.model.asked.find(({ messages }) => messages.at(-1)!.startsWith("user:") && messages.at(-1)!.includes(`plain-${from}`)));
    assert.deepEqual(rolesIn(request), []);
  }
});

describe("the plugin off and on again", () => {
  it("leaves roles and tools as they are, refuses names meanwhile, and starts by name after it", async () => {
    await r.run(grower, spawn({ name: "stays", agent: "Taster", task: "taste-before" }));
    await r.first("taste-before");
    await r.switched(false);
    const shows = (agent: boolean) => eventually(`spawn ${agent ? "with" : "without"} agent`, async () => /agent\?: string/.test(await r.run(grower, `return await api("pi__subagents__tools__spawn")`)) === agent);
    await shows(false);
    assert.match(await refused({ agent: "Picker" }), /agent: unknown field/);
    assert.deepEqual(rolesIn(r.model.of("grower-begins").at(-1)!), ["ROLE-GROWER"]);
    await r.run(grower, `return await tools.pi__subagents__tools__send({ to: "Taster: stays", message: "once more", wait: true })`);
    const late = await eventually("its next request", () => r.model.of("taste-before").find(({ messages }) => messages.at(-1)!.includes("once more")));
    assert.deepEqual([late.model, late.tools.toSorted(), rolesIn(late)], ["clover", ["codemode", "read"], ["ROLE-TASTER"]]);
    await r.switched(true);
    await shows(true);
    await r.run(grower, spawn({ name: "picker-2", agent: "Picker", task: "pick-after" }));
    assert.deepEqual(rolesIn(await r.first("pick-after")), ["ROLE-PICKER"]);
    assert.equal(r.model.of("never-asked").length, 0);
  });
});

it("tells a page that is open of its kind when it is switched off and on", async () => {
  const page = await r.server.client(r.ann, context);
  await page.root(async (ctx) => {
    const { kinds } = await ctx.get(ThingKindsView, {});
    const has = (now: object) => Object.hasOwn(now, AgentsKind.name);
    await until(kinds, has, ctx);
    await r.switched(false);
    await until(kinds, (now) => !has(now), ctx);
    await r.switched(true);
    await until(kinds, has, ctx);
  }, context);
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
