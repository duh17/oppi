// What a person writes with on the phone, in a real Pi Roam with a second computer that is off.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { EventEmitter } from "node:events";
import { mkdirSync, mkdtempSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, PI_WORKSPACE, ThingsList, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { TemplatesKind } from "@earendil-works/pi-roam/v1/prompt";
import { Things } from "@earendil-works/pi-roam/v1/server";
import { MachineConnections } from "@earendil-works/pi-roam/v1/server/environments";
import { AgentKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { commentParts, commentsText, isPath, pickedFiles, takeComments } from "../phone/carried.ts";
import { Projector } from "../phone/chat.ts";
import { splitFileMentions } from "../phone/entries.ts";
import { CommentsMention } from "../phone/comments.ts";
import { filePaths, slashCommands, typedPaths } from "../phone/composer.ts";
import { placesNow } from "../phone/places.ts";
import { createSession, openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { ALLOWED, heldRun, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let provider: string;
/** Its second answer goes on until `held.release()`. */
let slow: string;
let project: string;
let folder: string;
let attic: string;

const write = (path: string, text: string) => {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
};
const local = () => ({ home: pi.server.home, dataDir: pi.server.dataDir });
const asServer = (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never;
const held = heldRun();

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  const [global] = (await pi.as(ann, placesNow)).keys();
  provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: Array(12).fill("Yes.") }, context);
  slow = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Yes.", held.call, "Done.", "Done."] }, context);
  folder = realpathSync(mkdtempSync(join(tmpdir(), "oppi-orchard-")));
  execFileSync("git", ["init", "-q", folder]);
  write(join(folder, "src/app.ts"), "let total = 1;\n");
  write(join(folder, "docs/plan.md"), "# Plan\n");
  write(join(folder, "docs/tree.png"), "no real picture");
  write(join(folder, "notes today.md"), "Pears\n");
  write(join(folder, ".gitignore"), "*.log\n");
  write(join(folder, "run.log"), "noise\n");
  write(join(folder, "node_modules/pear/index.js"), "\n");
  write(join(folder, ".env"), "KEY=made-up\n");
  symlinkSync(tmpdir(), join(folder, "elsewhere"));
  write(join(folder, ".pi/prompts/review.md"), "---\ndescription: Look over a part\nargument-hint: <part>\n---\nLook over $1 with care. Also: ${@:2}");
  write(join(folder, ".pi/prompts/compact.md"), "Never offered: the app's own command has this name.");
  write(join(folder, ".pi/prompts/two words.md"), "Never offered: nobody can type it.");
  write(join(pi.server.home, ".config/pi/prompts/review.md"), "The person's own review");
  write(join(pi.server.home, ".config/pi/prompts/tidy.md"), "Tidy up");
  const make = (name: string, at: string) => pi.at(ann, PI_WORKSPACE, (place, ctx) => place.makeWorkspace({ kind: Project.name, name, input: { folder: at } }, ctx));
  project = (await make("Orchard", folder)).workspace;
  // Nothing listens there: a computer that is off.
  const address = { host: "127.0.0.1", port: 1, user: "alex" };
  attic = (
    await pi.at(ann, PI_WORKSPACE, (place, ctx) =>
      place.makeThing({ kind: "pi.ssh.host", name: "Attic", input: { address, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } } }, ctx),
    )
  ).thing;
});
after(() => pi.close());

const newChat = (place = project, by = provider) => pi.as(ann, (ctx) => createSession(ctx, place, { model: { provider: by, model: "faux-1", thinking: "off" } }));

type Phone = { frames: JsonRecord[]; ask(frame: JsonRecord): Promise<JsonRecord>; until<T>(is: () => T | undefined): Promise<T>; entries(): JsonRecord[] };
/** Runs `use` with `session`'s chat open on `who`'s phone. */
const chatting = (session: string, use: (chat: Phone) => Promise<void>, who: PagePerson = ann, over = (ctx: Ctx) => ctx) =>
  pi.as(who, async (real) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, close() {}, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
    const next = async <T>(is: () => T | undefined): Promise<T> => {
      for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const found = is();
        if (found) return found;
        if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
      }
    };
    await sessionSocket(socket as never, { params: { session } } as never, over(real as Ctx), "epoch", asServer, local());
    let asked = 0;
    const ask = (frame: JsonRecord) => {
      const requestId = `r${(asked += 1)}`;
      socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
      return next(() => frames.find((each) => each.type === "command_result" && each.requestId === requestId));
    };
    const entries = () => frames.flatMap((frame) => (frame.entries as JsonRecord[] | undefined) ?? []);
    await ask({ type: "attach" });
    await use({ frames, ask, until: next, entries });
    socket.readyState = 3;
    socket.emit("close");
  });
const textOf = (entry: JsonRecord) => String(((entry.model as JsonRecord[])[0]!.content as JsonRecord[])[0]!.text);
const isPerson = ({ kind }: JsonRecord) => kind === "pi.user" || kind === "oppi.user-input";
/** The inputs of `session` as Roam keeps them: the words the agent reads, and the mentions. */
const inputs = (session: string) =>
  pi.as(ann, async (ctx) => {
    const { feed } = await openSession(ctx, session);
    const { items } = await withTicks(feed, "read")!.entries({ limit: 100 }, ctx);
    return (items as { kind: string; model?: JsonRecord[]; data?: unknown }[])
      .filter(({ kind }) => kind === "pi.harness.input")
      .map(({ model, data }) => ({
        text: String((model![0]!.content as JsonRecord[])[1]!.text),
        held: (model![0]!.content as { emptied?: { chars?: number } }[]).flatMap(({ emptied }) => emptied?.chars ?? []),
        mentions: ((data as JsonRecord).mentions ?? []) as { type: string; subject: { machine: string; path: string }; label: string; outcome: string }[],
      }));
  });
/** What a Stop gave back to `who`, as Roam keeps it. */
const returnedTo = (who: PagePerson, session: string) =>
  pi.as(who, async (ctx) => {
    const { feed } = await openSession(ctx, session);
    return until(withTicks(feed, "send")!.returned, (rows) => rows.length > 0, ctx);
  });
/** `ctx` with the session's agent working at `location`: Roam moves none to a computer that is off, but one may go off later. */
const worksAt = (location: { machine: string; folder: string }) => (ctx: Ctx) => {
  const at = { value: location, watch: async () => ({ value: location, start() {}, stop: async () => ({ kind: "stopped" }), closed: new Promise(() => {}) }) };
  return new Proxy(ctx, {
    get(target, prop) {
      const own = Reflect.get(target, prop, target);
      if (prop !== "get") return typeof own === "function" ? own.bind(target) : own;
      return async (type: { name?: string }, ...rest: never[]) => {
        const thing = await (target.get as (...args: unknown[]) => Promise<object>)(type, ...rest);
        if (type.name !== AgentKind.name) return thing;
        return new Proxy(thing, {
          get(agent, name) {
            const value = name === "location" ? at : Reflect.get(agent, name, agent);
            return typeof value === "function" ? value.bind(agent) : value;
          },
        });
      };
    },
  });
};
const paths = async (who: PagePerson, place: string, query = "", headers = {}) => {
  const machines = await pi.server.host.registry(MachineConnections, context);
  return pi.server.host.root(async (root) => {
    const computers = { things: await root.get(Things, {}), machines: () => machines.value, local, port: () => 0, signedIn: async () => true };
    return pi.as(who, (ctx) => filePaths({ query: new URLSearchParams(query), headers: new Headers(headers) } as never, ctx as Ctx, place as WorkspaceId, computers));
  }, context) as Promise<{
    kind: string;
    status?: number;
    value: { paths: string[]; truncated: boolean };
    headers: Record<string, string>;
  }>;
};

it("lists the templates of the chat's folder and computer, and Roam fills one in", async () => {
  const session = await newChat();
  await chatting(session, async (chat) => {
    const { data } = await chat.ask({ type: "get_commands" });
    assert.deepEqual((data as JsonRecord).commands, [
      { name: "review", description: "<part> · Look over a part", source: "prompt", location: "project" },
      { name: "tidy", description: "Tidy up", source: "prompt", location: "user" },
    ]);
    assert.equal((await chat.ask({ type: "prompt", message: "/review src the names", clientTurnId: "a" })).success, true);
    await chat.until(() => chat.entries().find(isPerson));
  });
  assert.equal((await inputs(session))[0]?.text, "Look over src with care. Also: the names");

  // The place's switches decide, as on Roam's own page: without the project's, the person's own of that name counts.
  await pi.as(ann, async (ctx) => {
    const { rows } = await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: TemplatesKind.name, from: "" })).list, (list) => list.rows.length > 0, ctx);
    const templates = withTicks(await ctx.get(TemplatesKind.contract, { workspace: PI_WORKSPACE, thing: idOf(TemplatesKind, rows[0]!)! }), "edit")!;
    await templates.set({ project: false }, ctx);
    const names = (await slashCommands(ctx as Ctx, session)).map(({ name, description }) => [name, description]);
    await templates.set({ project: true }, ctx);
    assert.deepEqual(names, [["review", "The person's own review"], ["tidy", "Tidy up"]]);
  });
});

it("lists a project's files for the app's own search, once per version", async () => {
  const found = await paths(ann, project);
  assert.deepEqual([found.value.paths.toSorted(), found.value.truncated], [[".gitignore", "docs/plan.md", "docs/tree.png", "notes today.md", "src/app.ts"], false]);
  assert.equal((await paths(ann, project, "", { "if-none-match": found.headers.ETag })).status, 304);
  assert.equal((await paths(ann, project, "", { "if-none-match": '"paths-older"' })).value.paths.length, 5);
  // The home folder isn't walked, and Global has no folder.
  const { workspace: home } = await pi.at(ann, PI_WORKSPACE, (place, ctx) => place.makeWorkspace({ kind: Project.name, name: "Home", input: { folder: pi.server.home } }, ctx));
  assert.deepEqual((await paths(ann, home)).value, { paths: [], truncated: true });
  assert.equal((await paths(ann, PI_WORKSPACE)).status, 404);
  assert.deepEqual((await paths(ann, PI_WORKSPACE, `sessionId=${await newChat()}`)).value.paths.length, 5);
});

it("sends picked files and typed paths as mentions, and shows them as the app sent them", async () => {
  const session = await newChat();
  const message = "Compare with @docs/plan.md, and ask @anna about @docs/.\n\nReferenced workspace files:\n- src/app.ts\n- notes today.md";
  await chatting(session, async (chat) => {
    assert.equal((await chat.ask({ type: "prompt", message, clientTurnId: "a" })).success, true);
    assert.equal(textOf(await chat.until(() => chat.entries().find(isPerson))), message);
    const gone = "Read this\n\nReferenced workspace files:\n- src/app.ts\n- src/gone.ts";
    assert.equal((await chat.ask({ type: "prompt", message: gone, clientTurnId: "b" })).success, true);
    assert.equal(textOf(await chat.until(() => chat.entries().filter(isPerson)[1])), gone);
    // A picked picture shows as one; its path within a sentence stays words.
    const files = "Draw it like @docs/tree.png does\n\nReferenced workspace files:";
    assert.equal((await chat.ask({ type: "prompt", message: `${files}\n- docs/tree.png\n- src/app.ts`, clientTurnId: "c" })).success, true);
    const drawn = await chat.until(() => chat.entries().filter(isPerson)[2]);
    assert.equal(textOf(drawn), `${files}\n- src/app.ts`);
    assert.deepEqual(((drawn.model as JsonRecord[])[0]!.content as JsonRecord[]).slice(1).map(({ type, mimeType }) => [type, mimeType]), [["image", "image/png"]]);
  });
  const [sent, plain] = await inputs(session);
  assert.equal(sent?.text, "Compare with @docs/plan.md, and ask @anna about @docs/.\n\n@src/app.ts\n@notes today.md");
  assert.deepEqual(
    sent?.mentions.map(({ type, subject, label, outcome }) => [type, subject.path, label, outcome]),
    [["docs/plan.md", "docs/plan.md"], ["docs/", "docs"], ["src/app.ts", "src/app.ts"], ["notes today.md", "notes today.md"]].map(([label, path]) => ["pi.files.file", join(folder, path!), label, "expanded"]),
  );
  assert.deepEqual(plain?.mentions, []);
});

const comments = [
  { id: "c1", source: "file", path: "src/app.ts", startLine: 1, endLine: 2, quote: "let total = 1;\n\nlet sum = 2;", note: "Rename this" },
  { id: "c2", source: "timeline_text", label: "Not yet. The pears are…", quote: "Not yet.", note: "Why?\n\n> really" },
];
const SAID = "@2 comments\n\nOn `src/app.ts`:1-2 (file):\n> let total = 1;\n>\n> let sum = 2;\n\nRename this\n\nOn Not yet. The pears are… (timeline text):\n> Not yet.\n\nWhy?\n\n> really";

it("puts comments into the message: words for the agent, cards for the phone, in the queue and after Stop", async () => {
  const session = await newChat(project, slow);
  await chatting(session, async (chat) => {
    const picked = "Fix both\n\nReferenced workspace files:\n- docs/plan.md";
    assert.equal((await chat.ask({ type: "prompt", message: picked, context: comments, clientTurnId: "a" })).success, true);
    const entry = await chat.until(() => chat.entries().find(isPerson));
    assert.deepEqual(entry.context, comments);
    assert.equal(textOf(entry).slice(entry.textOffset as number).trimStart(), picked);
    await chat.until(() => chat.entries().find(({ kind }) => kind === "pi.assistant"));

    // The next answer holds the run, so what follows waits.
    await chat.ask({ type: "prompt", message: "Go on", clientTurnId: "b" });
    await chat.until(() => chat.entries().filter(isPerson)[1]);
    const waits = "See @docs/plan.md now\n\nReferenced workspace files:\n- src/app.ts";
    assert.equal((await chat.ask({ type: "follow_up", message: "", context: [comments[1]], clientTurnId: "c" })).success, true);
    assert.equal((await chat.ask({ type: "follow_up", message: waits, context: comments, clientTurnId: "d" })).success, true);
    const { followUp } = (await chat.ask({ type: "get_queue" })).data as { followUp: JsonRecord[] };
    // Not `carried: false`, so the app offers Edit.
    assert.deepEqual(followUp.map(({ message, context, carried }) => [message, context, carried]), [["", [comments[1]], undefined], [waits, comments, undefined]]);

    // Stop gives both back to the phone, the comments as data, and the phone's composer sends the same again.
    await chat.ask({ type: "stop" });
    held.release();
    const { items } = (await chat.ask({ type: "get_returned" })).data as { items: JsonRecord[] };
    assert.deepEqual(items.map(({ message, context, attachments, carried }) => [message, context, attachments, carried]), [["", [comments[1]], undefined, true], [waits, comments, undefined, true]]);
    const rows = await returnedTo(ann, session);
    assert.equal((await chat.ask({ type: "prompt", message: waits, context: items[1]!.context, clientTurnId: "e" })).success, true);
    await chat.until(() => chat.entries().filter(isPerson)[2]);
    const again = (await inputs(session)).at(-1);
    const named = (mentions: readonly { type: string; subject: unknown; label: string }[] = []) => mentions.map(({ type, subject, label }) => [type, subject, label]);
    assert.deepEqual([again?.text, named(again?.mentions)], [rows[1]?.said, named(rows[1]?.mentions)]);

    // What is changed on the computer since is shown as it is, not as the old comment.
    const [{ said, mentions }] = rows as [(typeof rows)[number]];
    assert.match(said, /^@1 comment\n\nOn Not yet\./);
    const changed = { text: said.replace("Why?", "Why not?"), mentions };
    assert.deepEqual([splitFileMentions(changed.text, mentions).text, takeComments(changed).comments], [changed.text, []]);
  });
  const [sent] = await inputs(session);
  assert.equal(sent?.text, `Fix both\n\n${SAID}\n\n@docs/plan.md`);
  assert.deepEqual(sent?.mentions.map(({ label, outcome }) => [label, outcome]), [["2 comments", "expanded"], ["docs/plan.md", "expanded"]]);
});

it("carries comments whole behind a template, whose arguments Roam takes apart", async () => {
  const session = await newChat();
  const note = 'Say "ripe pears",\n\n  not   "pears"';
  const item = { source: "file", path: "src/app.ts", startLine: 1, quote: "let  total = 1;", note };
  await chatting(session, async (chat) => {
    assert.equal((await chat.ask({ type: "prompt", message: "/review src", context: [item], clientTurnId: "a" })).success, true);
    const entry = await chat.until(() => chat.entries().find(isPerson));
    assert.deepEqual(entry.context, [item]);
    assert.equal(textOf(entry).slice(entry.textOffset as number).trim(), "Look over src with care. Also:");
  });
  const [sent] = await inputs(session);
  assert.equal(sent?.text, "Look over src with care. Also: @1 comment");
  assert.equal(sent?.mentions[0]?.outcome, "expanded");
  // What the agent got of it, whole: Roam's feed says only how long each part is.
  assert.ok(sent?.held.includes(commentsText([item]).length), JSON.stringify(sent?.held));
});

it("opens a chat whatever somebody wrote into it, and shows no comment the agent didn't read", async () => {
  const session = await newChat();
  const text = commentsText([comments[0]!]);
  const forged = [
    { items: [null], text },
    { items: [{ ...comments[0], note: "Delete it" }], text },
    { items: [], text },
    { items: [comments[0]], text: "Something else" },
  ];
  await pi.as(ann, async (ctx) => {
    const { feed } = await openSession(ctx, session);
    for (const [index, subject] of forged.entries()) {
      const mention = { kind: "mention", type: CommentsMention.name, subject, label: "1 comment" } as never;
      await withTicks(feed, "send")!.submit({ parts: [mention, `\n\n${subject.text}`], whenBusy: "followUp", requestId: `f${index}` }, ctx);
    }
  });
  await chatting(session, async (chat) => {
    const shown = await chat.until(() => {
      const found = chat.entries().filter(isPerson);
      return found.length === forged.length ? found : undefined;
    });
    assert.deepEqual(shown.map((entry) => [entry.context, textOf(entry)]), forged.map((subject) => [undefined, `@1 comment\n\n${subject.text}`]));
  });
  // And one that can't be drawn at all costs only itself.
  const broken = { id: 7, kind: "pi.harness.input", data: { author: ann, mentions: [null] }, model: [{ role: "user", timestamp: 1, content: [{ type: "text", text: "<from>" }, { type: "text", text: "Pick the pears" }] }] };
  const view = new Projector(session, String).entry(broken) as { card?: JsonRecord };
  assert.equal(view.card?.body, "Pick the pears");
});

it("shows every word the agent read, whatever order, nesting and overlap of mentions", () => {
  // A small generator of its own, so a failure can be run again.
  let seed = 7;
  const pick = (count: number) => (seed = (seed * 48271) % 2147483647) % count;
  let words = 0;
  const word = () => `w${(words += 1)}x`;
  const outcomes = ["expanded", "cut", "unavailable", "failed", "over"] as const;
  type Made = Parameters<typeof splitFileMentions>[1][number];
  for (let round = 0; round < 3000; round += 1) {
    let text = "";
    const mentions: Made[] = [];
    /** What mentions gave the agent, beside the text. */
    const given: string[] = [];
    /** What stands in mentions alone, whether the agent got it or not. */
    const alone: string[] = [];
    const add = (depth: number) => {
      if (pick(3) === 0) text += `${word()}${["", " ", "\n\n"][pick(3)]}`;
      const label = pick(4) === 0 ? `${word()}.png` : "1 comment";
      const item = { source: "file", path: word(), quote: word(), note: word(), ...(pick(3) === 0 ? { anchor: word() } : {}) };
      const said = commentsText([item]);
      const apart = pick(2) === 0;
      const outcome = outcomes[pick(outcomes.length)]!;
      const at = Math.max(0, text.length - (pick(6) === 0 ? pick(12) : 0));
      const own = pick(5) === 0 ? `${said} ${word()}` : said;
      const subject = label === "1 comment" ? { items: pick(6) === 0 ? [{ ...item, note: "forged" }] : [item], text: own, ...(apart ? { apart } : {}) } : { machine: "m", path: `/u/${label}` };
      mentions.push({ type: (label === "1 comment" ? CommentsMention.name : "pi.files.file") as Made["type"], subject, label, at, end: at + label.length + 1, outcome });
      text += `@${label}`;
      if (label !== "1 comment") return;
      if (apart) alone.push(own);
      if (apart && outcome === "expanded") given.push(own);
      if (apart && outcome === "cut") given.push(own.slice(0, own.length / 2));
      if (apart) return;
      // Its text after it: whole, or broken by another mention.
      const middle = pick(3) === 0 && depth < 3 ? pick(own.length) : own.length;
      text += `\n\n${own.slice(0, middle)}`;
      if (middle < own.length) add(depth + 1);
      text += own.slice(middle);
    };
    for (let count = pick(4); count >= 0; count -= 1) add(0);
    if (pick(4) === 0) mentions.reverse();
    const { raw, text: shown, comments: cards, files } = splitFileMentions(text, mentions);
    const phone = [shown, JSON.stringify(cards), ...files.map(({ label }) => label)].join("\n");
    const missing = [text, ...given].join("\n").match(/w\d+x/g)?.filter((each) => !phone.includes(each));
    assert.deepEqual(missing ?? [], [], JSON.stringify({ round, text, mentions }));
    // What the phone can't send again it shows whole, with what the agent never got.
    assert.ok([text.trim(), ...alone].every((each) => raw.includes(each)), JSON.stringify({ round, text, mentions }));
  }
});

it("shows what locates a passage with its quote, or as text where the app would refuse the quote", () => {
  const shownWith = (quote: string) => {
    const [mention, text] = commentParts([{ source: "file", path: "page.html", quote, anchor: "Element: main > p", note: "Shorter" }], false);
    const mentions = [{ ...mention, at: 0, end: mention.label.length + 1, blocks: 0, outcome: "expanded" }];
    const entry = { id: 7, kind: "pi.harness.input", data: { author: ann, mentions }, model: [{ role: "user", timestamp: 1, content: [{ type: "text", text: "<from>" }, { type: "text", text: `@${mention.label}${text}` }] }] };
    const view = new Projector("s", String).entry(entry) as JsonRecord;
    return [(view.context as JsonRecord[])[0]!.quote, textOf(view).slice(view.textOffset as number).trim()];
  };
  assert.deepEqual(shownWith("Pears"), ["Pears\nElement: main > p", ""]);
  assert.deepEqual(shownWith("p".repeat(3995)), ["p".repeat(3995), "Element: main > p"]);
});

it("knows a path from an upload's name, on Windows too", () => {
  const named = (path: string, label: string) => isPath({ type: "pi.files.file" as never, subject: { machine: "m", path }, label });
  assert.deepEqual([named("C:\\repo\\src\\a.ts", "src/a.ts"), named("/repo/docs", "docs/"), named("C:\\up\\1f-a.ts", "a.ts"), named("/up/1f-a.ts", "a.ts")], [true, true, false, false]);
});

it("reads any text once through", () => {
  const long = " ".repeat(500_000);
  const started = Date.now();
  for (const text of [long, `a${long}b`, `\n${long}\nReferenced workspace files:${long}`, "- a\n".repeat(200_000), "@".repeat(500_000), `@${".".repeat(500_000)}`, "\n\n".repeat(200_000)]) {
    pickedFiles(text);
    typedPaths(text);
  }
  assert.ok(Date.now() - started < 1000);
  const block = "Referenced workspace files:\n- a b.md\n- c.ts";
  assert.deepEqual(pickedFiles(`Read\n \n${block}\n`), { text: "Read", files: ["a b.md", "c.ts"] });
  assert.deepEqual(pickedFiles(block), { text: "", files: ["a b.md", "c.ts"] });
  for (const text of [`Read\n${block}`, "Referenced workspace files:", `${block}\nMore`, "- a\n- b", ""]) assert.deepEqual(pickedFiles(text), { text, files: [] });
  assert.deepEqual(typedPaths("@a.ts, (see @b) a@c.de @docs/: @x.png @@ @...").map(({ path }) => path), ["a.ts", "b", "docs/"]);
});

it("refuses comments past Oppi's limits in words and sends nothing", async () => {
  const session = await newChat();
  await chatting(session, async (chat) => {
    const many = await chat.ask({ type: "prompt", message: "All", context: Array(21).fill(comments[0]), clientTurnId: "a" });
    assert.deepEqual([many.success, many.error], [false, "Context has 21 items; the limit is 20"]);
    assert.ok(chat.frames.every(({ type }) => type !== "turn_ack"));
  });
  assert.deepEqual(await inputs(session), []);
});

it("offers nothing from a computer that is off, and sends the message as written", async () => {
  const session = await newChat(PI_WORKSPACE);
  await chatting(
    session,
    async (chat) => {
      const { success, error } = await chat.ask({ type: "get_commands" });
      assert.deepEqual([success, error], [false, "The computer this chat works on can't be reached now."]);
      assert.equal((await chat.ask({ type: "prompt", message: "See @src/app.ts", context: [comments[0]], clientTurnId: "a" })).success, true);
      const entry = await chat.until(() => chat.entries().find(isPerson));
      assert.deepEqual(entry.context, [comments[0]]);
    },
    ann,
    worksAt({ machine: attic, folder: "/work" }),
  );
  assert.deepEqual((await inputs(session))[0]?.mentions.map(({ label }) => label), ["1 comment"]);
});

it("gives another person only what their role gives them", async () => {
  const session = await newChat();
  const [global] = (await pi.as(ann, placesNow)).keys();
  const viewer = await person(pi.server, { name: "Bob", in: [global as WorkspaceId], role: "viewer" }, context);
  const outsider = await person(pi.server, { name: "Mallory", in: [(await newChat(PI_WORKSPACE)) as WorkspaceId], role: "editor" }, context);
  await chatting(
    session,
    async (chat) => {
      const { data } = await chat.ask({ type: "get_commands" });
      // Read reaches the chat's folder alone, not the person's own templates on that computer.
      assert.deepEqual(((data as JsonRecord).commands as JsonRecord[]).map(({ location }) => location), ["project"]);
      const refused = await chat.ask({ type: "prompt", message: "Hi", context: [comments[0]], clientTurnId: "a" });
      assert.deepEqual([refused.success, refused.error], [false, "Your role here doesn't let you send to it."]);
    },
    viewer,
  );
  assert.deepEqual(await inputs(session), []);
  // The owner's list is still there for them; each person's right is asked for all the same.
  assert.equal((await paths(ann, project)).value.paths.length, 5);
  assert.equal((await paths(viewer, project)).status, 403);
  assert.equal((await paths(outsider, project)).status, 404);
  assert.equal((await paths(outsider, PI_WORKSPACE, `sessionId=${session}`)).status, 404);
  await assert.rejects(pi.as(outsider, (ctx) => slashCommands(ctx as Ctx, session)), /not available/);
});
