import type { FileHandle } from "node:fs/promises";

import { type AudioArtwork, readAudioArtwork } from "./audio-artwork.js";
import type { AudioByteSource } from "./audio-bytes.js";
import { readAudioHeaders } from "./audio-duration.js";
import { readAudioTags } from "./audio-tags.js";
import { openVerifiedFile } from "./current-file.js";
import type { MediaInfo } from "./types/workspace-files.js";

/**
 * Audio metadata from file headers, so a compact player can label a clip before
 * playback without the client downloading audio bytes.
 *
 * Three bounded passes read the same file: `audio-duration.ts` for the length
 * and format, `audio-tags.ts` for title, artist and album, and
 * `audio-artwork.ts` for an embedded cover. Each pass has its own budget, so a
 * malformed section never costs another. Formats with no parser here have no
 * label. Results, including "unknown", are cached per file version so a file
 * is parsed once; the cover's bytes are not kept, and the artwork route reads
 * them again.
 */

const PARSE_DEADLINE_MS = 5_000;
const MAX_CACHE_ENTRIES = 256;
const cache = new Map<string, Promise<MediaInfo>>();

/**
 * Reads through the handle `openVerifiedFile` proves is the checked path, so a
 * symlink swapped in after the confinement check cannot redirect the parse.
 * An open failure keeps `openVerifiedFile`'s status: 404 for a swapped or
 * vanished path, 500 when the server cannot read the file.
 */
export async function readAudioMediaInfo(
  realPath: string,
): Promise<{ kind: "ok"; info: MediaInfo } | { kind: "error"; status: number }> {
  const opened = await openVerifiedFile(realPath);
  if (opened.kind === "error") return opened;
  const { handle, size } = opened;
  let key: string;
  try {
    const info = await handle.stat();
    key = `${info.dev}:${info.ino}:${info.size}:${info.mtimeMs}`;
  } catch {
    await handle.close();
    return { kind: "error", status: 500 };
  }
  let parsed = cache.get(key);
  if (parsed) {
    await handle.close();
  } else {
    parsed = parseMediaInfo(handle, size);
    cache.set(key, parsed);
    if (cache.size > MAX_CACHE_ENTRIES) {
      const oldest = cache.keys().next().value;
      if (oldest !== undefined) cache.delete(oldest);
    }
  }
  return { kind: "ok", info: await parsed };
}

/**
 * The embedded cover of the file at `realPath`, with the file version it was
 * read from (the response's tag). `artwork` is undefined when the file has no
 * cover the artwork pass serves.
 */
export async function readAudioArtworkFile(realPath: string): Promise<
  | {
      kind: "ok";
      artwork: AudioArtwork | undefined;
      version: { etag: string; modifiedMs: number };
    }
  | { kind: "error"; status: number }
> {
  const opened = await openVerifiedFile(realPath);
  if (opened.kind === "error") return opened;
  const { handle, size } = opened;
  try {
    const artwork = await readAudioArtwork(
      byteSource(handle, size),
      AbortSignal.timeout(PARSE_DEADLINE_MS),
    );
    return {
      kind: "ok",
      artwork,
      version: { etag: `"${opened.version}"`, modifiedMs: opened.modifiedMs },
    };
  } finally {
    await handle.close().catch(() => {});
  }
}

function byteSource(handle: FileHandle, size: number): AudioByteSource {
  return {
    size,
    read: async (buffer: Uint8Array, position: number) =>
      (await handle.read(buffer, 0, buffer.length, position)).bytesRead,
  };
}

async function parseMediaInfo(handle: FileHandle, size: number): Promise<MediaInfo> {
  try {
    const source = byteSource(handle, size);
    // Unknown, truncated, or over-deadline audio has no label, not an error:
    // the client keeps its playback controls and learns the length on play.
    const deadline = AbortSignal.timeout(PARSE_DEADLINE_MS);
    const headers = await readAudioHeaders(source, deadline);
    const tags = await readAudioTags(source, deadline);
    const artwork = await readAudioArtwork(source, deadline);
    const info: MediaInfo = {};
    if (headers.durationSeconds !== undefined) info.durationSeconds = headers.durationSeconds;
    if (headers.format) info.format = headers.format;
    if (tags) info.tags = tags;
    if (artwork) info.artwork = { mimeType: artwork.mimeType };
    return info;
  } finally {
    await handle.close().catch(() => {});
  }
}
