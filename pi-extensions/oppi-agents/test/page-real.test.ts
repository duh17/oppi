// The page over the plugin's own server, in a real browser: only when asked for, as `page.test.ts`.

import assert from "node:assert/strict";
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
    await r.write({ picker: { model: "orchard/plum" } });
    await browser.click("[data-agent-new] [data-composer-send]");
    await browser.wait("document.body.innerText.includes('Picker runs on orchard/plum')");
    await r.write();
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

it("makes an agent of a name and a role, changes it, holds a change over a newer one, and puts it away and back", { skip: BROWSER_SKIP }, async () => {
  const r = await roam({ empty: true });
  const browser = await Browser.start();
  const shot = async (name: string) => {
    if (process.env.OPPI_AGENTS_SHOTS === undefined) return;
    await new Promise((resolve) => setTimeout(resolve, 500));
    await browser.screenshot(join(process.env.OPPI_AGENTS_SHOTS, `${name}.png`));
  };
  try {
    const orchard = await r.project("Orchard");
    await r.project("Website");
    await signIn(browser, r.server, r.ann);
    await browser.size({ width: 1200, height: 1100, phone: false });
    const [pi, thing] = [await r.place(PI_WORKSPACE, async (at) => at.info.value.workspace as string), (await r.things(PI_WORKSPACE, AgentsKind.name))[0].thing];
    const q = JSON.stringify;
    const there = (selector: string) => browser.wait(`document.querySelector(${q(selector)}) !== null`);
    const gone = (selector: string) => browser.wait(`document.querySelector(${q(selector)}) === null`);
    /** What a row says, and picks `choice` there. */
    const pick = async (row: string, choice: string) => {
      await browser.click(`[data-agent-${row}] button, button[data-agent-${row}]`);
      const item = `[...document.querySelectorAll("[role=menuitemradio], [role=option], [role=menuitem]")].find((each) => each.textContent.trim() === ${q(choice)})`;
      await browser.wait(`${item} !== undefined`);
      await browser.evaluate(`void ${item}.click()`);
      await browser.wait(`document.querySelector("[data-agent-${row}]").innerText.includes(${q(choice)})`);
    };
    const tick = (data: string) => browser.click(`[data-${data}]`);
    const type = async (row: string, text: string) => {
      await browser.evaluate(`document.querySelector("[data-agent-${row}]").focus()`);
      await browser.call("Input.insertText", { text });
    };
    const only = async () => (await r.list()).agents[0]!;
    const fields = async () => (await r.page<any>(async (held, ctx) => held.fields({ agent: (await only()).id }, ctx))).fields;

    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/t/${thing}?app=pi.coding.app`);
    await there("[data-agents-examples]");
    await shot("empty");
    await browser.click("[data-agent-make]");
    await there("[data-agent-form]");
    // The model a new chat would have is chosen: a name and a role are all it asks for.
    await browser.wait("/Fig|Apple|Clover/.test(document.querySelector('[data-agent-form]').innerText)");
    assert.equal(await browser.evaluate("document.querySelector('[data-agent-save]').disabled"), true);
    await type("name", "Pruner");
    await type("role", "ROLE-PRUNER Cut what is dead.");
    await shot("new-agent");
    await browser.click("[data-agent-save]");
    await there("[data-agent-page] [data-agent-new]");
    const { id } = await only();
    const { model, ...rest } = await fields();
    assert.ok(["faraway/fig", "orchard/apple", "meadow/clover"].includes(model), model);
    assert.deepEqual(rest, { name: "Pruner", purpose: "", role: "ROLE-PRUNER Cut what is dead.", thinking: "medium", tools: null, projects: null, mayStart: [], otherModels: [], whenAgentStarts: "session", lasting: false, chatStyle: null });

    await browser.click("[data-agent-edit]");
    await there("[data-agent-form]");
    await pick("tools", "Only these");
    await tick("agent-tool=write");
    await pick("where", "Only these");
    await tick("agent-works=Orchard");
    await pick("style", "Chat");
    await browser.click("[data-agent-more]");
    await pick("started-as", "A place as a subagent there");
    await browser.click("[data-agent-save]");
    await gone("[data-agent-form]");
    const { tools, projects, chatStyle, whenAgentStarts } = await fields();
    assert.deepEqual([tools, projects, chatStyle, whenAgentStarts], [["read", "edit", "bash"], [orchard], "chat", "subagent"]);
    await browser.wait("document.querySelector('[data-agent-page]').innerText.includes('Read files · Edit files · Run commands')");

    // Somebody else is quicker.
    await browser.click("[data-agent-edit]");
    await there("[data-agent-form]");
    await r.page((held, ctx) => held.change({ agent: id, fields: { role: "Quicker." } }, ctx));
    await type("purpose", "Cuts what is dead.");
    await browser.click("[data-agent-save]");
    await there("[data-agent-newer]");
    await shot("newer");
    assert.deepEqual([(await fields()).purpose, await browser.text("[data-agent-save]")], ["", "Save Anyway"]);
    await browser.click("[data-agent-save]");
    await gone("[data-agent-form]");
    assert.deepEqual([(await fields()).purpose, (await fields()).role], ["Cuts what is dead.", "Quicker."]);

    await browser.click("[data-agent-put-away]");
    await browser.wait("[...document.querySelectorAll('button')].filter((each) => each.textContent === 'Put Away').length === 2");
    await browser.evaluate("void [...document.querySelectorAll('button')].filter((each) => each.textContent === 'Put Away').at(-1).click()");
    await browser.wait("document.body.innerText.includes(\"This agent isn't here\")");
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/t/${thing}?app=pi.coding.app`);
    await there("[data-agents-away]");
    await browser.click("[data-agents-away]");
    await browser.click(`[data-agent-back="${id}"]`);
    await there(`[data-agent="${id}"]`);
    assert.equal((await only()).name, "Pruner");
    assert.deepEqual(browser.errors, []);
  } finally {
    await browser.close();
    await r.close();
  }
});

it("adds three agents to begin with by one press", { skip: BROWSER_SKIP }, async () => {
  const r = await roam({ empty: true });
  const browser = await Browser.start();
  try {
    await r.project("Orchard");
    await signIn(browser, r.server, r.ann);
    const [pi, thing] = [await r.place(PI_WORKSPACE, async (at) => at.info.value.workspace as string), (await r.things(PI_WORKSPACE, AgentsKind.name))[0].thing];
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/t/${thing}?app=pi.coding.app`);
    await browser.wait("document.querySelector('[data-agents-examples]') !== null");
    await browser.click("[data-agents-examples]");
    await browser.wait("document.querySelectorAll('[data-agents-page] [data-agent]').length === 3");
    const { agents } = await r.list();
    assert.deepEqual(agents.map(({ name, mayStart, cant }) => [name, mayStart.map((each) => each.name), cant]), [["Picker", [], null], ["Taster", [], null], ["Foreman", ["Picker", "Taster"], null]]);
  } finally {
    await browser.close();
    await r.close();
  }
});
