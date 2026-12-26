import { describe, expect, it } from "vitest";
import { screenPageText, screenPageToSend } from "../src/shared/plugin-screens.js";
import { itemRows, viewPageLent } from "../src/plugin-view-actions.js";
import { chat, chatIndexItem, defineView, viewEntryInfo } from "../src/plugin-views.js";
import type { ScreenPage } from "../src/types.js";

const item = (id: string, more = {}) => ({ kind: "item", id, title: id, ...more });
const page = (counts: unknown, more = {}, rows: unknown[] = []) =>
  ({
    title: "Subagents",
    sections: [{ id: "s", rows: [{ kind: "counts", id: "states", counts, ...more }, ...rows] }],
  }) as unknown as ScreenPage;
const two = [
  { id: "needs", title: "Needs you", value: 1, tone: "warning", rows: [item("a")] },
  { id: "failed", title: "Failed", value: 0, push: "failed" },
  { id: "done", title: "Done", value: 281, push: "done" },
];

describe("counts rows", () => {
  it("travel with a text floor that leaves out what is zero, for an app from before them", () => {
    const sent = screenPageToSend(page(two, { closed: ["a"] }));
    expect(sent.problem).toBeUndefined();
    expect(sent.problem === undefined && sent.page.sections[0]?.rows[0]?.fallback).toBe(
      "1 needs you, 281 done",
    );
    expect(screenPageText(page(two))).toBe("Subagents\n\n1 needs you, 281 done\n  a");
  });

  it.each([
    [
      "a count without a way to open",
      [{ id: "x", title: "X", value: 1 }],
      {},
      /needs rows or a page/,
    ],
    ["a count twice", [two[2], two[2]], {}, /counts is missing or wrong/],
    ["part of a number", [{ id: "x", title: "X", value: 1.5, push: "x" }], {}, /counts is missing/],
    ["closed naming a row that isn't there", two, { closed: ["b"] }, /closed names a row/],
    [
      "more rows than stand in place",
      [{ id: "x", title: "X", value: 9, rows: Array.from({ length: 9 }, (_, n) => item(`r${n}`)) }],
      {},
      /at most 8/,
    ],
    [
      "a row with rows of its own",
      [{ id: "x", title: "X", value: 1, rows: [item("a", { detail: [item("b")] })] }],
      {},
      /carries no detail of its own/,
    ],
  ])("refuse %s", (_what, counts, more, problem) => {
    expect(screenPageToSend(page(counts, more)).problem).toMatch(problem);
  });

  it("share the page's ids and the section's budget with its other rows", () => {
    expect(screenPageToSend(page(two, {}, [item("a")])).problem).toMatch(/"a" is used twice/);
    const many = Array.from({ length: 199 }, (_, n) => item(`r${n}`));
    expect(screenPageToSend(page(two, {}, many)).problem).toMatch(/has 201 rows/);
  });

  it("lend their rows the view's actions, which run for them", () => {
    const view = defineView({
      id: "test.crew",
      title: "Crew",
      icon: "person.2",
      load: async () => ({}),
      page: () => undefined,
      actions: { archive: { title: "Archive", symbol: "archivebox", run: async () => undefined } },
    });
    const counts = [
      { ...two[0], rows: [item("a", { actions: [{ id: "archive", values: { of: "a" } }] })] },
    ];
    const lent = viewPageLent(page(counts) as never, view as never);
    expect(itemRows(lent).map(({ id, actions }) => [id, actions?.[0]?.title])).toEqual([
      ["a", "Archive"],
    ]);
  });

  it("give a chat view's pill its tallies, and its row in lists when the view asks", () => {
    const tallies = [{ title: "Working", value: 4, tone: "accent" as const }];
    const view = { id: "test.crew", title: "Crew", icon: "person.2" };
    expect(chatIndexItem(view, "s-1", { title: "Crew", tallies }).tallies).toEqual(tallies);
    const listed = (placement: ReturnType<typeof chat>) =>
      viewEntryInfo(view as never, placement as never).inLists;
    expect([listed(chat({ inLists: true })), listed(chat({}))]).toEqual([true, undefined]);
  });
});
