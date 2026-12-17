import type { NestedToolSlot } from "@earendil-works/pi-durable";
import type { NestedToolCalls, ToolDisplay } from "./types.js";
import { resolveToolDisplay } from "./mobile-renderer.js";
import {
  durableNestedCallsWith,
  liveNestedCallsWith,
  validatedNestedCallsWith,
} from "./tool-nested-calls-core.js";

// The projection itself lives in `tool-nested-calls-core.ts`, shared with the on-device runtime;
// these wrappers add the server's tool display registry.

export function validatedNestedCalls(
  value: unknown,
  displayFor: (name: string) => ToolDisplay | undefined = resolveToolDisplay,
): NestedToolCalls | undefined {
  return validatedNestedCallsWith(value, displayFor);
}

/** See `durableNestedCallsWith`. */
export function durableNestedCalls(
  callId: string,
  details: unknown,
  displayFor: (name: string) => ToolDisplay | undefined = resolveToolDisplay,
): NestedToolCalls | undefined {
  return durableNestedCallsWith(callId, details, displayFor);
}

/** See `liveNestedCallsWith`. */
export function liveNestedCalls(slots: readonly NestedToolSlot[]): Record<string, NestedToolCalls> {
  return liveNestedCallsWith(slots, resolveToolDisplay);
}
