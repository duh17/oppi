// The process that reads Pi Roam's files (`files.ts`), bundled into `core/child.js` by `scripts/build-core.mjs`: a plugin is
// one bundle, which has no file a process could start from. `reader.ts` starts it, asks it and ends it.

import { type Reads, reads, Unreadable } from "./files.ts";

export type Asked = { readonly id: number; readonly dataDir: string; readonly read: keyof Reads; readonly args: never };
export type Told = { readonly id: number; readonly value?: unknown; readonly unreadable?: string; readonly failed?: string };

process.on("message", ({ id, dataDir, read, args }: Asked) => {
  let told: Told;
  try {
    told = { id, value: reads(dataDir)[read](args) };
  } catch (error) {
    // Never the words of an error of SQLite's: they may have what was asked for.
    told = { id, ...(error instanceof Unreadable ? { unreadable: error.message } : { failed: (error as Error).name }) };
  }
  process.send?.(told);
});
// With Pi Roam gone there is nobody to read for. A read that runs when it crashes ends first: nothing is heard before.
process.on("disconnect", () => process.exit());
