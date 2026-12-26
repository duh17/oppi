// A Foreman who starts others in Orchard, and what it is told of them. Importing this starts the file's Pi Roam and ends it.

import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { after, before } from "node:test";
import type { Work } from "../contract.ts";
import type { ReportRow } from "../store.ts";
import { eventually, roam, type Roam } from "./roam.ts";

export let r: Roam;
export let [desk, orchard, vault, foreman] = ["", "", "", ""];
before(async () => {
  r = await roam();
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
  vault = await r.closed("Vault");
  foreman = await starter("foreman-begins");
});
after(() => r?.close());

/** A Foreman that may start others in Orchard. */
export const starter = async (words: string) => {
  const session = await r.start("foreman", desk, words);
  await r.editor(orchard, session);
  await r.first(words);
  return session;
};
export const grow = async (title: string, task = title, by = foreman, project = orchard): Promise<string> => (await r.run(by, `return await tools.oppi__agents__agents__start(${JSON.stringify({ agent: "Grower", project, title, task })})`)).session;
/** What the Foreman whose first message has `words` was told of “Grower: <title>”, once its model was sent it. */
export const told = (title: string, words = "foreman-begins") => (r.model.of(words).at(-1)?.messages ?? []).filter((message) => message.startsWith("user:") && message.includes(`“Grower: ${title}”`));
export const hears = (title: string, count = 1) => eventually(`${count} of ${title}`, () => told(title).length === count && told(title));
export const pause = (ms = 5_000) => new Promise((resolve) => setTimeout(resolve, ms));
export const work = (): Promise<Work[]> => r.page((agents, ctx) => agents.working({}, ctx));
export const move = (session: string) => r.place(orchard, (place, ctx) => place.moveWorkspace({ workspace: session, to: vault }, ctx));
export const archive = (at: string, session: string) => r.place(at, (place, ctx) => place.archiveWorkspace({ workspace: session, archived: true }, ctx));
export const closedAs = (session: string, state: ReportRow["state"]) => eventually(`${state} of ${session}`, async () => (await r.reports()).find((each) => each.session === session)?.state === state);
/** Whether `words` stand anywhere in Roam's main store, the pages written before and deleted ones among them. */
export const isKept = (words: string) => readdirSync(join(r.data, "server")).filter((name) => name.startsWith("store.sqlite")).some((name) => readFileSync(join(r.data, "server", name)).includes(words));
export const worked = async (session: string) => (await work()).find((each) => each.session === session);
