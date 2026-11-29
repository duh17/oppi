import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import {
  LIVE_DOCUMENTS_SNAPSHOT_FILE,
  serializeLiveDocumentsFixture,
} from "./live-documents-fixtures.js";

describe("live-documents protocol fixture", () => {
  it("matches the committed protocol/live-documents.json", async () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(await serializeLiveDocumentsFixture()).toBe(
      readFileSync(LIVE_DOCUMENTS_SNAPSHOT_FILE, "utf8"),
    );
  });
});
