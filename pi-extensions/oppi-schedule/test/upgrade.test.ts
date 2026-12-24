// The runs of the first version that was in use come through the update: ended ones, and one that waits and one that
// works meanwhile.

import assert from "node:assert/strict";
import { cpSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { it } from "node:test";
import { ask } from "./model.ts";
import { gate, HOUR, MINUTE, roam, ROOT } from "./roam.ts";

const TABLE = "oppi.schedule.store:oppi.schedule.runs";
/** What changes `store.ts` back to how it kept runs at version 1. */
const BACK: readonly (readonly [now: string, then: string])[] = [
  ['evolveTable(RunsV1, (t) => t.add("waited", int({ default: 0 })))', "RunsV1"],
  ['"waited", "session"', '"session"'],
  ["waited, session, chat", "waited = 0, session, chat"],
  ["waitingSince: NO_TIME, waited: 0,", "waitingSince: NO_TIME,"],
  [" waited: waitedBy(row, now),", ""],
  [", waited: waitedBy(row, now) }", " }"],
];

it("takes over a store of version 1, and says nothing of waits it knows nothing of", async () => {
  const r = await roam({
    edit: (plugin) => {
      const file = join(plugin, "store.ts");
      const then = BACK.reduce((text, [now, then]) => {
        assert.equal(text.split(now).length, 2, now);
        return text.replace(now, then);
      }, readFileSync(file, "utf8"));
      writeFileSync(file, then);
    },
  });
  try {
    const held = gate();
    r.model.plan("asks", { code: ask("Pick the pears?") }, { say: "Done." });
    r.model.plan("waited", { code: ask("Pick the plums?") }, { say: "Done." });
    r.model.plan("works", { say: "Done.", until: held.until });
    const began = r.now();
    const make = async (key: string) => {
      const schedule = await r.schedule(key, { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never);
      await schedule.held((it, ctx) => it.runNow({ request: "a" }, ctx));
      return schedule;
    };
    const [asks, waited, works] = [await make("asks"), await make("waited"), await make("works")];
    await Promise.all([asks.run("waiting"), waited.run("waiting"), works.run("working")]);
    await r.at(began + HOUR);
    await r.answer(await r.asked("Pick the plums?"), "Yes");
    const before = await waited.run("done");
    /** The table's version, and Roam's mark of what is in it. */
    const table = () => {
      const db = new DatabaseSync(`${r.data}/server/store.sqlite`, { readOnly: true });
      const found = db.prepare("select * from chord_tables").all().find((row) => Object.values(row).includes(TABLE))!;
      db.close();
      const [, version, fingerprint] = /"version":(\d+),.*"fingerprint":"(\w+)"/.exec(JSON.stringify(Object.values(found)).replaceAll("\\", ""))!;
      return { version, fingerprint };
    };
    // The mark in the stores that version made: what is turned back above is the same.
    assert.deepEqual(table(), { version: "1", fingerprint: "d3ace49bb2ddb852" });

    cpSync(join(ROOT, "store.ts"), join(r.dir, "schedule/store.ts"));
    await r.restart(began + 2 * HOUR);
    const states = async () => Promise.all([asks, waited, works].map(async (each) => (await each.runs()).map(({ state }) => state).join()));
    assert.deepEqual([await states(), table().version], [["waiting", "done", "working"], "2"]);
    // It waited for an hour, which nobody wrote down then.
    assert.deepEqual(await waited.runs(), [{ ...before, workFrom: before.startedAt }]);

    await r.at(began + 3 * HOUR);
    held.open();
    await r.answer(await r.asked("Pick the pears?"), "Yes");
    const ends = await Promise.all([asks, works].map((each) => each.run("done")));
    // Since when it waited, version 1 kept too.
    assert.deepEqual(ends.map((run) => [run.workFrom, run.endedAt].map((time) => (time - began) / MINUTE)), [[180, 180], [0, 180]]);
  } finally {
    await r.close();
  }
});
