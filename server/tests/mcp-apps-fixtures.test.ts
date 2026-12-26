import { readFileSync } from "node:fs";

import { expect, it } from "vitest";

import { MCP_APPS_SNAPSHOT_FILE, serializeMcpAppsFixture } from "./mcp-apps-fixtures.js";

it("matches the committed protocol/mcp-apps.json", () => {
  // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
  expect(serializeMcpAppsFixture()).toBe(readFileSync(MCP_APPS_SNAPSHOT_FILE, "utf8"));
});
