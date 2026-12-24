import { describe, expect, it } from "vitest";
import { errorLine, firstLine, oneLine } from "../src/shared/display-line.js";

describe("display lines", () => {
  it("cuts a long line at a whole character", () => {
    const family = "\u{1f469}\u200d\u{1f4bb}";
    const line = oneLine(`${"a".repeat(509)}${family}${"b".repeat(20)}`);
    expect(line).toBe(`${"a".repeat(509)}…`);
    expect(oneLine(`${"a".repeat(500)}${family}`)).toBe(`${"a".repeat(500)}${family}`);
  });

  it("drops marks that turn or hide text, and keeps the joiners words need", () => {
    expect(oneLine("safe\u202etxt.exe\u200b\ufeff")).toBe("safetxt.exe");
    expect(oneLine("\u0646\u0645\u06cc\u200c\u062e\u0648\u0627\u0647\u0645")).toContain("\u200c");
  });

  it("redacts no more of an error than its start", () => {
    const seen: number[] = [];
    const redact = (line: string) => (seen.push(line.length), line.replace("secret", "***"));
    expect(errorLine(`\n a secret failed\nsecond ${"x".repeat(9)}`, redact)).toBe("a *** failed");
    expect(errorLine("y".repeat(200_000), redact)).toHaveLength(512);
    expect(Math.max(...seen)).toBeLessThanOrEqual(4_096);
    expect([errorLine(undefined, redact), errorLine("", redact), firstLine(7)]).toEqual([
      undefined,
      undefined,
      undefined,
    ]);
  });
});
