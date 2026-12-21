import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { activeEntries, ChatStream, type Frame, Projector, type View } from "../chat.ts";
import type { Entry } from "../core/oppi.js";
import { attachmentId, attachmentTarget } from "../entries.ts";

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
const stream = (view: View) => {
  const frames: Frame[] = [];
  const chat = new ChatStream(1, view, new Projector("s1", (thing) => `name-of-${thing}`), (frame) => frames.push(frame));
  return { chat, frames };
};
const settled = () => new Promise((resolve) => setTimeout(resolve, 150));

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

  it("shows another agent's message as a card, never as the person's words", () => {
    const entry = { ...said(3, "Tests pass"), data: { author: { kind: "subagent", conversation: "2", name: "tester", outcome: "answered" } } };
    const { chat, frames } = stream({ entries: [entry], docs: {} });
    chat.attach({});
    const [shown] = frames[0]?.entries as { inputCard: boolean; card: { title: string; body: string }; model?: unknown }[];
    assert.equal(shown?.inputCard, true);
    assert.deepEqual([shown?.card.title, shown?.card.body, shown?.model], ["tester", "Tests pass", undefined]);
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

  it("starts from a compaction, then the entries it keeps", () => {
    const compaction: Entry = { id: 6, kind: "pi.compaction", head: 4, model: [{ role: "user", content: "summary" }] };
    const view: View = { entries: [said(3, "old"), answered(4, "kept"), compaction, answered(7, "new")], docs: {} };
    assert.deepEqual(activeEntries(view).entries.map(({ id }) => id), [6, 4, 7]);
  });
});

it("an attachment's id leads back to it, and nothing else is one", () => {
  const image = { kind: "image", entry: 12, message: 0, part: 3 } as const;
  assert.deepEqual(attachmentTarget(attachmentId(image)), image);
  for (const id of ["", "e1", "m1-2-3", "../e1-2-3", "up_ab"]) assert.equal(attachmentTarget(id), undefined);
});
