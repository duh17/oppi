// The page over the plugin's own server, in a real browser: only when asked for, as `page.test.ts`.

import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { it } from "node:test";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { AgentsKind } from "../contract.ts";
import { signIn } from "./page-roam.ts";
import { eventually, roam, rolesIn } from "./roam.ts";

it("lists the agents, keeps the words of a refused start, and then sends them to a session with the agent's role and tools", { skip: BROWSER_SKIP }, async () => {
  const r = await roam();
  const browser = await Browser.start();
  try {
    const orchard = await r.project("Orchard");
    await signIn(browser, r.server, r.ann);
    const [pi, thing] = [await r.place(PI_WORKSPACE, async (at) => at.info.value.workspace as string), (await r.things(PI_WORKSPACE, AgentsKind.name))[0].thing];
    const there = (selector: string) => browser.wait(`document.querySelector(${JSON.stringify(selector)}) !== null`);
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/t/${thing}?app=pi.coding.app`);
    await there("[data-agents-page] [data-agent=picker]");
    assert.deepEqual(await browser.evaluate("[...document.querySelectorAll('[data-agents-page] [data-agent]')].map((row) => row.dataset.agent)"), ["foreman", "grower", "picker", "taster"]);
    await browser.click('[data-agent="picker"]');
    await there("[data-agent-new] [data-message]");
    assert.match(await browser.text("[data-agent-limits]"), /rules, not walls/);
    await browser.type("[data-agent-new] [data-message]", "Pick the ripe ones.");
    writeFileSync(join(r.folder, "agents/picker.json"), "{");
    await browser.click("[data-agent-new] [data-composer-send]");
    // The changed file may take the box away first; it comes back with its words.
    await browser.wait("document.body.innerText.includes('Its file is no valid JSON.')");
    r.write();
    await there("[data-agent-new] [data-message]");
    await browser.wait("document.querySelector('[data-agent-new] [data-message]').textContent.includes('Pick the ripe ones.')");
    await browser.click("[data-agent-new] [data-composer-send]");
    const request = await r.first("Pick the ripe ones.");
    assert.deepEqual([request.model, request.tools.toSorted(), rolesIn(request)], ["apple", ["bash", "codemode", "edit", "read"], ["ROLE-PICKER"]]);
    const [session, ...others] = await r.sessions(orchard);
    assert.deepEqual([session!.name, others], ["Picker: Pick the ripe ones.", []]);
    await eventually("the session on the page", () => browser.evaluate<boolean>(`location.pathname.includes(${JSON.stringify(session!.workspace)})`));
  } finally {
    await browser.close();
    await r.close();
  }
});
