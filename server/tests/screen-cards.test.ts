import { describe, expect, it } from "vitest";
import { screenPageToSend } from "../src/shared/plugin-screens.js";
import { buildScreensFixture } from "./screens-fixtures.js";

const { cards, cardQuestion, cardApproval } = buildScreensFixture().pages;
type Row = Record<string, unknown>;
/** `page` with `change` made to a copy of it, and why it is refused. */
const problemOf = (page: unknown, change: (page: any) => void): string | undefined => {
  const copy = structuredClone(page);
  change(copy);
  return screenPageToSend(copy).problem;
};
const itemWith = (fields: Row) =>
  problemOf(cards, (page) => Object.assign(page.sections[0].rows[0], fields));

describe("cards, their buttons and previews", () => {
  it("reads a word it does not know as a newer plugin's, not as a fault of the page", () => {
    expect(itemWith({ state: "paused" })).toBeUndefined();
    expect(problemOf(cards, (page) => (page.sections[0].rows[1].as = "festive"))).toBeUndefined();
  });

  it("takes no card without rows, or in a collection", () => {
    expect(problemOf(cards, (page) => (page.sections[0].rows = []))).toMatch(/card/);
    expect(problemOf(cards, (page) => (page.sections[0].layout = "rows"))).toMatch(/card/);
  });

  it("floats two buttons of the page at most, a form's submit among them", () => {
    const foot = (ids: string[]) => problemOf(cards, (page) => (page.foot = ids));
    expect(foot(["links.again", "links.leave"])).toBeUndefined();
    expect(foot(["links.again", "links.leave", "water.yes"])).toMatch(/at most 2/);
    expect(foot(["links.words"])).toMatch(/other than buttons/);
    expect(foot(["links.again", "links.again"])).toMatch(/each once/);
    expect(
      problemOf(cardQuestion, (page) => {
        page.sections[4].rows.push({ ...page.sections[4].rows[0], id: "later" });
        page.foot = ["decline", "later"];
      }),
    ).toMatch(/submit among them/);
  });

  it("takes the rows of which a form needs one answered by their ids", () => {
    const any = (ids: unknown) =>
      problemOf(cardQuestion, (page) => (page.submit.requiresAny = ids));
    expect(any(["pick"])).toBeUndefined();
    expect(any("pick")).toMatch(/requiresAny/);
  });

  it("takes several picks as switches of the page, each by its option's value", () => {
    const change = (fields: Row) =>
      problemOf(cardQuestion, (page) => Object.assign(page.sections[3].rows[0], fields));
    expect(change({ value: [] })).toBeUndefined();
    expect(change({ value: "beds.leeks" })).toMatch(/value/);
    expect(change({ value: ["beds.peas"] })).toMatch(/does not have/);
    expect(change({ open: undefined })).toMatch(/needs open/);
    expect(change({ value: [], options: [{ value: "remark", title: "A" }] })).toMatch(/used twice/);
  });

  it("says whose lock holds an item by a chat, a project, both, or neither when it can't", () => {
    for (const home of [
      {},
      { session: "s1" },
      { workspace: "w1" },
      { session: "s1", workspace: "w1" },
    ])
      expect(itemWith({ home })).toBeUndefined();
    for (const home of ["w1", { workspace: "" }, { session: 1 }])
      expect(itemWith({ home })).toMatch(/home/);
  });

  it("points at a request to approve by its id, on a text any other app draws", () => {
    const approval = (id: unknown) =>
      problemOf(cardApproval, (page) => (page.sections[0].rows[1].approval = id));
    expect(approval("req-1")).toBeUndefined();
    for (const id of ["", 1, {}]) expect(approval(id)).toMatch(/approval/);
  });

  it("names a file by the host's own path, or by one that stays in a chat's folder", () => {
    const file = (fields: Row) => itemWith({ artifacts: [{ name: "a.png", ...fields }] });
    expect(file({ file: "/srv/a.png" })).toBeUndefined();
    expect(file({ file: "out/a.png", session: "s1" })).toBeUndefined();
    for (const bad of ["a.png", "~/a.png"]) expect(file({ file: bad })).toMatch(/artifacts/);
    for (const bad of [
      "/srv/a.png",
      "../a.png",
      "a/../../b.png",
      "~/a.png",
      "a\\b.png",
      "a//b.png",
    ])
      expect(file({ file: bad, session: "s1" })).toMatch(/artifacts/);
    expect(itemWith({ artifacts: Array(7).fill({ file: "/a", name: "a" }) })).toMatch(/artifacts/);
  });
});
