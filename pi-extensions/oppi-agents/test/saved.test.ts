// The folder of agents as the rest of the server knows it, where the computer doesn't tell of a change.

import assert from "node:assert/strict";
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { after, before, it } from "node:test";
import { Saved } from "../saved.ts";
import { eventually, roam, type Roam } from "./roam.ts";

const { watch } = fs;
let [lost, watchers] = [false, 0];
let r: Roam;
before(async () => {
  fs.watch = ((path: string, options: object, heard: (...all: unknown[]) => void) => {
    if (path.endsWith("/agents")) watchers += 1;
    return watch(path, options as never, ((...all: unknown[]) => (lost ? undefined : heard(...all))) as never);
  }) as never;
  syncBuiltinESMExports();
  r = await roam();
});
after(async () => {
  fs.watch = watch;
  syncBuiltinESMExports();
  await r?.close();
});

const role = () => r.server.host.usableRegistry(Saved)?.value?.last?.agents.find(({ id }) => id === "grower")?.role;
const says = (words: string) => eventually(words, () => role() === words);

it("takes in a change nobody told of, soon after one it was told of, and makes no new watcher for either", async () => {
  await eventually("the first look", () => role() !== undefined);
  const made = watchers;
  assert.ok(made > 0);
  r.write({ grower: { role: "Told." } });
  await says("Told.");
  lost = true;
  r.write({ grower: { role: "Not told." } });
  await says("Not told.");
  assert.equal(watchers, made);
});
