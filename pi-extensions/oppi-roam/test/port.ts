// Ports for the tests. Phones come in by a port the settings file names, from 1024 up, so none can be asked for by 0 as
// another server's is. Nothing but Node is imported: another plugin's tests take it from here, where this one isn't installed.

import { createServer } from "node:net";
import { setTimeout as sleep } from "node:timers/promises";

/** Below those a system gives away by itself (macOS from 49152, Linux from 32768), and none that something is known to use. */
const [FIRST, COUNT] = [20_000, 12_000];
/** Those of one process come after each other: test files run beside each other, with numbers beside each other. */
const EACH = 16;
let given = 0;

/** Whether nobody has `port` now. */
const isFree = (port: number) =>
  new Promise<boolean>((resolve, reject) => {
    const server = createServer().once("error", (error: NodeJS.ErrnoException) => (error.code === "EADDRINUSE" ? resolve(false) : reject(error)));
    server.listen(port, "127.0.0.1", () => server.close(() => resolve(true)));
  });

/** A port nobody has now. Somebody can take it before it is used: `openGate` is for one that is used at once. */
export async function freePort(): Promise<number> {
  for (;;) {
    const port = FIRST + ((process.pid * EACH + given) % COUNT);
    given += 1;
    if (await isFree(port)) return port;
  }
}

/** The plugin's word for its gate, where phones come in (`phone/phones.ts`). */
type Gate = { readonly port: number; readonly open: boolean };
const TRIES = 5;
/**
 * The port phones come in by, once the gate is open there. `set` writes it into the settings, `gate` is what the plugin
 * says of its gate. One that somebody took since `pick` found it free is given up for another; nothing else is tried again.
 */
export async function openGate(set: (port: number) => Promise<void>, gate: () => Gate | undefined, pick = freePort): Promise<number> {
  for (let tries = 1; ; tries += 1) {
    const port = await pick();
    await set(port);
    for (const end = Date.now() + 20_000; gate()?.port !== port; await sleep(20)) if (Date.now() > end) throw new Error(`Never came: the gate at port ${port}`);
    if (gate()?.open) return port;
    if (tries === TRIES || (await isFree(port))) throw new Error(`The gate didn't open at port ${port}`);
  }
}
