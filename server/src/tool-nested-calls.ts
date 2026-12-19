import type { NestedToolCalls } from "./types.js";
import { resolveToolDisplay } from "./mobile-renderer.js";
import {
  durableNestedCallsWith,
  validatedNestedCallsWith,
  type NestedCallDisplay,
} from "./tool-nested-calls-core.js";

// The projection itself lives in `tool-nested-calls-core.ts`, shared with the on-device runtime;
// these wrappers name calls by tool name alone unless the caller passes its renderers' display
// (`MobileRendererRegistry.toolDisplay`), as every client-facing projection does.

const displayByName: NestedCallDisplay = (name, details) =>
  resolveToolDisplay(name, undefined, details);

export function validatedNestedCalls(
  value: unknown,
  displayFor: NestedCallDisplay = displayByName,
): NestedToolCalls | undefined {
  return validatedNestedCallsWith(value, displayFor);
}

/** See `durableNestedCallsWith`. */
export function durableNestedCalls(
  callId: string,
  details: unknown,
  displayFor: NestedCallDisplay = displayByName,
): NestedToolCalls | undefined {
  return durableNestedCallsWith(callId, details, displayFor);
}
