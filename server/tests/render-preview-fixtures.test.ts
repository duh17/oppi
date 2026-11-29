import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import {
  RENDER_PREVIEW_SNAPSHOT_FILE,
  serializeRenderPreviewFixture,
} from "./render-preview-fixtures.js";

describe("render-preview protocol fixture", () => {
  it("matches the committed protocol/render-preview.json", async () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(await serializeRenderPreviewFixture()).toBe(
      readFileSync(RENDER_PREVIEW_SNAPSHOT_FILE, "utf8"),
    );
  });
});
