import type { CrashDisabledPluginRecord, DurableExtensionSwitches } from "../types/config.js";

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

const VALID_KEYS = new Set([
  "disabled",
  "enabled",
  "removed",
  "ownerOff",
  "crashDisabled",
  "pluginExtensions",
]);

function isNameList(value: unknown): value is string[] {
  return Array.isArray(value) && value.every((name) => typeof name === "string" && name.length > 0);
}

function isPluginExtensionsMap(value: unknown): value is Record<string, string> {
  return (
    isRecord(value) &&
    Object.entries(value).every(
      ([key, ext]) => key.length > 0 && typeof ext === "string" && ext.length > 0,
    )
  );
}

function isCrashDisabledMap(value: unknown): value is Record<string, CrashDisabledPluginRecord> {
  return (
    isRecord(value) &&
    Object.entries(value).every(([key, entry]) => {
      if (key.length === 0 || !isRecord(entry)) return false;
      for (const field of Object.keys(entry)) {
        if (
          field !== "crashedAt" &&
          field !== "message" &&
          field !== "path" &&
          field !== "extension"
        ) {
          return false;
        }
      }
      return (
        typeof entry.crashedAt === "string" &&
        entry.crashedAt.length > 0 &&
        typeof entry.message === "string" &&
        (entry.path === undefined || (typeof entry.path === "string" && entry.path.length > 0)) &&
        (entry.extension === undefined ||
          (typeof entry.extension === "string" && entry.extension.length > 0))
      );
    })
  );
}

/** Validates and normalizes `config.experimental.durableExtensions`. */
export function validateDurableExtensionSwitches(
  value: unknown,
): { ok: true; switches: DurableExtensionSwitches } | { ok: false; error: string } {
  if (
    !isRecord(value) ||
    Object.keys(value).some((key) => !VALID_KEYS.has(key)) ||
    (value.disabled !== undefined && !isNameList(value.disabled)) ||
    (value.enabled !== undefined && !isNameList(value.enabled)) ||
    (value.removed !== undefined && !isNameList(value.removed)) ||
    (value.ownerOff !== undefined && !isNameList(value.ownerOff)) ||
    (value.crashDisabled !== undefined && !isCrashDisabledMap(value.crashDisabled)) ||
    (value.pluginExtensions !== undefined && !isPluginExtensionsMap(value.pluginExtensions))
  ) {
    return {
      ok: false,
      error:
        "config.experimental.durableExtensions: expected { disabled?: non-empty string[], enabled?: non-empty string[], removed?: non-empty string[], ownerOff?: non-empty string[], crashDisabled?: Record<string, CrashDisabledPluginRecord>, pluginExtensions?: Record<string, non-empty string> }",
    };
  }
  const { disabled, enabled, removed, ownerOff, crashDisabled, pluginExtensions } =
    value as DurableExtensionSwitches;
  return {
    ok: true,
    switches: {
      ...(disabled ? { disabled: [...new Set(disabled)] } : {}),
      ...(enabled ? { enabled: [...new Set(enabled)] } : {}),
      ...(removed ? { removed: [...new Set(removed)] } : {}),
      ...(ownerOff ? { ownerOff: [...new Set(ownerOff)] } : {}),
      ...(crashDisabled && Object.keys(crashDisabled).length > 0
        ? {
            crashDisabled: Object.fromEntries(
              Object.entries(crashDisabled).map(([plugin, record]) => [
                plugin,
                {
                  crashedAt: record.crashedAt,
                  message: record.message,
                  ...(record.path !== undefined ? { path: record.path } : {}),
                  ...(record.extension !== undefined ? { extension: record.extension } : {}),
                },
              ]),
            ),
          }
        : {}),
      ...(pluginExtensions && Object.keys(pluginExtensions).length > 0
        ? { pluginExtensions: { ...pluginExtensions } }
        : {}),
    },
  };
}
