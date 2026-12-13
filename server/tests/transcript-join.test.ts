import { describe, expect, it } from "vitest";
import {
  joinTranscript,
  joinTranscriptPieces,
  normalizedTranscript,
} from "../src/transcript-join.js";

describe("transcript joining", () => {
  it.each([
    ["Run the tests.", "Then ship it.", "Run the tests. Then ship it."],
    ["你好", "世界", "你好世界"],
    ["今天先修", "这个问题。", "今天先修这个问题。"],
    ["好的。", "下一步", "好的。下一步"],
    ["これは", "テストです", "これはテストです"],
    ["我用", "Python 写", "我用 Python 写"],
    ["Open the", "设置页面", "Open the 设置页面"],
    ["안녕하세요", "반갑습니다", "안녕하세요 반갑습니다"],
    ["", " hello ", "hello"],
    ["hello", "", "hello"],
  ] as const)("joinTranscriptPieces(%j, %j)", (before, after, expected) => {
    expect(joinTranscriptPieces(before, after)).toBe(expected);
  });

  it("joins many pieces and skips empty ones", () => {
    expect(joinTranscript(["我们", "", "明天", "ship it"])).toBe("我们明天 ship it");
  });

  it("normalizes case, punctuation and spaces", () => {
    expect(normalizedTranscript("Hello, world. 你好，世界！")).toBe("helloworld你好世界");
  });
});
