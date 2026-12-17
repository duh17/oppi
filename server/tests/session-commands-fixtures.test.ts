import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import {
  SESSION_COMMANDS_SNAPSHOT_FILE,
  serializeSessionCommandsFixture,
} from "./session-commands-fixtures.js";

describe("session-commands protocol fixture", () => {
  it("matches the committed protocol/session-commands.json", () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(serializeSessionCommandsFixture()).toBe(
      readFileSync(SESSION_COMMANDS_SNAPSHOT_FILE, "utf8"),
    );
  });
});
