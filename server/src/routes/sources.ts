import { listSources, SourceReader } from "../source-reads.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/**
 * Data sources for live documents: `GET /data-sources` lists the enabled data sources with their
 * parameters and columns, and `GET /data-sources/{source}/{file}` serves one read
 * (`source-reads.ts`) as CSV or GeoJSON, a 304, or `{ error: { code, message, param? } }`. Owner
 * routes: the owner and paired devices. A disabled extension's data sources are absent from both.
 */
export function createSourceRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const reader = new SourceReader();
  return async ({ method, path, url, req, res }) => {
    if (method !== "GET") return false;
    if (path === "/data-sources") {
      helpers.compressedJson(req, res, listSources(await ctx.sessions.pluginSources()));
      return true;
    }
    const match = /^\/data-sources\/([^/]+)\/([^/]+)$/.exec(path);
    if (!match) return false;
    const ifNoneMatch = req.headers["if-none-match"];
    const answer = await reader.read(await ctx.sessions.pluginSources(), {
      source: match[1] as string,
      file: match[2] as string,
      query: url.searchParams,
      pathBytes: Buffer.byteLength(req.url ?? `${url.pathname}${url.search}`),
      ...(typeof ifNoneMatch === "string" ? { ifNoneMatch } : {}),
    });
    res.writeHead(answer.status, answer.headers);
    res.end(answer.body);
    return true;
  };
}
