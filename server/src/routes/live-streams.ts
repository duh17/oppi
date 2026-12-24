import type { ServerResponse } from "node:http";
import { isRecord } from "../shared/json-shape.js";
import type { LiveStreamWatchersLine } from "../types.js";
import { LIVE_STREAMS_PATH, type LiveStreams } from "../live-streams/live-streams.js";
import type { StreamOrigin } from "../live-streams/store.js";
import { isLocalRequest } from "../request-trust.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/** `/media/v1/streams/{name}/pause` and `/resume`: the name, and which. */
const PAUSE_PATH = /^\/media\/v1\/streams\/([^/]+)\/(pause|resume)$/;
/** `/media/v1/streams/{name}/flv`: a local read. */
const READ_PATH = /^\/media\/v1\/streams\/([^/]+)\/flv$/;

/**
 * A local read of stream `name` as FLV: the response stays open until the relay ends the read,
 * whose reason goes in the `X-Oppi-Read-End` trailer, or the reader goes away. A tag's pieces
 * go out corked, as one write.
 */
function serveRead(streams: LiveStreams, name: string, res: ServerResponse): void {
  res.writeHead(200, {
    "Content-Type": "video/x-flv",
    "Cache-Control": "no-store",
    Trailer: "X-Oppi-Read-End",
  });
  res.flushHeaders();
  const detach = streams.read(name, {
    get backlog() {
      return res.writableLength;
    },
    write(chunks) {
      // Gone before its close event: nothing to write to.
      if (res.destroyed) return;
      res.cork();
      for (const chunk of chunks) res.write(chunk);
      res.uncork();
    },
    end(reason) {
      if (res.destroyed) return;
      res.addTrailers({ "X-Oppi-Read-End": reason });
      res.end();
    },
  });
  if (!detach) {
    // Removed between the check and now; the trailer says so.
    res.addTrailers({ "X-Oppi-Read-End": "removed" });
    res.end();
    return;
  }
  res.on("close", detach);
}

/** `/media/v1/streams/{name}/watchers`: the stream's watchers as they change. */
const WATCHERS_PATH = /^\/media\/v1\/streams\/([^/]+)\/watchers$/;

/**
 * Stream `name`'s watchers as JSON lines: the number now, then each change, until the caller
 * goes away or the server stops (which ends the response).
 */
function serveWatchers(streams: LiveStreams, name: string, res: ServerResponse): void {
  res.writeHead(200, { "Content-Type": "application/x-ndjson", "Cache-Control": "no-store" });
  res.flushHeaders();
  const stop = streams.onWatchers(
    name,
    (watchers) => {
      if (res.destroyed) return;
      const line: LiveStreamWatchersLine = { name, watchers };
      res.write(`${JSON.stringify(line)}\n`);
    },
    () => {
      if (!res.destroyed) res.end();
    },
  );
  res.on("close", stop);
}

/** `/media/v1/streams/{name}/show` and `/hide`: the name, and which. */
const ROW_PATH = /^\/media\/v1\/streams\/([^/]+)\/(show|hide)$/;

/**
 * Who asks to add or show a stream: the session `callerSessionId` names (the CLI sends the
 * session whose tool call runs it, `OPPI_CALLER_SESSION_ID`), else the owner.
 */
function callerOrigin(body: unknown): StreamOrigin {
  const sessionId = isRecord(body) ? body.callerSessionId : undefined;
  return typeof sessionId === "string" && sessionId.trim()
    ? { kind: "session", sessionId: sessionId.trim() }
    : { kind: "owner" };
}

/**
 * Live streams (`live-streams/live-streams.ts`). `GET /media/v1/streams` lists them: a paired
 * device sees names and states while the switch is on; the owner (the local socket, what
 * `oppi stream` uses) also sees each publish URL and the listener. Only the owner adds
 * (`POST`, `{ name }`) and removes (`DELETE /media/v1/streams/{name}`) streams.
 *
 * `POST /media/v1/streams/{name}/pause` and `/resume` are the owner's and a paired device's
 * too: a paired device is one of the owner's own, already trusted to watch and to run agents on
 * this Mac, and a pause only stops a publish, reversibly. Its answer is the device's view of
 * the stream, without the key. The lane on `/media/v1/streams/{name}` is a WebSocket upgrade,
 * answered in `server.ts`.
 *
 * `GET /media/v1/streams/{name}/flv` is a local read (`oppi stream read`): the owner's local
 * socket only, so it is for programs running as the owner on this Mac, agents included. A
 * request over the network, owner token or not, gets 404.
 *
 * `GET /media/v1/streams/{name}/watchers` is the owner's (`oppi stream watch`): JSON lines of the
 * stream's watchers (devices and local readers), the number now and then each change, open until
 * the caller leaves or the server stops. It follows the name, so it stays open through a pause, a
 * new publish, or the stream's removal (0).
 *
 * `POST /media/v1/streams/{name}/show`, `{ sessionId, label? }`, is the owner's (`oppi stream
 * show`, run from a tool call): the stream shows under the row of the tool call that durable
 * session runs now, until that call ends. `/hide`, `{ sessionId }`, takes it off again.
 *
 * An add and a show take `callerSessionId`, the session whose tool call asks: the stream, or its
 * publish, is then that session's (`LiveStreams.create`, `claim`), not the owner's.
 */
export function createLiveStreamRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, req, res, principal }) => {
    if (path !== LIVE_STREAMS_PATH && !path.startsWith(`${LIVE_STREAMS_PATH}/`)) return false;
    const streams = ctx.liveStreams;
    if (!streams) return false;
    const owner = principal?.kind === "owner";
    try {
      const read = method === "GET" ? READ_PATH.exec(path) : null;
      if (read) {
        // The owner's local socket only: never over the network, whatever the token, so a read
        // never leaves this Mac. Anything else gets the 404 of a route that is not there.
        if (!owner || !isLocalRequest(req)) return false;
        const name = read[1] ?? "";
        if (!streams.enabled) {
          helpers.error(res, 404, "Live Streams is off (Server Settings)");
          return true;
        }
        if (!streams.has(name)) {
          helpers.error(res, 404, `No stream named ${name}`);
          return true;
        }
        serveRead(streams, name, res);
        return true;
      }
      const watchers = method === "GET" ? WATCHERS_PATH.exec(path) : null;
      if (watchers) {
        if (!owner) return false;
        const name = watchers[1] ?? "";
        if (!streams.enabled) {
          helpers.error(res, 404, "Live Streams is off (Server Settings)");
          return true;
        }
        if (!streams.has(name)) {
          helpers.error(res, 404, `No stream named ${name}`);
          return true;
        }
        serveWatchers(streams, name, res);
        return true;
      }
      if (path === LIVE_STREAMS_PATH && method === "GET") {
        if (!owner && !streams.enabled) return false;
        helpers.json(res, streams.list(owner));
        return true;
      }
      const pause = method === "POST" ? PAUSE_PATH.exec(path) : null;
      if (pause) {
        if (!owner && !streams.enabled) return false;
        const name = pause[1] ?? "";
        const answer = streams.setPaused(name, pause[2] === "pause", owner);
        if (!answer) {
          helpers.error(res, 404, `No stream named ${name}`);
          return true;
        }
        helpers.json(res, answer);
        return true;
      }
      if (!owner) {
        helpers.error(res, 403, "Only the server's owner adds and removes live streams");
        return true;
      }
      const row = method === "POST" ? ROW_PATH.exec(path) : null;
      if (row) {
        const name = decodeURIComponent(row[1] ?? "");
        const body = await helpers.parseBody<unknown>(req, { maxBytes: 1024 });
        const sessionId =
          isRecord(body) && typeof body.sessionId === "string" ? body.sessionId : "";
        const label = isRecord(body) && typeof body.label === "string" ? body.label.trim() : "";
        if (!sessionId) {
          helpers.error(res, 400, "sessionId is required");
          return true;
        }
        const rows = await ctx.sessions.durableAccess.durableToolRows(sessionId);
        if (row[2] === "hide") {
          helpers.json(res, { stream: name, sessionId, hidden: rows.hideLiveStream(name) });
          return true;
        }
        if (!streams.has(name)) {
          helpers.error(res, 404, `No stream named ${name}`);
          return true;
        }
        const toolCallId = rows.showLiveStream({ name, ...(label ? { label } : {}) });
        if (!toolCallId) {
          helpers.error(res, 409, `Session ${sessionId} runs no tool call`);
          return true;
        }
        streams.claim(name, callerOrigin(body));
        helpers.json(res, { stream: name, sessionId, toolCallId });
        return true;
      }
      if (path === LIVE_STREAMS_PATH && method === "POST") {
        const body = await helpers.parseBody<unknown>(req, { maxBytes: 1024 });
        const name = isRecord(body) && typeof body.name === "string" ? body.name : "";
        helpers.json(res, await streams.create(name, callerOrigin(body)), 201);
        return true;
      }
      if (method === "DELETE") {
        const name = decodeURIComponent(path.slice(LIVE_STREAMS_PATH.length + 1));
        if (!(await streams.remove(name))) {
          helpers.error(res, 404, `No stream named ${name}`);
          return true;
        }
        helpers.json(res, { removed: name });
        return true;
      }
      return false;
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return true;
      throw error;
    }
  };
}
