/**
 * Where the app's diagnostics are on this computer: the Oppi server's data folder, and the folder the
 * `oppi-roam` plugin keeps for each Pi Roam here. Both hold `diagnostics/telemetry/` with the same files.
 */
import { existsSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";

/** `--data-dir` or `OPPI_DATA_DIR` names the one folder to read; without either, every one there is. */
export function reviewDataDirs(given: string | undefined, home = homedir()): string[] {
  const only = given ?? process.env.OPPI_DATA_DIR;
  if (only) return [resolve(only)];
  // `pi-roam paths`: Application Support on macOS, else XDG_DATA_HOME.
  const pis =
    process.platform === "darwin"
      ? join(home, "Library", "Application Support", "Pi", "pis")
      : join(process.env.XDG_DATA_HOME || join(home, ".local", "share"), "pi", "pis");
  return [join(home, ".config", "oppi"), ...folders(pis).map((pi) => join(pis, pi, "oppi.mobile"))];
}

function folders(dir: string): string[] {
  try {
    return readdirSync(dir).sort();
  } catch {
    return [];
  }
}

const telemetryFolder = (dataDir: string): string => join(dataDir, "diagnostics", "telemetry");

/** The telemetry folders in `dataDirs` that exist; those looked for when none does. */
export function telemetryFolders(dataDirs: string | readonly string[]): string[] {
  const all = [dataDirs].flat().map(telemetryFolder);
  const there = all.filter((dir) => existsSync(dir));
  return there.length > 0 ? there : all;
}

/** The daily JSONL files of `telemetryDirs` whose names begin with one of `prefixes`, whole paths, by day. */
export function dailyFiles(
  telemetryDirs: string | readonly string[],
  prefixes: readonly string[],
): string[] {
  return [telemetryDirs]
    .flat()
    .flatMap((dir) =>
      folders(dir)
        .filter((file) => file.endsWith(".jsonl") && prefixes.some((each) => file.startsWith(each)))
        .map((file) => join(dir, file)),
    )
    .sort((a, b) => basename(a).localeCompare(basename(b)));
}
