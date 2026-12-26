// "This session": the files a chat's own calls touched, in a real Pi Roam with a made-up model.

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { placesNow, sessionsNow } from "../phone/places.ts";
import { sessionSocket } from "../phone/socket.ts";
import { sessionChanges, sessionDiff } from "../phone/touched.ts";
import { ALLOWED, GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let project: string;
let chat: string;
const folder = realpathSync(mkdtempSync(join(tmpdir(), "oppi-touched-")));

const local = () => ({ home: pi.server.home, dataDir: pi.server.dataDir });
const asServer = (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never;
const make = async (kind: string, name: string, input: object, under = GLOBAL) =>
  (await pi.at(ann, under, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;

/** Opens the chat on a phone, says `words` if any, and gives the newest `changeStats` once `is` holds for it. */
const opened = (words: string | undefined, is: (stats: JsonRecord, session: JsonRecord) => unknown) =>
  pi.as(ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (frame: string) => void frames.push(JSON.parse(frame) as JsonRecord) });
    await sessionSocket(socket as never, { params: { session: chat } } as never, ctx as Ctx, "epoch", asServer, local());
    if (words) socket.emit("message", JSON.stringify({ type: "prompt", sharing: ALLOWED, message: words, clientTurnId: words, requestId: "r1" }));
    try {
      for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const session = frames.findLast((frame) => frame.session !== undefined)?.session as JsonRecord | undefined;
        const stats = session?.changeStats as JsonRecord | undefined;
        if (session && stats && is(stats, session)) return stats;
        if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
      }
    } finally {
      socket.readyState = 3;
      socket.emit("close");
    }
  });
const asks = (who: PagePerson, path = "") =>
  pi.as(who, async (ctx) => {
    const request = { params: { workspace: project, session: chat }, query: new URLSearchParams({ path }) } as unknown as HttpRequest;
    return path === "" ? sessionChanges(request, ctx as Ctx) : sessionDiff(request, pi.server.port, ctx as Ctx, local());
  }) as Promise<any>;

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  const { signIn } = await pi.as(ann, async (ctx) =>
    (await ctx.get(SignIns, {})).issue({ person: ann.person, name: ann.name, provider: "test", subject: "ann", label: "Test", kind: "device" }, ctx),
  );
  ann = { ...ann, signIn } as PagePerson;
  mkdirSync(join(folder, "beds"));
  writeFileSync(join(folder, "plan.md"), "beans\npeas\n");
  writeFileSync(join(folder, "beds/north.md"), "one\n");
  const [global] = (await pi.as(ann, placesNow)).keys();
  const script = [
    callAnswer("edit", { path: "plan.md", edits: [{ oldText: "peas", newText: "carrots" }] }),
    callAnswer("write", { path: "new.md", content: "new\n" }),
    callAnswer("codemode", { code: `await tools.edit({ path: "beds/north.md", edits: [{ oldText: "one", newText: ${JSON.stringify("two".repeat(200))} }] }); return await tools.read({ path: "plan.md" });` }),
    callAnswer("bash", { command: "echo by-shell > shell.md" }),
    "Planted.",
    callAnswer("write", { path: "new.md", content: "newer\n" }),
    "Again.",
  ];
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script }, context);
  project = await make(Project.name, "Garden", { folder });
  chat = await make(SessionWorkspace.name, "Chat", { model: { provider, model: "faux-1", thinking: "off" } }, project);
});
after(async () => {
  await pi.close();
  rmSync(folder, { recursive: true, force: true });
  assert.deepEqual(pi.errors(), []);
});

it("tells the phone what the chat's edit and write calls touched, in scripts too, and never what a shell did", async () => {
  const stats = await opened("Plant", ({ filesChanged }, { status }) => filesChanged === 3 && status === "ready");
  assert.deepEqual(stats, { mutatingToolCalls: 3, filesChanged: 3, changedFiles: ["plan.md", "new.md", "beds/north.md"] });
  assert.equal(readFileSync(join(folder, "shell.md"), "utf8"), "by-shell\n");
  assert.deepEqual((await asks(ann)).files, [{ path: "plan.md" }, { path: "new.md" }, { path: "beds/north.md" }]);
});

it("counts on with the next turn, and keeps the count in the rows", async () => {
  const { mutatingToolCalls, filesChanged } = await opened("Again", (stats, { status }) => stats.mutatingToolCalls === 4 && status === "ready");
  assert.deepEqual([mutatingToolCalls, filesChanged], [4, 3]);
  const row = (await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).find(({ id }) => id === chat);
  assert.deepEqual((row?.changeStats as JsonRecord).filesChanged, 3);
});

it("shows a file as the chat's own calls changed it", async () => {
  // Somebody else's change since: not the chat's.
  writeFileSync(join(folder, "plan.md"), "beans\ncarrots\nleeks\n");
  const diff = await asks(ann, "plan.md");
  assert.deepEqual([diff.addedLines, diff.removedLines, diff.revisionCount], [1, 1, 1]);
  assert.deepEqual(diff.hunks[0].lines.map(({ kind, text }: JsonRecord) => [kind, text]), [["context", "beans"], ["removed", "peas"], ["added", "carrots"], ["context", "leeks"]]);
  assert.equal((await asks(ann, "new.md")).currentText, "newer\n");
  // Roam keeps no whole text of a script's call; the app takes Git's diff then, as for a file the chat never touched.
  for (const path of ["beds/north.md", "shell.md"]) assert.equal((await asks(ann, path)).status, 404, path);
});

it("shows it for a file of many megabytes too, and refuses one of too many lines or bytes each time", async () => {
  const row = "a line of the season's long list of beds\n";
  writeFileSync(join(folder, "plan.md"), `beans\ncarrots\n${row.repeat(230_000)}`);
  const diff = await asks(ann, "plan.md");
  assert.deepEqual([diff.addedLines, diff.removedLines, diff.currentText.length > 9_000_000], [1, 1, true]);
  // More often than a phone may hold texts at once.
  for (const text of ["\n".repeat(400_000), "x".repeat(10 * 1024 * 1024 + 1)]) {
    writeFileSync(join(folder, "plan.md"), text);
    for (let times = 0; times < 9; times += 1) assert.equal((await asks(ann, "plan.md")).status, 413);
  }
});

it("tells nobody else, though it was read for its person before", async () => {
  const mallory = await person(pi.server, { name: "Mallory", in: [await make(Project.name, "Other", { folder }) as never], role: "editor" }, context);
  await assert.rejects(asks(mallory), /not available/);
  assert.equal((await asks(mallory, "plan.md")).status, 404);
  const eve = await person(pi.server, { name: "Eve", in: [project as never], role: "viewer" }, context);
  const row = (await pi.as(eve, (ctx) => sessionsNow(ctx as Ctx, project))).find(({ id }) => id === chat);
  assert.ok(row);
  assert.equal(row.changeStats, undefined);
});
