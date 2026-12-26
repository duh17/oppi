import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { decodePaneLink } from "../src/shared/pane-link.js";
import { screenPageToSend } from "../src/shared/plugin-screens.js";
import {
  buildScreensFixture,
  SCREENS_SNAPSHOT_FILE,
  serializeScreensFixture,
} from "./screens-fixtures.js";

describe("plugin screens protocol fixture", () => {
  it("matches the committed protocol/screens.json", () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(serializeScreensFixture()).toBe(readFileSync(SCREENS_SNAPSHOT_FILE, "utf8"));
  });

  it("holds the plugin pages the stream would send, with every row kind", () => {
    const { pages } = buildScreensFixture();
    // As sent: sending a page again changes nothing.
    for (const [name, page] of Object.entries(pages))
      expect([name, screenPageToSend(page)]).toEqual([name, { page }]);
    const kinds = new Set(
      Object.values(pages).flatMap((page) =>
        page.sections.flatMap((s) => s.rows.map((r) => r.kind)),
      ),
    );
    expect([...kinds].sort()).toEqual([
      "button",
      "choice",
      "counts",
      "field",
      "item",
      "markdown",
      "session",
      "text",
      "toggle",
      "value",
    ]);
  });

  it("names a chat's index, whose items open each chat view the server lists by its link", () => {
    const { chatIndex, pages, serverInfo } = buildScreensFixture();
    expect(serverInfo.capabilities.screens.entries).toContain(chatIndex.entry);
    const session = chatIndex.scope.slice("session:".length);
    const routes = pages.chatIndex.sections
      .flatMap((section) => section.rows)
      .map((row) => (row.kind === "item" && row.link ? decodePaneLink(row.link) : undefined));
    expect(routes).toEqual(
      serverInfo.chat.map(({ id }) => ({
        ok: true,
        link: {
          server: null,
          route: { kind: "panel", session, workspace: null, id, page: null },
        },
      })),
    );
    // Each listed chat view says what it opens in, and the board alone offers Pin.
    expect(
      serverInfo.chat.map(({ at, opens, size, pinnable }) => ({ at, opens, size, pinnable })),
    ).toEqual([
      { at: "chat", opens: "drawer", size: "regular", pinnable: true },
      { at: "chat", opens: "pane", size: "regular", pinnable: undefined },
    ]);
  });

  it("holds a newer server's page that this writer refuses, around rows it sends as they are", () => {
    const { newer } = buildScreensFixture();
    expect(screenPageToSend(newer)).toEqual({
      problem: 'row kind "gauge" is not one this server knows',
    });
    // This writer also refuses the item whose action is in a later shape, and sends the rest as
    // they are: a field it does not know on a known kind passes.
    const without = (ids: Set<string>) => ({
      ...newer,
      sections: newer.sections.map((s) => ({ ...s, rows: s.rows.filter((r) => !ids.has(r.id)) })),
    });
    expect(screenPageToSend(without(new Set(["cpu", "steps"])))).toEqual({
      problem: "a item row's action is wrong",
    });
    const known = without(new Set(["cpu", "steps", "deploy"]));
    expect(screenPageToSend(known)).toEqual({ page: known });
  });
});
