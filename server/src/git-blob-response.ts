import type { IncomingMessage, ServerResponse } from "node:http";
import { basename, extname } from "node:path";

import {
  browseSizeLimit,
  getContentType,
  MAX_BROWSE_IMAGE_FILE_SIZE,
} from "./file-serving-policy.js";
import { requestedGitBlob } from "./shared/git-blobs.js";
import type { GitTrust } from "./shared/git-safe.js";
import { logRejectedByteRange, parseByteRangeHeader } from "./http-range.js";

/**
 * Serve one blob (GET/HEAD, one byte range) with the browse size limit for its
 * type. `blobOnly` answers 404 for a path that names a folder.
 */
export async function serveGitBlob(
  req: IncomingMessage,
  res: ServerResponse,
  args: { trust: GitTrust; cwd: string; revision: string; path: string; blobOnly?: boolean },
): Promise<void> {
  const contentType = getContentType(extname(args.path).toLowerCase(), basename(args.path));
  // A blob is buffered to answer, so streaming media gets the largest cap, not none.
  const maxBytes = browseSizeLimit(contentType) ?? MAX_BROWSE_IMAGE_FILE_SIZE;
  const bytes = await requestedGitBlob(args, maxBytes);
  const headers: Record<string, string> = {
    "Content-Type": contentType,
    "Cache-Control": "private, no-cache",
    "Accept-Ranges": "bytes",
  };
  const rangeHeader = req.headers.range;
  const range = parseByteRangeHeader(rangeHeader, bytes.length);
  if (range.kind === "invalid" || range.kind === "unsatisfiable") {
    logRejectedByteRange("git_blob", rangeHeader, range.kind, bytes.length);
    res.writeHead(416, {
      ...headers,
      "Content-Range": `bytes */${bytes.length}`,
      "Content-Length": "0",
    });
    res.end();
    return;
  }
  const slice = range.kind === "valid" ? bytes.subarray(range.start, range.end + 1) : bytes;
  res.writeHead(range.kind === "valid" ? 206 : 200, {
    ...headers,
    ...(range.kind === "valid"
      ? { "Content-Range": `bytes ${range.start}-${range.end}/${bytes.length}` }
      : {}),
    "Content-Length": slice.length.toString(),
  });
  res.end(req.method?.toUpperCase() === "HEAD" ? undefined : slice);
}
