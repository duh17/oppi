import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import { PHONE_TOOLS_SNAPSHOT_FILE, serializePhoneToolsFixture } from "./phone-tools-fixtures.js";

describe("phone-tools protocol fixture", () => {
  it("matches the committed protocol/phone-tools.json", () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(serializePhoneToolsFixture()).toBe(readFileSync(PHONE_TOOLS_SNAPSHOT_FILE, "utf8"));
  });
});
