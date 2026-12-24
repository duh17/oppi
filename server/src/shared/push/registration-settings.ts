/**
 * What a phone's push registration sets beside its keys, checked: the settings registry's
 * `push-registration` entries. A module of its own, so that checking a registration
 * (`registration.ts`) loads no other setting: the Pi Roam plugin bundles it.
 */
import { SettingValidationError } from "../settings/validation-error.js";
import type { PushEvent, PushSuite } from "../types.js";
import { parsePushEvents } from "./events.js";
import { parsePushSuites } from "./suites.js";

/** A phone's registration lists the events it wants; names this server does not send are dropped. */
export function validatePushEvents(value: unknown): PushEvent[] {
  const events = parsePushEvents(value);
  if (!events) throw new SettingValidationError("events must be an array of strings");
  return events;
}

/** A phone's registration lists the envelope suites it can open. Omitted means none. */
export function validatePushSuites(value: unknown): PushSuite[] {
  if (value === undefined) return [];
  const suites = parsePushSuites(value);
  if (!suites) throw new SettingValidationError("suites must be an array of strings");
  return suites;
}

/** Omitted means off. */
export function validatePushLiveActivity(value: unknown): boolean {
  if (value === undefined) return false;
  if (typeof value !== "boolean") {
    throw new SettingValidationError("liveActivity must be a boolean");
  }
  return value;
}
