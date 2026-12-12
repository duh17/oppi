import { describe, expect, test } from "bun:test";
import { nextReleaseSlot } from "./app-store-version";

describe("App Store release slot", () => {
  test("a Monday submission releases no earlier than Tuesday 09:00 Pacific", () => {
    expect(nextReleaseSlot(new Date("2026-12-14T17:30:00Z"))).toBe("2026-12-15T17:00:00Z");
  });

  test("after Tuesday 09:00 the slot is the next Tuesday", () => {
    expect(nextReleaseSlot(new Date("2026-12-15T17:00:00Z"))).toBe("2026-12-22T17:00:00Z");
    expect(nextReleaseSlot(new Date("2026-12-16T02:00:00Z"))).toBe("2026-12-22T17:00:00Z");
  });

  test("follows daylight saving time", () => {
    expect(nextReleaseSlot(new Date("2027-03-15T16:00:00Z"))).toBe("2027-03-16T16:00:00Z");
  });
});
