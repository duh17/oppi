import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { it } from "node:test";
import { found, roam } from "./roam.ts";

// The plugin beside others that may be missing, and what is left of it once it is gone.

it("says in words that the Oppi plugin is missing", async () => {
  const r = await roam({ oppi: false });
  try {
    const shop = await r.project("Shop");
    await r.allow(shop);
    const [find, list, read] = await r.agent(shop, [["find", { words: "glue" }], ["list", {}], ["read", { chat: "1" }]]);
    for (const answer of [find, list, read]) assert.match(answer?.error ?? "", /needs the plugin Oppi \(oppi-roam\)/);
  } finally {
    await r.close();
  }
});

it("says it too while the Oppi plugin is off, and reads once that is back", async () => {
  const r = await roam();
  try {
    const shop = await r.project("Shop");
    const id = await r.chat(shop, "Stamps", "Which glue?", "Take the wheat paste, it comes off again.");
    await r.allow(shop);
    const find = async () => (await r.agent(shop, [["find", { words: "wheat paste" }]]))[0];
    await r.switched("oppi.mobile", false);
    assert.match((await find())?.error ?? "", /needs the plugin Oppi \(oppi-roam\)/);
    await r.switched("oppi.mobile", true);
    assert.deepEqual(found(await find()), [id]);
  } finally {
    await r.close();
  }
});

it("finds open chats also while Pi Roam's Agent to agent is off, and still nothing Private", async () => {
  const r = await roam();
  try {
    const [shop, locked] = [await r.project("Shop"), await r.project("Locked")];
    await r.setPrivate(locked);
    const open = await r.chat(shop, "Stamps", "Which glue?", "Take the wheat paste, it comes off again.");
    await r.chat(locked, "Safe", "Which glue?", "Take the wheat paste for the safe.");
    await r.allow(shop);
    await r.switched("pi.agent-to-agent", false);
    assert.deepEqual(found((await r.agent(shop, [["find", { words: "wheat paste" }]]))[0]), [open]);
  } finally {
    await r.close();
  }
});

it("leaves no table, no file and no tool once it is removed, only its switch, which does nothing", async () => {
  const r = await roam();
  try {
    const shop = await r.project("Shop");
    const id = await r.chat(shop, "Stamps", "Which glue?", "Take the wheat paste, it comes off again.");
    const files = readdirSync(r.data).sort();
    await r.allow(shop);
    const [find] = await r.agent(shop, [["find", { words: "wheat paste" }]]);
    assert.deepEqual(found(find), [id]);
    assert.deepEqual(readdirSync(r.data).sort(), files);
    await r.restart("chats");
    // Pi Roam keeps the switches of a removed plugin, for when it comes back. They do nothing and can't be opened.
    const rows = [...(await r.things(PI_WORKSPACE)), ...(await r.things(shop))].filter(({ kind }) => kind.startsWith("oppi.chats"));
    assert.ok(rows.length > 0 && rows.every(({ kind, available }) => kind === "oppi.chats.tools" && !available));
    const db = new DatabaseSync(join(r.data, "server/store.sqlite"), { readOnly: true });
    assert.deepEqual(db.prepare("SELECT name FROM sqlite_master WHERE name LIKE 'oppi.chats%'").all(), []);
    db.close();
    const [gone] = await r.agent(shop, [["find", { words: "wheat paste" }]]);
    assert.equal(gone?.value, undefined);
  } finally {
    await r.close();
  }
});
