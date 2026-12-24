import type { ModelThinkingLevel } from "@earendil-works/pi-ai";

// pi's own union, so a pi-level change becomes a compile error here. `sdk-backend.ts` checks that
// the running AgentSession takes the same levels.
export type ThinkingLevel = ModelThinkingLevel;

// Bidirectional: errors if pi ADDS a level we lack, and if we list a bogus one.
const THINKING_LEVEL_SET = {
  off: true,
  minimal: true,
  low: true,
  medium: true,
  high: true,
  xhigh: true,
  max: true,
} satisfies Record<ThinkingLevel, true>;

export const THINKING_LEVELS = Object.keys(THINKING_LEVEL_SET) as ThinkingLevel[]; // off→max order
// Object.hasOwn (not `in`) so prototype keys like "constructor" are rejected, matching the old Set.has behavior.
export const isThinkingLevel = (v: string): v is ThinkingLevel =>
  Object.hasOwn(THINKING_LEVEL_SET, v);
