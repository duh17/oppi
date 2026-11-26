import type { IncomingHttpHeaders, ServerResponse } from "node:http";

/**
 * Conditional reads (RFC 9110 §13) for routes that serve a file's bytes.
 *
 * Every such response names the version it carries in an `ETag`, so a client
 * cache keys on that version, and a client that already holds it asks again
 * with `If-None-Match`: a match is a `304` with no body. `If-Modified-Since`
 * is honoured only when the request has no `If-None-Match`, as the RFC orders
 * them; it compares whole seconds, so an edit within the same second as the
 * date it names is not seen — clients that need certainty send the tag.
 */

/** Weak comparison: `W/"x"` and `"x"` name the same version for a read. */
function opaqueTag(tag: string): string {
  const trimmed = tag.trim();
  return trimmed.startsWith("W/") ? trimmed.slice(2) : trimmed;
}

/**
 * True when the request already holds the version `etag` names (or the file
 * last changed no later than its `If-Modified-Since`), so a GET or HEAD
 * answers `304`.
 */
export function isNotModified(
  headers: IncomingHttpHeaders | undefined,
  etag: string,
  modifiedMs?: number,
): boolean {
  if (!headers) return false;
  const ifNoneMatch = headers["if-none-match"];
  if (typeof ifNoneMatch === "string") {
    const wanted = opaqueTag(etag);
    return ifNoneMatch
      .split(",")
      .some((candidate) => candidate.trim() === "*" || opaqueTag(candidate) === wanted);
  }
  const ifModifiedSince = headers["if-modified-since"];
  if (typeof ifModifiedSince !== "string" || modifiedMs === undefined) return false;
  const since = Date.parse(ifModifiedSince);
  // HTTP dates have one-second resolution; a later sub-second write still counts.
  return Number.isFinite(since) && Math.floor(modifiedMs / 1000) * 1000 <= since;
}

/** `304 Not Modified` with the validators and the caching headers of the 200 it stands for. */
export function sendNotModified(res: ServerResponse, headers: Record<string, string>): number {
  const kept: Record<string, string> = {};
  for (const [name, value] of Object.entries(headers)) {
    // A 304 carries no body, so nothing that describes one.
    if (/^content-(type|length|encoding|range)$/i.test(name)) continue;
    kept[name] = value;
  }
  res.writeHead(304, kept);
  res.end();
  return 304;
}
