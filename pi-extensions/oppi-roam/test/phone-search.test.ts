import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { openReader } from "../archived/reader.ts";
import { searchSessions } from "../phone/search.ts";
import { archive, openSession } from "../phone/session.ts";
import { GLOBAL, roam } from "./roam.ts";

/** What the app has always got for this search, to the byte, but for ids and times. */
const ANSWER =
  '{"query":"wheat paste","totalResults":3,"results":[{"sessionId":"<2>","workspaceId":"<0>","title":"Wheat paste","rank":0,"session":{"id":"<2>","workspaceId":"<0>","workspaceName":"Shop","name":"Wheat paste","status":"ready","mark":null,"pendingAskCount":0,"createdAt":0,"lastActivity":0,"lastAgentReplyAt":0,"messageCount":1,"tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0},"cost":0,"runtime":"oppi","engine":"durable"}},{"sessionId":"<1>","workspaceId":"<0>","title":"Stamps","snippet":"Take the <b>wheat</b> <b>paste</b>, <\u200bb>it<\u200b/b> comes off again.","rank":1,"session":{"id":"<1>","workspaceId":"<0>","workspaceName":"Shop","name":"Stamps","status":"ready","mark":null,"pendingAskCount":0,"createdAt":0,"lastActivity":0,"lastAgentReplyAt":0,"messageCount":1,"tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0},"cost":0,"runtime":"oppi","engine":"durable"}},{"sessionId":"<3>","workspaceId":"<0>","title":"Envelopes · Archived","snippet":"The <b>wheat</b> <b>paste</b> as well.","rank":2,"session":{"id":"<3>","workspaceId":"<0>","workspaceName":"Shop","name":"Envelopes · Archived","status":"ready","mark":null,"pendingAskCount":0,"createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0},"cost":0,"runtime":"oppi","engine":"durable"}}]}';

it("answers the app's search as it always has", async () => {
  const pi = await roam(TEST_MODEL_PROVIDER);
  const close = openReader(pi.server.dataDir);
  try {
    const ann = await owner(pi.server, context);
    const make = async (inside: string, kind: string, name: string, input: object) => (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace as string;
    const search = (q: string) => pi.as(ann, (ctx) => searchSessions(new URLSearchParams({ q }), ctx as Ctx));
    const until = async (is: () => Promise<boolean> | boolean) => {
      for (const end = Date.now() + 20_000; !(await is()); await new Promise((resolve) => setTimeout(resolve, 50))) if (Date.now() > end) throw new Error("Never came.");
    };
    const shop = await make(GLOBAL, Project.name, "Shop", { folder: pi.server.home });
    const ids = [shop];
    for (const [name, words, answer] of [["Stamps", "Which glue?", "Take the wheat paste, <b>it</b> comes off again."], ["Wheat paste", "And here?", "Any will do."], ["Envelopes", "And there?", "The wheat paste as well."]] as const) {
      const provider = await testModelProvider(pi.server, { workspace: shop as never, by: ann as never, script: [answer], name: `Faux ${name}` }, context);
      const id = await make(shop, SessionWorkspace.name, name, { model: { provider, model: "faux-1", thinking: "off" } });
      ids.push(id);
      await pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, id)).feed, "send")!.submit({ parts: [words], whenBusy: "followUp", requestId: id as never }, ctx));
      await until(async () => ((await search(answer)).results as { sessionId: string }[]).some(({ sessionId }) => sessionId === id));
    }
    const old = ids.at(-1)!;
    await pi.as(ann, (ctx) => archive(ctx as Ctx, old));
    await until(() => readdirSync(join(pi.server.dataDir, "workers", old)).join() === "store.sqlite");
    const text = ids.reduce((words, id, at) => words.replaceAll(id, `<${at}>`), JSON.stringify(await search("wheat paste"))).replaceAll(/"(createdAt|lastActivity|lastAgentReplyAt)":\d+/g, '"$1":0');
    assert.equal(text, ANSWER);
  } finally {
    close();
    await pi.close();
  }
});
