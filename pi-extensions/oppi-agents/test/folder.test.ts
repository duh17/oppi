// What stands in the files, and what is said of a file that is wrong.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { readFolder } from "../folder.ts";
import { pictureIn } from "../pictures.ts";
import { roleOf, webp, writeWorld } from "./orchard.ts";

let folder: string;
beforeEach(() => void (folder = mkdtempSync(join(tmpdir(), "oppi-agents-folder-"))));
afterEach(() => rmSync(folder, { recursive: true, force: true }));
const read = async () => {
  const { agents, problem } = await readFolder(folder);
  return { problem, of: Object.fromEntries(agents.map((agent) => [agent.id, agent])) };
};

describe("a folder of agents", () => {
  it("gives each offered agent what its files say, from both folders, and says what it starts without", async () => {
    writeWorld(folder);
    const { problem, of } = await read();
    assert.equal(problem, null);
    assert.deepEqual(Object.keys(of), ["foreman", "grower", "picker", "taster"]);
    const { role, model, allowed, tools, without, starts, cant } = of.picker!;
    assert.deepEqual({ role, model, allowed, tools, without, starts, cant }, {
      role: roleOf("picker"), model: { id: "orchard/apple", thinking: "high" }, allowed: ["read", "bash", "edit", "pi__docs__tools"], tools: ["Read files", "Run commands", "Edit files", "almanac"], without: ["radio", "MCP server weather"], starts: false, cant: null,
    });
    assert.deepEqual([of.foreman!.starts, of.foreman!.without], [true, ["radio", "sending you a notice"]]);
  });

  const WRONG: Readonly<Record<string, readonly [change: () => void, id: string, words: RegExp]>> = {
    "a file that is no JSON": [() => (writeWorld(folder), writeFileSync(join(folder, "agents/picker.json"), "{")), "picker", /no valid JSON/],
    "a missing role text": [() => (writeWorld(folder), rmSync(join(folder, "agents/picker.md"))), "picker", /role text picker\.md isn't there/],
    "a missing file": [() => (writeWorld(folder), rmSync(join(folder, "agents/picker.json"))), "picker", /no file picker\.json/],
    "one file in both folders": [() => (writeWorld(folder), writeWorld(folder, { picker: { at: "agents/standalone" } })), "picker", /two files picker\.json/],
    "a tool list that isn't there": [() => writeWorld(folder, { picker: { file: { capabilities: {} } } }), "picker", /“tools” has to be/],
    "a role text from another folder": [() => writeWorld(folder, { picker: { file: { instructions: { mode: "append", files: ["../roam.json"] } } } }), "picker", /lie beside it/],
    "an unknown field": [() => writeWorld(folder, { picker: { entry: { mayStrat: ["taster"] } } }), "picker", /“mayStrat” is no field/],
    "a relative path": [() => writeWorld(folder, { picker: { entry: { worksIn: ["orchard"] } } }), "picker", /“worksIn” has to be/],
    "somebody unknown to start": [() => writeWorld(folder, { grower: { entry: { mayStart: ["picker", "robot"] } } }), "grower", /start “robot”/],
    "a role text that is a link": [() => (writeWorld(folder), rmSync(join(folder, "agents/picker.md")), symlinkSync(join(folder, "agents/taster.md"), join(folder, "agents/picker.md"))), "picker", /picker\.md is a link/],
    "a role text that is a pipe": [() => (writeWorld(folder), rmSync(join(folder, "agents/picker.md")), execFileSync("mkfifo", [join(folder, "agents/picker.md")])), "picker", /picker\.md is no file/],
    "a file that is too large": [() => (writeWorld(folder), writeFileSync(join(folder, "agents/picker.json"), " ".repeat(1_048_577))), "picker", /larger than 1 MB/],
    "a plugin that switches plugins": [() => writeWorld(folder, {}, { almanac: ["pi__docs__tools", "pi__control__plugins"] }), "picker", /gives it pi__control__plugins/],
    "others to start, when its file has none": [() => writeWorld(folder, { picker: { entry: { mayStart: ["taster"] } } }), "picker", /its own file doesn't/],
  };
  for (const [what, [change, id, words]] of Object.entries(WRONG))
    it(`stops that agent alone over ${what}`, async () => {
      change();
      const { of } = await read();
      assert.match(of[id]!.cant!, words);
      assert.deepEqual(Object.values(of).filter(({ cant }) => cant !== null).map((agent) => agent.id), [id]);
    });

  it("stops both of one name, also when only one of them is offered", async () => {
    writeWorld(folder, { taster: { file: { name: "PICKER" } }, hermit: { file: { name: "grower" } } });
    const { of } = await read();
    for (const id of ["picker", "taster", "grower"]) assert.match(of[id]!.cant!, /Two agents are named/);
    assert.equal(of.foreman!.cant, null);
  });

  it("offers nobody once roam.json can't be read, and says so", async () => {
    writeWorld(folder);
    for (const text of ["{", "[]", JSON.stringify({ agents: {}, extra: 1 }), undefined]) {
      if (text === undefined) rmSync(join(folder, "roam.json"));
      else writeFileSync(join(folder, "roam.json"), text);
      const { of, problem } = await read();
      assert.deepEqual([Object.keys(of), /roam\.json.*No agent is offered/.test(problem ?? "")], [[], true]);
    }
  });
});

describe("a picture", () => {
  beforeEach(() => void mkdirSync(join(folder, "pictures")));
  const put = (name: string, bytes: Buffer) => writeFileSync(join(folder, "pictures", name), bytes);

  it("is given as it is, by what its bytes are", async () => {
    put("a.png", webp(256, 26));
    const found = await pictureIn(folder, "a.png");
    assert.ok(typeof found === "object");
    assert.equal(found.type, "image/webp");
    assert.deepEqual(Buffer.from(found.bytes), webp(256, 26));
  });

  it("says nothing of where the folder was, once that is gone", async () => {
    rmSync(folder, { recursive: true });
    assert.equal(await pictureIn(folder, "a.webp"), "a.webp isn't there");
  });

  it("is refused from outside its folder, or when it is something else or too large", async () => {
    writeFileSync(join(folder, "secret.webp"), webp(8, 1));
    symlinkSync(join(folder, "secret.webp"), join(folder, "pictures/link.webp"));
    put("page.webp", Buffer.from("<html>"));
    put("wide.webp", webp(1025, 1));
    put("long.webp", webp(8, 121));
    put("heavy.webp", webp(8, 1, 1_048_576));
    for (const name of ["../secret.webp", "link.webp", "page.webp", "wide.webp", "long.webp", "heavy.webp", "none.webp", ".hidden"]) assert.equal(typeof (await pictureIn(folder, name)), "string", name);
    put("a.webp", webp(8, 1));
    renameSync(join(folder, "pictures"), join(folder, "elsewhere"));
    symlinkSync(join(folder, "elsewhere"), join(folder, "pictures"));
    assert.equal(await pictureIn(folder, "a.webp"), "a.webp lies behind a link");
  });
});
