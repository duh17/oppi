import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import { SUGGESTION_INSTRUCTIONS } from "../plugins/composer-suggestions/contract.js";
import {
  MAX_REPLY_CHARS,
  MAX_USER_CHARS,
  parseSuggestions,
  suggestionPrompt,
} from "../plugins/composer-suggestions/core.js";

// The turn path's side-call contract in `composer-suggestions-contract.json` is what the Apple
// device host (This iPhone) bundles and runs its own side call from, so the plugin and the JSON
// must say the same thing. The ask path is not in it: the device host opens no dialogs.

interface SuggestionContract {
  instructions: string;
  maxUserChars: number;
  maxReplyChars: number;
  prompts: Array<{ name: string; user: string; reply: string; prompt: string }>;
  parse: Array<{ name: string; raw: string; expected: string[] }>;
}

const contract = JSON.parse(
  readFileSync(
    new URL(
      "../plugins/composer-suggestions/composer-suggestions-contract.json",
      import.meta.url,
    ),
    "utf8",
  ),
) as SuggestionContract;

describe("composer-suggestions-contract.json", () => {
  it("holds the turn path's instructions", () => {
    expect(contract.instructions).toBe(SUGGESTION_INSTRUCTIONS);
  });

  it("holds the turn path's input limits", () => {
    expect(contract.maxUserChars).toBe(MAX_USER_CHARS);
    expect(contract.maxReplyChars).toBe(MAX_REPLY_CHARS);
  });

  it.each(contract.prompts)("builds the side call's prompt: $name", ({ user, reply, prompt }) => {
    expect(suggestionPrompt({ user, reply })).toBe(prompt);
  });

  // The turn path excludes no option labels: only a pending ask has any.
  it.each(contract.parse)("reads the side call's reply: $name", ({ raw, expected }) => {
    expect(parseSuggestions(raw, []).map((item) => item.text)).toEqual(expected);
  });
});
