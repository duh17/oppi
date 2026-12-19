import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import { MODEL_JOBS_SNAPSHOT_FILE, serializeModelJobsFixture } from "./model-jobs-fixtures.js";

describe("model-jobs protocol fixture", () => {
  it("matches the committed protocol/model-jobs.json", async () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(await serializeModelJobsFixture()).toBe(readFileSync(MODEL_JOBS_SNAPSHOT_FILE, "utf8"));
  });
});
