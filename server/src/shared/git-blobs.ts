import { execGit, SandboxGitRefusedError, type GitTrust } from "./git-safe.js";
import { HttpStatusError } from "./http-status-error.js";
import { expandHome } from "./path-utils.js";

/**
 * File bytes as Git stores them at a revision, for a diff of a file that has no
 * text diff: the client shows the file itself, from the commit's blob and not
 * the working tree.
 */

const GIT_TIMEOUT_MS = 5000;
const MAX_BUFFER_EXCEEDED = "ERR_CHILD_PROCESS_STDIO_MAXBUFFER";

/**
 * Blobs of an immutable revision, kept briefly so the byte ranges of one
 * playback (AVPlayer asks for many) read Git once. Bounded by entries, total
 * bytes, and age.
 */
const CACHE_MAX_ENTRIES = 4;
const CACHE_MAX_BYTES = 128 * 1024 * 1024;
const CACHE_TTL_MS = 120_000;
const blobCache = new Map<string, { bytes: Buffer; at: number }>();

/** `HEAD`, a commit hash, or the first parent of either. */
const BLOB_REVISION = /^(?:HEAD|[0-9a-f]{4,64})\^?$/i;

export class GitBlobError extends HttpStatusError {}

export type GitBlobRead =
  | { kind: "ok"; bytes: Buffer }
  | { kind: "missing" }
  /** Past `maxBytes`; `prefix` holds the first bytes read. */
  | { kind: "too-large"; prefix: Buffer };

/** Whether `bytes` looks like binary data: it holds a NUL byte. */
export function bytesLookBinary(bytes: Buffer): boolean {
  return bytes.includes(0);
}

/**
 * A Git failure that means "no such revision or path" is a miss. Anything else
 * (a timeout, git not starting, the sandbox refusing the command) is a server
 * error, not a missing file.
 */
function throwUnlessMissing(error: Error & { code?: unknown; killed?: unknown }): void {
  const exited = typeof error.code === "number" && error.killed !== true;
  if (error instanceof SandboxGitRefusedError || !exited) {
    throw new GitBlobError(500, "Failed to read the file from Git.");
  }
}

/**
 * Read `<revision>:<path>`. `show` is the one subcommand that reads a blob for
 * both host and sandbox trust. With `blobOnly`, a path naming anything but a
 * file (`show` lists a folder's names, and prints the whole patch of a commit a
 * submodule link names) is a miss: the object is pinned with `rev-parse` and
 * shown only when it peels to a blob. A remote repository is always read so.
 */
export async function readGitBlob(
  trust: GitTrust,
  cwd: string,
  revision: string,
  path: string,
  maxBytes: number,
  blobOnly = false,
): Promise<GitBlobRead> {
  let object = `${revision}:${path}`;
  if (blobOnly || trust.kind === "remote") {
    const pinned = await execGit(
      trust,
      expandHome(cwd),
      ["rev-parse", "--verify", "--quiet", object],
      {
        timeout: GIT_TIMEOUT_MS,
      },
    );
    if (pinned.error) {
      throwUnlessMissing(pinned.error);
      return { kind: "missing" };
    }
    object = `${String(pinned.stdout).trim()}^{blob}`;
  }
  const { error, stdout } = await execGit(trust, expandHome(cwd), ["show", object], {
    timeout: GIT_TIMEOUT_MS,
    maxBuffer: maxBytes,
    encoding: "buffer",
  });
  // `encoding: "buffer"` makes stdout a Buffer; a refused command has none and fails below.
  const bytes = stdout as Buffer;
  if (!error) return { kind: "ok", bytes };
  if (error.code === MAX_BUFFER_EXCEEDED) return { kind: "too-large", prefix: bytes };
  throwUnlessMissing(error);
  return { kind: "missing" };
}

/** The commit a revision names now, so a moving `HEAD` can key the cache; null when it names none. */
async function pinRevision(trust: GitTrust, cwd: string, revision: string): Promise<string | null> {
  if (!/^HEAD/i.test(revision)) return revision;
  const { error, stdout } = await execGit(
    trust,
    expandHome(cwd),
    ["rev-parse", "--verify", "--quiet", `${revision}^{commit}`],
    { timeout: GIT_TIMEOUT_MS },
  );
  if (error) {
    throwUnlessMissing(error);
    return null;
  }
  return String(stdout).trim();
}

async function readCachedGitBlob(
  trust: GitTrust,
  cwd: string,
  revision: string,
  path: string,
  maxBytes: number,
  blobOnly: boolean,
): Promise<GitBlobRead> {
  const pinned = await pinRevision(trust, cwd, revision);
  if (pinned === null) return { kind: "missing" };
  const machine = trust.kind === "remote" ? trust.machine : "";
  const key = `${machine}\0${cwd}\0${pinned}\0${path}\0${blobOnly}`;
  const hit = blobCache.get(key);
  if (hit && Date.now() - hit.at < CACHE_TTL_MS) {
    blobCache.delete(key);
    blobCache.set(key, hit); // most recently used last
    return { kind: "ok", bytes: hit.bytes };
  }
  blobCache.delete(key);
  const blob = await readGitBlob(trust, cwd, pinned, path, maxBytes, blobOnly);
  if (blob.kind === "ok" && blob.bytes.length <= CACHE_MAX_BYTES) {
    blobCache.set(key, { bytes: blob.bytes, at: Date.now() });
    let total = 0;
    for (const entry of blobCache.values()) total += entry.bytes.length;
    for (const [oldKey, entry] of blobCache) {
      if (blobCache.size <= CACHE_MAX_ENTRIES && total <= CACHE_MAX_BYTES) break;
      blobCache.delete(oldKey);
      total -= entry.bytes.length;
    }
  }
  return blob;
}

/**
 * The bytes of `path` at `revision`, both as a request names them, for showing the file: at most
 * `maxBytes`. `blobOnly` answers 404 for a path that names a folder.
 */
export async function requestedGitBlob(
  args: { trust: GitTrust; cwd: string; revision: string; path: string; blobOnly?: boolean },
  maxBytes: number,
): Promise<Buffer> {
  const { trust, cwd, revision, path, blobOnly = false } = args;
  if (!BLOB_REVISION.test(revision)) throw new GitBlobError(400, "rev parameter invalid");
  if (path.trim().length === 0) throw new GitBlobError(400, "path parameter required");
  if (path.includes("\0")) throw new GitBlobError(400, "path parameter invalid");

  const blob = await readCachedGitBlob(trust, cwd, revision, path, maxBytes, blobOnly);
  if (blob.kind === "missing") throw new GitBlobError(404, "File not found at revision");
  if (blob.kind === "too-large") {
    const megabytes = Math.round(maxBytes / (1024 * 1024));
    throw new GitBlobError(413, `File too large to preview (max ${megabytes} MB).`);
  }
  return blob.bytes;
}
