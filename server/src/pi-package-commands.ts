/**
 * Runs the npm and git commands of Pi's package manager from the home folder, as when Oppi runs
 * as a service. Pi names no folder for most of them, so they would take the one the server was
 * started in, and package managers read settings from their folder. The server itself stays where
 * it is: its relative paths and its own Skill list follow that folder.
 *
 * It changes Pi's class, once for the process, because Pi's resource loader makes package
 * managers of its own. Import it for that effect.
 */
import { homedir } from "node:os";
import { DefaultPackageManager } from "@earendil-works/pi-coding-agent";

type Run = (command: string, args: string[], options?: { cwd?: string }) => unknown;

const methods = DefaultPackageManager.prototype as unknown as Record<string, Run | undefined>;

function replace(name: string, wrap: (run: Run) => Run): void {
  const run = methods[name];
  if (typeof run !== "function")
    throw new Error(`Pi's package manager no longer has ${name}; update its use in Oppi`);
  methods[name] = wrap(run);
}

for (const name of ["runCommand", "runCommandCapture"])
  replace(
    name,
    (run) =>
      function (this: unknown, command, args, options) {
        return run.call(this, command, args, { ...options, cwd: options?.cwd ?? homedir() });
      },
  );

// This one takes no folder. It returns only after the command has ended, so no other code of this
// thread runs while the folder differs. Worker threads (the TLS worker) and file operations already
// handed over share the process's folder and see the other one for that moment, so a relative path
// must not reach them: the server makes its data directory absolute as it starts.
replace(
  "runCommandSync",
  (run) =>
    function (this: unknown, command, args) {
      const serverFolder = process.cwd();
      process.chdir(homedir());
      try {
        return run.call(this, command, args);
      } finally {
        process.chdir(serverFolder);
      }
    },
);
