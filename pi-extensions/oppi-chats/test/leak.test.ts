// What a closed chat says can't be guessed from outside: an answer is the same whether a closed chat has the words or not.

import assert from "node:assert/strict";
import { it } from "node:test";
import { SessionSearch } from "@earendil-works/pi-roam/v1/search";
import { callAnswer } from "@earendil-works/pi-roam/v1/testing";
import { eventually, found, roam } from "./roam.ts";

const GUESSES = ["salary 186000", "salary 187000", "salary 188000", "closes in may", "closes in june", "with zanzibar", "with zurich"];

it("answers a guess that is right and one that is wrong alike, whatever an agent does with its own tools", async () => {
  const r = await roam();
  try {
    const [vault, office] = [await r.project("Vault"), await r.project("Office")];
    await r.setPrivate(vault);
    await r.allow(office);
    // Pi Roam's search gives its hundred best messages: these fill it but for the last place, which a closed chat would take.
    const [many, last] = [await r.session(office, "Many", Array.from({ length: 100 }, () => "Ok.")), await r.session(office, "Last", ["Ok."])];
    const all = `${GUESSES.join(". ")}.`;
    const sends = (session: string, message: string) => `await tools.pi__agent_to_agent__messages__send(${JSON.stringify({ session, message })});`;
    const spy = await r.session(office, "Spy", [callAnswer("codemode", { code: `for (let at = 0; at < 99; at += 1) { ${sends(many, all)} } ${sends(last, `${all} ${"and so on ".repeat(60)}`)}` }), "Sent."]);
    await r.say(spy, "Go");
    const hits = (query: string) => r.as(r.ann, async (ctx) => (await (await ctx.get(SessionSearch, {})).search({ query, limit: 100 }, ctx)).length);
    await eventually("a hundred messages in the search", async () => (await hits("salary-186000")) === 100);
    const closed = await r.chat(vault, "Merger", "What of it?", "The merger with Zanzibar closes in May, salary 187000.");
    const answers = await r.agent(office, [...GUESSES.map((words) => ["find", { words: `"${words}"`, archived: false }] as const), ...GUESSES.map((words) => ["find", { words: `"${words}"`, limit: 1 }] as const)]);
    const seen = answers.map(found);
    for (const each of seen.slice(0, GUESSES.length)) assert.deepEqual(new Set(each), new Set([many, last]));
    // Also the order, and what a limit leaves.
    assert.equal(new Set(seen.slice(0, GUESSES.length).map(String)).size, 1);
    assert.equal(new Set(seen.slice(GUESSES.length).map(String)).size, 1);
    assert.ok(!seen.flat().includes(closed));
  } finally {
    await r.close();
  }
});

it("lists as many as were asked for, however many closed ones were used since", async () => {
  const r = await roam();
  try {
    const [vault, office] = [await r.project("Vault"), await r.project("Office")];
    await r.setPrivate(vault);
    await r.allow(office);
    const open = [await r.session(office, "One", []), await r.session(office, "Two", [])];
    for (let at = 0; at < 110; at += 1) await r.make(vault, "pi.sessions.session", `Closed ${at}`, {});
    const [two, named] = await r.agent(office, [["list", { limit: 2 }], ["find", { words: "One OR Closed", limit: 2 }]]);
    assert.deepEqual([found(two), found(named)], [open.toReversed(), [open[0]]]);
  } finally {
    await r.close();
  }
});
