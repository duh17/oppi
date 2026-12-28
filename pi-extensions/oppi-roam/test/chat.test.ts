import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { inputDraft } from "@earendil-works/pi-roam/v1/harness";
import { activeEntries, ChatStream, type Frame, Projector, type View } from "../phone/chat.ts";
import type { Entry } from "../core/oppi.js";
import { attachmentId, attachmentTarget } from "../phone/entries.ts";
import type { Asked, Kind } from "../phone/named.ts";
import { type Look, SaidPaths } from "../phone/said-paths.ts";

const person = { kind: "person", person: "p1", name: "Ann" };
const said = (id: number, text: string, mentions: object[] = [], extra: object[] = []): Entry => ({
  id,
  kind: "pi.harness.input",
  data: { author: person, ...(mentions.length ? { mentions } : {}) },
  model: [{ role: "user", timestamp: 1, content: [{ type: "text", text: "<sender/>" }, { type: "text", text }, ...extra] }],
});
const answered = (id: number, text: string): Entry => ({
  id,
  kind: "pi.assistant",
  model: [{ role: "assistant", timestamp: 2, stopReason: "stop", content: [{ type: "text", text }] }],
});
const stream = (view: View, paths?: SaidPaths) => {
  const frames: Frame[] = [];
  const chat = new ChatStream(1, view, new Projector("s1", (thing) => `name-of-${thing}`), (frame) => frames.push(frame), undefined, paths);
  return { chat, frames };
};
const settled = () => new Promise((resolve) => setTimeout(resolve, 150));

describe("the paths of a chat's messages", () => {
  const there: Record<string, Kind> = { "src/app.ts": "file", "docs/": "directory" };
  const view = (...texts: string[]): View => ({ entries: texts.map((text, at) => answered(at + 3, text)), docs: {} });
  const pathsOf = (frame: Frame | undefined) => (frame?.entries as { paths?: object }[] | undefined)?.map(({ paths }) => paths);

  it("come with the messages: only what was found, by message, and nothing for one that names none", async () => {
    const asked: Asked[][] = [];
    const look: Look = async (paths, kinds) => {
      asked.push([...paths]);
      for (const [at, { path }] of paths.entries()) kinds[at] = there[path] ?? "none";
    };
    const { chat, frames } = stream(view("See `src/app.ts:12` and `docs/`, not `gone.ts`.", "No path here, `npm test`.", "`JSON.stringify` alone."), new SaidPaths(look));
    chat.attach({ type: "attach" } as never);
    await chat.sent();
    assert.deepEqual(pathsOf(frames[0]), [{ "src/app.ts": "file", "docs/": "directory" }, undefined, {}]);
    // The newest first, for the time may not be enough.
    const isNamed = true;
    assert.deepEqual(asked, [[{ path: "JSON.stringify", folders: [], isNamed }, { path: "src/app.ts", folders: ["docs/"], isNamed }, { path: "docs/", folders: ["src/"], isNamed }, { path: "gone.ts", folders: ["docs/", "src/"], isNamed }]]);
  });

  it("hold a message up for a moment at most, in its turn, and none while the computer is slow", async () => {
    let done: () => void = () => {};
    let isSlow = true;
    const slow = new SaidPaths((_, kinds) => new Promise((resolve) => {
      done = () => (kinds.fill("file"), resolve());
      // The newest is found in time.
      if (isSlow) kinds[0] = "directory";
      else done();
    }), 40);
    const first = view("See `src/app.ts`.", "In `docs/`.");
    const { chat, frames } = stream(first, slow);
    const start = performance.now();
    chat.attach({ type: "attach" } as never);
    assert.equal(frames.length, 0);
    // A page behind it waits for its turn, not for a look of its own.
    const page = chat.send({ type: "older", entries: [answered(1, "`docs/`")] } as never);
    await page;
    assert.ok(performance.now() - start < 400, "it waits for no computer");
    assert.deepEqual(frames.map(({ type }) => type), ["snapshot", "older"]);
    assert.deepEqual(pathsOf(frames[0]), [undefined, { "docs/": "directory" }]);
    chat.advance({ ...first, entries: [...first.entries, answered(5, "And `docs/`.")] });
    await settled();
    assert.deepEqual(pathsOf(frames[2]), [undefined]);
    isSlow = false;
    done();
    await settled();
    chat.advance({ ...first, entries: [...first.entries, answered(5, "And `docs/`."), answered(6, "`src/app.ts`")] });
    await settled();
    assert.deepEqual(pathsOf(frames[3]), [{ "src/app.ts": "file" }]);
  });

  it("are looked for as the chat opens, so that the app's first page has them", async () => {
    const asked: string[] = [];
    const slow: Look = async (paths, kinds) => {
      asked.push(...paths.map(({ path }) => path));
      await new Promise((resolve) => setTimeout(resolve, 60));
      kinds.fill("file");
    };
    let released = 0;
    const paths = new SaidPaths(slow, 40, async () => () => void (released += 1));
    const opened = view("See `src/app.ts`.");
    const { chat, frames } = stream(opened, paths);
    paths.begin(opened.entries as never);
    await new Promise((resolve) => setTimeout(resolve, 30));
    chat.attach({ type: "attach" } as never);
    await chat.sent();
    assert.deepEqual(pathsOf(frames[0]), [{ "src/app.ts": "file" }]);
    assert.deepEqual(asked, ["src/app.ts"]);
    paths.close();
    await settled();
    assert.equal(released, 1);
  });

  it("are left out where they can't be looked for, and never sent to a phone that looks at something else", async () => {
    const failing = stream(view("`src/app.ts`"), new SaidPaths(() => Promise.reject(new Error("off"))));
    failing.chat.attach({ type: "attach" } as never);
    await failing.chat.sent();
    assert.deepEqual(pathsOf(failing.frames[0]), [undefined]);
    const left = stream(view("`src/app.ts`"), new SaidPaths(async (_, kinds) => void kinds.fill("file")));
    left.chat.attach({ type: "attach" } as never);
    left.chat.detach();
    await settled();
    assert.deepEqual(left.frames, []);
  });
});

describe("a phone's chat", () => {
  it("shows a person's words without Roam's sender block, and their picture as an attachment", () => {
    const mention = { type: "pi.files.file", subject: { machine: "m", path: "/u/x-cat.png" }, label: "cat.png", at: 5, end: 13, blocks: 1, outcome: "expanded" };
    const { chat, frames } = stream({ entries: [said(3, "Look @cat.png", [mention], [{ type: "text", text: "" }])], docs: {} });
    chat.attach({});
    const [entry] = frames[0]?.entries as { kind: string; model: { content: Record<string, unknown>[] }[] }[];
    assert.equal(entry?.kind, "pi.user");
    assert.deepEqual(entry?.model[0]?.content[0], { type: "text", text: "Look" });
    assert.deepEqual(attachmentTarget((entry?.model[0]?.content[1]?.attachment as { id: string }).id), { kind: "mention", entry: 3, index: 0 });
  });

  it("formats trailing non-image file attachments as an Attached files block while leaving paths and inline mentions in prose", () => {
    const trailing = { type: "pi.files.file", subject: { machine: "m", path: "/u/x-notes.txt" }, label: "notes.txt", at: 6, end: 16, blocks: 1, outcome: "expanded" };
    const relPath = { type: "pi.files.file", subject: { machine: "m", path: "/repo/src/a.ts" }, label: "src/a.ts", at: 5, end: 14, blocks: 1, outcome: "expanded" };
    const inline = { type: "pi.files.file", subject: { machine: "m", path: "/u/x-a.txt" }, label: "a.txt", at: 4, end: 10, blocks: 1, outcome: "expanded" };
    const { chat, frames } = stream({
      entries: [
        said(3, "Check @notes.txt", [trailing], [{ type: "text", text: "" }]),
        said(4, "Read @src/a.ts", [relPath], [{ type: "text", text: "" }]),
        said(5, "See @a.txt please", [inline], [{ type: "text", text: "" }]),
      ],
      docs: {},
    });
    chat.attach({});
    const [first, second, third] = frames[0]?.entries as { model: { content: { text?: string }[] }[] }[];
    assert.equal(first?.model[0]?.content[0]?.text, "Check\n\nAttached files:\n- notes.txt: notes.txt");
    assert.equal(second?.model[0]?.content[0]?.text, "Read @src/a.ts");
    assert.equal(third?.model[0]?.content[0]?.text, "See @a.txt please");
  });

  it("shows the pictures a message holds in its order, by their place in it, then the mentioned ones, none twice", () => {
    const image = (ref: string) => ({ type: "image", mimeType: "image/png", ref, width: 4, height: 3 });
    // A mention's own picture stands at the message's end, for the agent.
    const mention = { type: "pi.files.file", subject: { machine: "m", path: "/u/cat.png" }, label: "cat.png", at: 5, end: 13, blocks: 2, outcome: "expanded" };
    const extra = [image("a"), { type: "text", text: "and" }, image("b"), { type: "text", text: "" }, image("c")];
    const { chat, frames } = stream({ entries: [said(3, "Look @cat.png", [mention], extra)], docs: {} });
    chat.attach({});
    const [entry] = frames[0]?.entries as { model: { content: Record<string, any>[] }[] }[];
    const [text, ...pictures] = entry?.model[0]?.content ?? [];
    assert.equal(text?.text, "Look\n\nand");
    assert.deepEqual(pictures.map(({ attachment }) => [attachment.id, attachment.width]), [["e3-0-2", 4], ["e3-0-4", 4], ["m3-0", undefined]]);
  });

  it("leaves out the lines that name pictures a moved message holds, also in the queue, and no others", () => {
    const image = { type: "image", mimeType: "image/png", ref: "a" };
    const lost = { type: "text", text: "[Not copied]" };
    const file = (name: string) => `- ${name}: .pi/attachments/s/t/${name}`;
    const block = (...names: string[]) => ["Attached files:", ...names.map(file)].join("\n");
    const shown = (text: string, ...extra: object[]) => {
      const entry = said(3, text, [], extra);
      const { chat, frames } = stream({ entries: [entry], docs: { "pi.inbox": { items: [{ id: 4, mode: "steer", content: entry.model?.[0]?.content, entry }] } } });
      chat.attach({});
      const { entries, docs } = frames[0] as unknown as { entries: { model: { content: { text: string }[] }[] }[]; docs: Record<string, { steering: { message: string }[] }> };
      const words = entries[0]?.model[0]?.content[0]?.text;
      assert.equal(docs["pi.inbox"]?.steering[0]?.message, words);
      return words;
    };
    assert.equal(shown(`Look\n\n${block("a.png")}`, image), "Look");
    assert.equal(shown(block("a: b.heic"), image), "");
    assert.equal(shown(`Look\n\n${block("a.png", "plan.pdf", "b.jpg")}`, image, image), `Look\n\n${block("plan.pdf")}`);
    // The one that is not there keeps its line.
    assert.equal(shown(`Look\n\n${block("a.png", "b.png")}`, lost, image), `Look\n\n${block("a.png")}\n\n[Not copied]`);
    for (const text of [block("a.png"), `Look\n\n${block("a.png", "b.png")}`]) assert.equal(shown(text, ...(text === block("a.png") ? [] : [image])), text);
    // Of a message that holds none, every line stays, its last one too.
    for (const text of ["Attached files:", "See\n\nAttached files:"]) for (const more of [[], [image], [lost]]) assert.equal(shown(text, ...more), [text, ...(more[0] === lost ? [lost.text] : [])].join("\n\n"));
    const mention = { type: "pi.files.file", subject: { machine: "m", path: "/u/cat.png" }, label: "cat.png", at: 16, end: 24, blocks: 1, outcome: "expanded" };
    const { chat, frames } = stream({ entries: [said(3, "Attached files: @cat.png", [mention], [image])], docs: {} });
    chat.attach({});
    assert.equal((frames[0]?.entries as { model: { content: { text: string }[] }[] }[])[0]?.model[0]?.content[0]?.text, "Attached files:");
    // A person's own words.
    for (const text of [`My list:\n${file("a.png")}`, `${block("a.png")}\nand more`, `So:\n${block("a.png")}`]) assert.equal(shown(text, image), text);
  });

  it("says of a waiting message that holds a picture itself that the phone can't send it again", () => {
    const image = { type: "image", mimeType: "image/png", ref: "a" };
    const mention = { type: "pi.files.file", subject: { machine: "m", path: "/u/cat.png" }, label: "cat.png", at: 5, end: 13, blocks: 0, outcome: "expanded" };
    const queued = (...extra: object[]) => {
      const entry = said(4, "Look @cat.png", [mention], extra);
      const { chat, frames } = stream({ entries: [], docs: { "pi.inbox": { items: [{ id: 4, mode: "steer", content: entry.model?.[0]?.content, entry }] } } });
      chat.attach({});
      const [item] = (frames[0]?.docs as unknown as Record<string, { steering: { message: string; carried?: boolean; attachments?: object[] }[] }>)["pi.inbox"]?.steering ?? [];
      return [item?.message, item?.carried, item?.attachments?.length];
    };
    assert.deepEqual(queued(), ["Look", undefined, 1]);
    assert.deepEqual(queued({ type: "text", text: "and" }), ["Look\n\nand", undefined, 1]);
    assert.deepEqual(queued(image), ["Look @cat.png", false, undefined]);
  });

  it("sends only what is new, and resumes from the newest entry the app holds", async () => {
    const first: View = { entries: [said(3, "Hi")], docs: { "pi.agent": { model: { provider: "t1", modelId: "m" } } } };
    const { chat, frames } = stream(first);
    chat.attach({});
    assert.equal((frames[0]?.docs as Record<string, { model: { provider: string } }>)["pi.agent"]?.model.provider, "name-of-t1");
    chat.advance({ entries: [...first.entries, answered(4, "Hello")], docs: first.docs });
    await settled();
    assert.deepEqual([frames[1]?.type, (frames[1]?.entries as { id: number }[]).map(({ id }) => id)], ["update", [4]]);
    chat.attach({ afterEntryId: 4 });
    assert.deepEqual([frames[2]?.type, frames[2]?.entries], ["update", []]);
    chat.attach({ afterEntryId: 99 });
    assert.equal(frames[3]?.type, "snapshot");
    chat.detach();
  });

  it("draws anew for an app that comes back only the requests among the last it holds", () => {
    const asked = (id: number): Entry => ({ id, kind: "pi.things.request", data: { request: `r${id}` } });
    const { chat, frames } = stream({ entries: Array.from({ length: 200 }, (_, at) => (at % 10 === 0 ? asked(at + 1) : answered(at + 1, "Step"))), docs: {} });
    chat.attach({ afterEntryId: 200 } as never);
    chat.detach();
    assert.deepEqual((frames[0]?.entries as { id: number }[]).map(({ id }) => id), [151, 161, 171, 181, 191]);
  });

  it("says what came of a request whose card is too far back to be drawn anew", () => {
    const ended = (id: number, request: string): Entry => ({ id, kind: "pi.things.request-status", data: { request, status: "declined" } });
    const asked = (id: number, request: string): Entry => ({ id, kind: "pi.things.request", data: { request } });
    const view: View = { entries: [asked(1, "old"), ...Array.from({ length: 68 }, (_, at) => answered(at + 2, "Step")), asked(70, "late"), ended(71, "old"), ended(72, "late")], docs: {} };
    const frames: Frame[] = [];
    const about = () => ({ description: "Make an agent Admin", input: {}, outcome: { kind: "declined" }, raisedAt: 1 }) as never;
    const chat = new ChatStream(1, view, new Projector("s1", String, about), (frame) => frames.push(frame));
    chat.attach({ afterEntryId: 70 } as never);
    chat.detach();
    const shown = frames[0]?.entries as { id: number; hidden?: boolean; card?: { status?: string } }[];
    assert.deepEqual(shown.map(({ id, hidden, card }) => [id, hidden, card?.status]), [[70, undefined, "Declined"], [71, undefined, "Declined"], [72, true, undefined]]);
  });

  const failedWith = (id: number, content: object[], errorMessage?: string): Entry => ({
    id,
    kind: "pi.assistant",
    model: [{ role: "assistant", timestamp: 5, stopReason: "error", content, ...(errorMessage ? { errorMessage } : {}) }],
  });
  type Shown = { id: number; card?: { title: string; body?: string; status?: string; accent?: string }; model?: { content: { type: string; text?: string }[] }[] };
  const shownOf = (...entries: Entry[]) => {
    const { chat, frames } = stream({ entries, docs: {} });
    chat.attach({});
    chat.detach();
    return frames[0]?.entries as Shown[];
  };

  it("says why an answer failed in its provider's words, each try's, and keeps what it had said", () => {
    const [first, second, cut] = shownOf(failedWith(4, [], "429 Too busy"), failedWith(5, [{ type: "text", text: " " }], "402 Out of credit"), failedWith(6, [{ type: "text", text: "Week 1" }], "Cut\noff"));
    assert.deepEqual([first?.card?.title, first?.card?.body, first?.card?.accent], ["The answer failed", "429 Too busy", "error"]);
    assert.equal(second?.card?.body, "402 Out of credit");
    assert.equal(cut?.card, undefined);
    assert.deepEqual(cut?.model?.[0]?.content.map(({ text }) => text), ["Week 1", "\n\n> **The answer failed**\n> \n> Cut\n> off"]);
  });

  it("ends with why a run gave no answer, until the next one, also for an app that comes back", async () => {
    const entries = [said(3, "Hi")];
    const ended = (runFailure: object, more: object = {}): View => ({ entries, docs: { "pi.live": { runFailure, ...more } } });
    const noModel = { taskId: 4, inputs: [], reason: "no_model", detail: "No model x/y" };
    const { chat, frames } = stream({ entries, docs: { "pi.live": { run: { taskId: 4 } } } });
    const last = () => (frames.at(-1)?.entries as Shown[] | undefined)?.at(-1);
    chat.attach({});
    chat.advance(ended(noModel));
    await settled();
    assert.deepEqual([frames.at(-1)?.type, last()?.card?.title, last()?.card?.body], ["snapshot", "The run ended without an answer", "No model x/y"]);
    const shown = last()?.id;
    chat.advance(ended(noModel, { usage: 1 }));
    await settled();
    assert.equal(frames.filter(({ type }) => type === "snapshot").length, 2);
    // Its newest is no entry of Roam's, so nothing that came meanwhile is taken for known.
    chat.attach({ afterEntryId: shown! });
    assert.deepEqual([frames.at(-1)?.type, last()?.id], ["snapshot", shown]);
    chat.attach({ afterEntryId: 3 });
    assert.equal(last()?.id, shown);
    chat.advance({ entries: [...entries, said(5, "Again")], docs: { "pi.live": { run: { taskId: 6 } } } });
    await settled();
    assert.deepEqual([frames.at(-1)?.type, last()?.id], ["snapshot", 5]);
    // Said already, or no failure at all.
    chat.advance({ entries: [...entries, failedWith(7, [], "402")], docs: { "pi.live": { runFailure: { taskId: 6, reason: "model_error", detail: "402" } } } });
    await settled();
    assert.equal(last()?.id, 7);
    chat.advance(ended({ taskId: 8, reason: "aborted" }));
    await settled();
    assert.notEqual(last()?.id, shown);
    chat.detach();
  });

  it("shows nothing written for the agent as somebody's words", () => {
    const input = (id: number, author: object, text: string, more: object = {}): Entry => ({ ...said(id, text), data: { author, ...more } });
    const user = (id: number, kind: string, text: string, data?: unknown): Entry => ({ id, kind, ...(data ? { data } : {}), model: [{ role: "user", timestamp: 1, content: text }] });
    const comments = { harness: "drawn", author: person, drawn: { document: "d", name: "Plan", comments: [{ quote: "row 2", deleted: false, text: "Prune it" }] } };
    const shown = shownOf(
      input(4, { kind: "plugin", plugin: "acme.hooks", name: "Hooks" }, "Deployed"),
      user(5, "pi.user", "Go on until the tests pass"),
      user(6, "acme.news.item", '{"raw":true}'),
      input(12, { kind: "plugin", plugin: "acme.mover", name: "Mover" }, 'Moved here, as it was: {"chat":{"id":"{x"}}'),
      input(13, { kind: "plugin", plugin: "acme.mover", name: "Mover" }, "See {a} and [1]"),
      user(7, "pi.things.reply", "Question status update (JSON): {}", { request: "gone", status: "expired", toolCall: "c" }),
      user(8, "pi.things.request-status", "Request status update (JSON): {}", { request: "gone", status: "declined" }),
      user(9, "pi.things.elevation-ended", "ended", { kind: "elevation", place: "Shop", why: "taken-back", by: "Ann" }),
      { ...said(10, "<document-comments/>"), kind: "pi.markdown-documents.comments", data: comments },
      { id: 11, kind: "pi.sessions.chat", data: { author: person, said: "Lunch?", mentions: [], sentAt: 5 } },
    );
    // A plugin's words have the card of other agents' messages, which says whose they are.
    const plugins = shown.filter(({ model }) => model !== undefined) as unknown as { origin: Record<string, string>; model: { content: { text: string }[] }[] }[];
    assert.deepEqual(
      plugins.map(({ origin, model }) => [origin.kind, origin.name, origin.view, model[0]!.content[0]!.text]),
      [
        ["view", "Hooks", "acme.hooks", "Deployed"],
        ["view", "Mover", "acme.mover", "Moved here, as it was"],
        ["view", "Mover", "acme.mover", "See {a} and [1]"],
      ],
    );
    assert.deepEqual(
      shown.filter(({ card }) => card !== undefined).map(({ card }) => [card?.title, card?.status, card?.body]),
      [
        ["Agent", undefined, "Go on until the tests pass"],
        ["Someone", undefined, ""],
        ["Question expired", undefined, undefined],
        ["Declined", undefined, undefined],
        ["Ann took back the agent's Admin at Shop", undefined, undefined],
        ["Plan", "Ann", "“row 2”\nPrune it"],
        ["Ann", "Chat", "Lunch?"],
      ],
    );
  });

  it("sends the start of one tool output that is too large for the app's socket, and its whole size", () => {
    const output = (id: number, text: string): Entry => ({
      id,
      kind: "pi.tool-result",
      model: [{ role: "toolResult", timestamp: 1, toolCallId: `call_${id}`, toolName: "bash", isError: false, content: [{ type: "text", text }] }],
    });
    const megabyte = 1024 * 1024;
    // Colours, as a terminal has them, and the worst there is.
    const [coloured, control, small] = ["\u001b[32m✓\u001b[0m row\n", "\u001b", "x"].map((part, index) => part.repeat((index === 2 ? megabyte : 12 * megabyte) / part.length));
    const entries = [output(3, coloured!), output(4, control!), output(5, small!)];
    for (const previewBytes of [undefined, 4096]) {
      const { chat, frames } = stream({ entries, docs: {} });
      chat.attach(previewBytes === undefined ? {} : { previewBytes });
      chat.detach();
      const shown = frames[0]?.entries as { toolResult: { outputTruncated?: boolean; outputTotalBytes?: number } }[];
      const cut = previewBytes === undefined ? undefined : true;
      assert.deepEqual(
        shown.map(({ toolResult }) => [toolResult.outputTruncated, toolResult.outputTotalBytes]),
        [[true, Buffer.byteLength(coloured!)], [true, 12 * megabyte], [cut, cut && megabyte]],
      );
      for (const entry of shown) assert.ok(JSON.stringify(entry).length < 13 * megabyte);
    }
  });

  it("shows what a plugin says about a moved chat as cards, its words or its name alone", () => {
    // As the import from an Oppi server writes them: an entry of the plugin's kind, and an input with nothing said, whose
    // words for the agent stand where a chat digest does.
    const by = (name: string) => ({ kind: "plugin", plugin: "oppi.import", name }) as never;
    const written = (id: number, { content, entry }: Pick<ReturnType<typeof inputDraft>, "content" | "entry">): Entry => ({ ...(entry as object), id, kind: entry.kind, model: [{ role: "user", timestamp: 1, content }] });
    const shown = shownOf(
      written(3, inputDraft(by("Moved from Oppi"), "Moved from Oppi, where it stays as it was (c1).", [], { kind: "oppi.import.note", data: {} })),
      said(4, "Last words"),
      written(5, inputDraft(by("End of the part moved from Oppi"), "", [], undefined, { messages: 0, text: "The moved part ends here. Tools may differ." })),
    );
    assert.deepEqual(
      shown.map(({ card, model }) => [card?.title, card?.status, card?.body, model?.[0]?.content[0]?.text]),
      [
        [undefined, undefined, undefined, "Moved from Oppi, where it stays as it was (c1)."],
        [undefined, undefined, undefined, "Last words"],
        ["End of the part moved from Oppi", undefined, "", undefined],
      ],
    );
  });

  it("starts from a compaction, then the entries it keeps", () => {
    const compaction: Entry = { id: 6, kind: "pi.compaction", head: 4, model: [{ role: "user", content: "summary" }] };
    const view: View = { entries: [said(3, "old"), answered(4, "kept"), compaction, answered(7, "new")], docs: {} };
    assert.deepEqual(activeEntries(view).entries.map(({ id }) => id), [6, 4, 7]);
  });

  it("catches a throw in its update timer, detaches, and reports to onError", async () => {
    let calls = 0;
    let onFailed: (error: unknown) => void = () => {};
    const failed = new Promise<unknown>((resolve) => {
      onFailed = resolve;
    });
    const chat = new ChatStream(
      1,
      { entries: [said(1, "Hi")], docs: {} },
      new Projector("s1", (thing) => thing),
      () => {
        if ((calls += 1) === 2) throw new Error("boom");
      },
      onFailed,
    );
    chat.attach({});
    chat.advance({ entries: [said(1, "Hi"), answered(2, "Hello")], docs: {} });
    const caught = await failed;
    assert.match(String(caught), /boom/);
    // Detached after error: further advances do not call send again.
    chat.advance({ entries: [said(1, "Hi"), answered(2, "Hello"), answered(3, "More")], docs: {} });
    await settled();
    assert.equal(calls, 2);
  });
});

it("an attachment's id leads back to it, and nothing else is one", () => {
  const image = { kind: "image", entry: 12, message: 0, part: 3 } as const;
  assert.deepEqual(attachmentTarget(attachmentId(image)), image);
  for (const id of ["", "e1", "m1-2-3", "../e1-2-3", "up_ab"]) assert.equal(attachmentTarget(id), undefined);
});
