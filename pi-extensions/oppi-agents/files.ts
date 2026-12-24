// Reads one file of the folder of agents: only one that really lies there, never what a link leads to, and nothing that
// could keep a reader waiting, such as a pipe.

import { constants } from "node:fs";
import { open, realpath } from "node:fs/promises";
import { dirname, join } from "node:path";

const MAX_BYTES = 1_048_576;

/** The bytes of `path`, given from `folder` on, or what is wrong with it, to go on after its name: never with a full path. */
export async function fileIn(folder: string, path: string): Promise<Buffer | string> {
  let file: Awaited<ReturnType<typeof open>> | undefined;
  try {
    const real = join(await realpath(folder), path);
    if ((await realpath(dirname(real))) !== dirname(real)) return "lies behind a link";
    file = await open(real, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = await file.stat();
    if (!stat.isFile()) return "is no file";
    return stat.size > MAX_BYTES ? "is larger than 1 MB" : await file.readFile();
  } catch (error) {
    const { code } = error as NodeJS.ErrnoException;
    return code === "ENOENT" ? "isn't there" : code === "ELOOP" ? "is a link" : "can't be read";
  } finally {
    await file?.close();
  }
}
