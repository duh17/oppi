import { describe, expect, it } from "vitest";
import { utf8ByteLength, utf8Prefix } from "../src/shared/utf8.js";

describe("utf8ByteLength", () => {
  it("counts as Node encodes, surrogates included", () => {
    const samples = [
      "",
      "plain ascii",
      "é and ß",
      "中文 and ✓",
      "emoji 😀 pairs 👩🏽‍💻",
      "lone high \ud83d here",
      "lone low \ude00 here",
      "high at the end \ud83d",
      "low then high \ude00\ud83d",
      // Longer than one encoding chunk, with pairs and lone surrogates across its edges.
      "😀".repeat(40_000),
      `a${"😀".repeat(40_000)}`,
      `${"x".repeat(65_535)}😀${"\ud83d".repeat(30_000)}`,
    ];
    for (const text of samples)
      expect(utf8ByteLength(text), text.slice(0, 20)).toBe(Buffer.byteLength(text, "utf8"));
  });
});

describe("utf8Prefix", () => {
  it("keeps a leading byte order mark, as Buffer does", () => {
    const text = "\ufeffé and more";
    expect(utf8Prefix(text, 5)).toBe(Buffer.from(text).subarray(0, 5).toString("utf8"));
    expect(utf8Prefix(text, 5).startsWith("\ufeff")).toBe(true);
  });
});
