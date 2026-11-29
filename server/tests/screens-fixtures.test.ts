import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { screenPageToSend } from "../src/plugin-screens.js";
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
      "field",
      "item",
      "markdown",
      "text",
      "toggle",
      "value",
    ]);
  });

  it("holds a newer server's page that this writer refuses, around rows it sends as they are", () => {
    const { newer } = buildScreensFixture();
    expect(screenPageToSend(newer)).toEqual({
      problem: 'row kind "gauge" is not one of the eight',
    });
    const known = new Set(["item", "value", "text", "toggle", "choice", "button", "field"]);
    const withoutUnknown = {
      ...newer,
      sections: newer.sections.map((s) => ({
        ...s,
        rows: s.rows.filter((r) => known.has(r.kind)),
      })),
    };
    expect(screenPageToSend(withoutUnknown)).toEqual({ page: withoutUnknown });
  });
});
