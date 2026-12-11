/**
 * Plugins run in the `oppi serve` process, so an owner plugin's uncaught throw ends the server like
 * Oppi's own. The guard names the plugin a crash came from and leaves a note (`plugin-crashes.ts`)
 * so the next start turns that plugin off instead of crashing again; a crash no plugin explains,
 * soon after start, starts the next run in safe mode, with no owner plugin loaded.
 */
import * as c from "../ansi.js";
import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { writeHumanLine, writeStderrLine } from "./output.js";
import {
  EARLY_CRASH_SECONDS,
  leaveCrashNote,
  pluginForError,
  stackFrames,
  startInSafeMode,
  takeCrashNote,
} from "../plugin-crashes.js";
import type { Storage } from "../storage.js";

const cliLog = createLogger({ base: { component: "cli" } });

/**
 * Acts on the note the last crashed run left, before any plugin loads, then handles this run's
 * uncaught exceptions: each is reported, noted for the next start, and ends the server (`exit`).
 */
export function guardPluginCrashes(storage: Storage, exit: () => void): void {
  applyCrashNote(storage);
  process.on("uncaughtException", (err) => {
    reportUncaughtException(storage.getDataDir(), err);
    exit();
  });
}

/**
 * An owner plugin whose code threw is turned off, as `oppi extensions disable` would; a crash no
 * plugin explains, soon after start, starts this run in safe mode.
 */
function applyCrashNote(storage: Storage): void {
  const note = takeCrashNote(storage.getDataDir());
  if (!note) return;
  if (note.plugin) {
    const { name, path } = note.plugin;
    storage.mutateConfig((latest) => {
      const experimental = latest.experimental ?? {};
      const switches = experimental.durableExtensions ?? {};
      const removed = (switches.removed ?? []).filter((other) => other !== name);
      return {
        experimental: {
          ...experimental,
          durableExtensions: { ...switches, removed: [...removed, name] },
        },
      };
    });
    writeHumanLine(
      c.yellow(
        `  Plugin ${name} crashed the server at ${note.at} (${note.message}), so it is off. ` +
          `Fix it, then \`oppi extensions enable ${name}\`.`,
      ),
    );
    cliLog.warn("server.crashed_plugin_turned_off", { plugin: name, path, crashedAt: note.at });
    return;
  }
  if (note.safeMode) {
    const reason =
      `the server crashed ${EARLY_CRASH_SECONDS} seconds or less after its last start, at ` +
      `${note.at}, so this run starts in safe mode; restart it to load owner plugins again`;
    startInSafeMode(reason);
    writeHumanLine(c.yellow(`  Safe mode: ${reason}. The crash: ${note.message}`));
    cliLog.warn("server.safe_mode", { crashedAt: note.at });
  }
}

function reportUncaughtException(dataDir: string, err: unknown): void {
  const plugin = pluginForError(err);
  const where = plugin ? ` in plugin ${plugin.name}` : "";
  writeStderrLine(`${c.red(`Uncaught exception${where}:`)} ${safeErrorMessage(err)}`);
  const frames = stackFrames(err);
  if (frames) writeStderrLine(c.dim(frames));
  cliLog.error("server.uncaught_exception", {
    error: safeErrorMessage(err),
    ...(plugin ? { plugin: plugin.name, pluginSource: plugin.source } : {}),
  });
  const note =
    plugin?.source === "owner"
      ? { plugin: { name: plugin.name, path: plugin.facet ?? plugin.dir } }
      : !plugin && process.uptime() < EARLY_CRASH_SECONDS
        ? { safeMode: true as const }
        : undefined;
  if (!note) return;
  try {
    leaveCrashNote(dataDir, {
      at: new Date().toISOString(),
      message: safeErrorMessage(err),
      ...note,
    });
  } catch (noteError) {
    writeStderrLine(`${c.red("Could not record the crash:")} ${safeErrorMessage(noteError)}`);
  }
}
