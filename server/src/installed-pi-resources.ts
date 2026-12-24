import { DefaultPackageManager, type SettingsManager } from "@earendil-works/pi-coding-agent";
import "./pi-package-commands.js";

/**
 * Pi looks for a globally installed user package by running the `npmCommand` setting, and a
 * project's settings override the user's. Makes `settings` answer with the user's own command.
 */
export function useGlobalNpmCommand(settings: SettingsManager): void {
  settings.getNpmCommand = () => settings.getGlobalSettings().npmCommand;
}

/**
 * A folder's Pi resources for a list: what is there and what its installed packages hold. A
 * package that is not installed is left out; the next session start in a trusted host folder
 * installs it. The
 * `settingsManager` is the list's own, since it takes the user's `npmCommand` from here on.
 */
export function resolveInstalledPiResources(options: {
  cwd: string;
  agentDir: string;
  settingsManager: SettingsManager;
}): ReturnType<DefaultPackageManager["resolve"]> {
  useGlobalNpmCommand(options.settingsManager);
  return new DefaultPackageManager(options).resolve(async () => "skip");
}
