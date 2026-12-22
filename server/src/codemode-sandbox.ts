import { CodemodeSandbox, loadQuickJSWasm } from "@earendil-works/pi-codemode";

/** VM memory of one codemode script; the VM runs in a worker of the server process. */
const CODEMODE_SCRIPT_MEMORY_LIMIT_BYTES = 256 * 1024 * 1024;
/**
 * Codemode script VMs alive at once on this server. A script that waits only on parked nested calls
 * (an ask, a subagent, a foreground `bash` job) parks too and has no VM; one waiting on a call that
 * runs keeps its VM. An idle waiting VM measured about 11-13 MB of RSS on Node 26; at worst
 * 32 × 256 MiB. Nothing bounds their CPU beyond this.
 */
const MAX_CODEMODE_SCRIPTS = 32;

/**
 * The server's codemode sandbox: one VM worker per script, at most `maxAlive`. A script past that,
 * new or woken from a park, waits in line for a VM; Stop and its deadline end it there at once.
 *
 * `acquireWorker` is synchronous, so the line is in front of it: the sandbox reads `wasm` for each
 * script and awaits it right before `acquireWorker`. The slot is taken once the module is loaded,
 * so nothing can fail between taking it and `acquireWorker`, which returns its release. A script
 * that ended in line keeps its place: its turn starts a worker that is stopped at once.
 *
 * The line moves only while VMs end, so a tool must not run while it waits for another session,
 * whose script may be in line: it parks (`ToolPark`) instead.
 */
export function codemodeScriptSandbox(maxAlive = MAX_CODEMODE_SCRIPTS): CodemodeSandbox {
  let taken = 0;
  const line: Array<() => void> = [];
  const release = (): void => {
    const next = line.shift();
    // The slot passes to the next script, or is free.
    if (next) next();
    else taken--;
  };
  return new CodemodeSandbox({
    memoryLimitBytes: CODEMODE_SCRIPT_MEMORY_LIMIT_BYTES,
    get wasm() {
      return loadQuickJSWasm().then(async (module) => {
        if (taken < maxAlive) taken++;
        else await new Promise<void>((resolve) => line.push(resolve));
        return module;
      });
    },
    acquireWorker: () => release,
  });
}
