import { closeSync, constants, fstatSync, openSync, readSync } from "node:fs";

/**
 * Text of a regular file, or null when it is anything else, is larger than `maxBytes`, or cannot
 * be read. For files of a workspace: these reads block the server's one thread, so the open
 * never waits, and type and size are the opened descriptor's, as the path may change at any moment.
 */
export function readPlainFile(
  path: string,
  maxBytes: number,
  { followLink = false }: { followLink?: boolean } = {},
): string | null {
  try {
    const descriptor = openSync(
      path,
      constants.O_RDONLY |
        constants.O_NONBLOCK |
        constants.O_NOCTTY |
        (followLink ? 0 : constants.O_NOFOLLOW),
    );
    try {
      const stat = fstatSync(descriptor);
      if (!stat.isFile() || stat.size > maxBytes) return null;
      const bytes = Buffer.allocUnsafe(stat.size);
      return bytes.toString("utf8", 0, readSync(descriptor, bytes, 0, stat.size, 0));
    } finally {
      closeSync(descriptor);
    }
  } catch {
    return null;
  }
}
