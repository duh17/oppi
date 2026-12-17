import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  serializeVaultStatusFixture,
  VAULT_STATUS_SNAPSHOT_FILE,
} from "./vault-status-fixtures.js";

describe("protocol/vault-status.json", () => {
  it("matches the bodies built from the server's protocol types", () => {
    expect(serializeVaultStatusFixture()).toBe(readFileSync(VAULT_STATUS_SNAPSHOT_FILE, "utf8"));
  });
});
