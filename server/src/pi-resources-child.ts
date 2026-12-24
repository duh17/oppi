/** The child process of `pi-resources-process.ts`: answers one operation after another. */

import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { Worker } from "node:worker_threads";

import { CHILD_READY, type PiResourcesAnswer } from "./pi-resources-process.js";
import { piResourceOperations } from "./pi-resources.js";
import { httpStatusForPiResourceError } from "./settings/pi-resource-errors.js";

/** The server parses the answer on its one thread, and the folder decides how long it is. */
const MAX_ANSWER_BYTES = 8 * 1024 * 1024;

/** Per file and per operation. A machine with 50 Skills has 200 KB of these files in all. */
const MAX_FILE_BYTES = 1024 * 1024;
const MAX_OPERATION_BYTES = 8 * 1024 * 1024;

/** Of the whole process, which starts with about 150 MB. */
const MAX_MEMORY_BYTES = 512 * 1024 * 1024;

let bytesLeft = MAX_OPERATION_BYTES;

function spendBytes(path: unknown, stat: fs.Stats): void {
  if (!stat.isFile()) throw new Error(`${String(path)} is not a plain file`);
  if (stat.size > MAX_FILE_BYTES) throw new Error(`${String(path)} is larger than 1 MB`);
  bytesLeft -= stat.size;
  if (bytesLeft < 0) throw new Error("This folder's Pi files are too large to read");
}

/**
 * Makes the two ways files are read here, Pi's `readFileSync` and `openVerifiedFile`'s `open`,
 * fail for what is not a plain file or is too much. An endless device would otherwise fill
 * gigabytes of memory in the first second of the time limit.
 */
function limitReads(): void {
  const { readFileSync } = fs;
  const { open } = fs.promises;
  const { O_RDONLY, O_NONBLOCK, O_NOCTTY } = fs.constants;
  fs.promises.open = async (path, flags, mode) => {
    const handle = await open(path, flags, mode);
    try {
      spendBytes(path, await handle.stat());
      return handle;
    } catch (error) {
      await handle.close();
      throw error;
    }
  };
  fs.readFileSync = ((path: fs.PathOrFileDescriptor, options: BufferEncoding) => {
    if (typeof path === "number") return readFileSync(path, options);
    const descriptor = fs.openSync(path, O_RDONLY | O_NONBLOCK | O_NOCTTY);
    try {
      spendBytes(path, fs.fstatSync(descriptor));
      return readFileSync(descriptor, options);
    } finally {
      fs.closeSync(descriptor);
    }
  }) as typeof readFileSync;
  syncBuiltinESMExports();
}

/**
 * Ends this process when it uses too much memory, or when the server is gone. The bytes read do
 * not bound the memory: Pi turns 1 MB of ignore rules into 1.5 GB or more in a deep folder. A
 * thread of its own, since Pi's work keeps this one from noticing either.
 */
function limitMemory(): void {
  const watch = `
    const server = process.ppid;
    setInterval(() => {
      if (process.memoryUsage().rss > ${MAX_MEMORY_BYTES} || process.ppid !== server)
        process.kill(process.pid, "SIGKILL");
    }, 50);`;
  new Worker(watch, { eval: true, execArgv: [] }).unref();
}

const TOO_LARGE: PiResourcesAnswer = {
  status: 413,
  message: "This folder's Pi files are too large to list",
};

async function answer(
  operation: keyof typeof piResourceOperations,
  args: unknown[],
): Promise<PiResourcesAnswer> {
  try {
    const run = piResourceOperations[operation] as (...args: unknown[]) => Promise<unknown>;
    bytesLeft = MAX_OPERATION_BYTES;
    const value = await run(...args);
    // Pi goes on without an ignore file or a Skill it could not read.
    return bytesLeft < 0 ? TOO_LARGE : { value };
  } catch (error) {
    return {
      // The quick-action routes answer an error they do not know with 500, the others with 400.
      status: httpStatusForPiResourceError(error, operation === "promptTemplates" ? 500 : 400),
      message: error instanceof Error ? error.message : String(error),
    };
  }
}

limitMemory();
limitReads();
process.on("message", (message) => {
  const [operation, args] = message as [keyof typeof piResourceOperations, unknown[]];
  void answer(operation, args).then((result) => {
    const text = JSON.stringify(result);
    process.send?.(Buffer.byteLength(text) > MAX_ANSWER_BYTES ? JSON.stringify(TOO_LARGE) : text);
  });
});
process.once("disconnect", () => process.exit(0));
process.send?.(CHILD_READY);
