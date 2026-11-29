import { stat } from "node:fs/promises";

import { sendExactFileBytes, sendFileBytes } from "../current-file.js";
import { readAudioArtworkFile, readAudioMediaInfo } from "../media-info.js";
import {
  listSources,
  SourceReader,
  trackGone,
  trackLabel,
  type ServedTrack,
  type SourceReply,
} from "../source-reads.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/**
 * Data sources for live documents: `GET /data-sources` lists the enabled data sources with their
 * parameters and columns, and `GET /data-sources/{source}/{file}` serves one read
 * (`source-reads.ts`) as CSV or GeoJSON, a 304, or `{ error: { code, message, param? } }`.
 *
 * An audio source's read names a file, which this route sends as the file route does
 * (`sendFileBytes`: ranges, the file's own type and `ETag`, `If-Range`), for `GET` and `HEAD`.
 * Beside it, as `/files/current` has them, `{file}/media-info` answers the track's label (the
 * file's `MediaInfo` with the answer's words over its tags) and `{file}/media-artwork` its
 * embedded cover. Every one of them runs the read first, so its parameters, time limit, read
 * slots and `maxAge` stand; no response names the file's path.
 *
 * Owner routes: the owner and paired devices. A disabled extension's data sources are absent from
 * every one.
 */
export function createSourceRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const reader = new SourceReader();
  return async ({ method, path, url, req, res }) => {
    const verb = method.toUpperCase();
    if (path === "/data-sources") {
      if (verb !== "GET") return false;
      helpers.compressedJson(req, res, listSources(await ctx.sessions.pluginSources()));
      return true;
    }
    const match = /^\/data-sources\/([^/]+)\/([^/]+?)(?:\/(media-info|media-artwork))?$/.exec(path);
    if (!match) return false;
    const [, source = "", file = "", part] = match;
    // A label and a cover belong to a track only; HEAD reads the track itself.
    if (part ? verb !== "GET" || !file.endsWith(".audio") : verb !== "GET" && verb !== "HEAD")
      return false;
    const ifNoneMatch = req.headers["if-none-match"];
    const answer = await reader.read(await ctx.sessions.pluginSources(), {
      source,
      file,
      query: url.searchParams,
      pathBytes: Buffer.byteLength(req.url ?? `${url.pathname}${url.search}`),
      ...(typeof ifNoneMatch === "string" && !part ? { ifNoneMatch } : {}),
    });
    if (!answer.track) {
      send(answer, verb);
      return true;
    }
    const { track } = answer;
    if (part === "media-info") {
      const read = await readAudioMediaInfo(track.filePath);
      if (read.kind === "error") send(trackGone(track), verb);
      else helpers.json(res, trackLabel(track, read.info));
    } else if (part === "media-artwork") {
      const read = await readAudioArtworkFile(track.filePath);
      if (read.kind === "error") send(trackGone(track), verb);
      else if (!read.artwork) helpers.error(res, 404, "No embedded artwork");
      else
        sendExactFileBytes(
          req,
          res,
          verb,
          { bytes: read.artwork.bytes, contentType: read.artwork.mimeType },
          { version: read.version },
        );
    } else {
      await sendTrack(track, verb);
    }
    return true;

    function send(reply: SourceReply, sendVerb: string): void {
      res.writeHead(reply.status, reply.headers);
      res.end(sendVerb === "HEAD" ? undefined : reply.body);
    }

    /**
     * The file in byte ranges under its own version. A file that went away since its answer was
     * kept is the read's failure in its words, not the file route's.
     */
    async function sendTrack(served: ServedTrack, sendVerb: string): Promise<void> {
      try {
        await stat(served.filePath);
      } catch {
        send(trackGone(served), sendVerb);
        return;
      }
      await sendFileBytes(
        req,
        res,
        sendVerb,
        { filePath: served.filePath, size: served.size, contentType: served.contentType },
        { rangeLogTag: "data-source" },
      );
    }
  };
}
