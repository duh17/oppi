/**
 * Plugins run in the `oppi serve` process, so an owner plugin's uncaught throw ends the server like
 * Oppi's own. The guard names the plugin a crash came from and leaves a note (`plugin-crashes.ts`)
 * so the next start turns that owner plugin off instead of crashing again.
 *
 * Crashes inside built-in plugins are not covered (no note is written): built-ins are part of Oppi
 * itself, so an uncaught exception in one is logged and exits without auto-disabling anything.
 */
import * as c from "../ansi.js";
import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { writeHumanLine, writeStderrLine } from "./output.js";
import {
  leaveCrashNote,
  pluginDisabledMessage,
  pluginForError,
  stackFrames,
  type AutoDisabledPlugin,
} from "../plugin-crashes.js";
import type { Storage } from "../storage.js";

const cliLog = createLogger({ base: { component: "cli" } });

/**
 * Handles this run's uncaught exceptions: each is reported, noted for the next start when it came
 * from an owner plugin, and ends the server (`exit`).
 */
export function guardPluginCrashes(storage: Storage, exit: () => void): void {
  process.on("uncaughtException", (err) => {
    reportUncaughtException(storage.getDataDir(), err);
    exit();
  });
}

/** Prints human-readable warnings on `oppi serve` startup for auto-disabled plugins. */
export function printAutoDisabledPluginNotices(disabled: readonly AutoDisabledPlugin[]): void {
  for (const plugin of disabled) {
    writeHumanLine(c.yellow(`  ${pluginDisabledMessage(plugin)}`));
  }
}

/**
 * Logs an uncaught exception with its blamed plugin (if any) and leaves a crash note for the next
 * start only when the innermost matching plugin frame belongs to an owner plugin.
 */
export function reportUncaughtException(dataDir: string, err: unknown): void {
  const plugin = pluginForError(err);
  const where = plugin ? ` in plugin ${plugin.name}` : "";
  writeStderrLine(`${c.red(`Uncaught exception${where}:`)} ${safeErrorMessage(err)}`);
  const frames = stackFrames(err);
  if (frames) writeStderrLine(c.dim(frames));
  cliLog.error("server.uncaught_exception", {
    error: safeErrorMessage(err),
    ...(plugin ? { plugin: plugin.name, pluginSource: plugin.source } : {}),
  });
  // Only owner plugins leave a crash note. Crashes inside built-in plugins (and crashes outside
  // any plugin) are not covered here: no note is written and safe mode is never entered
  // automatically (explicit OPPI_SAFE_MODE=1 only).
  if (plugin?.source !== "owner") return;
  try {
    leaveCrashNote(dataDir, {
      at: new Date().toISOString(),
      message: safeErrorMessage(err),
      plugin: {
        name: plugin.name,
        path: plugin.facet ?? plugin.dir,
        ...(plugin.extension ? { extension: plugin.extension } : {}),
      },
    });
  } catch (noteError) {
    writeStderrLine(`${c.red("Could not record the crash:")} ${safeErrorMessage(noteError)}`);
  }
}
