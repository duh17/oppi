import { isRecord } from "../json-shape.js";
import { LIVE_STREAMS_PATH } from "../live-streams/live-streams.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/** `/media/v1/streams/{name}/pause` and `/resume`: the name, and which. */
const PAUSE_PATH = /^\/media\/v1\/streams\/([^/]+)\/(pause|resume)$/;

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
 */
export function createLiveStreamRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, req, res, principal }) => {
    if (path !== LIVE_STREAMS_PATH && !path.startsWith(`${LIVE_STREAMS_PATH}/`)) return false;
    const streams = ctx.liveStreams;
    if (!streams) return false;
    const owner = principal?.kind === "owner";
    try {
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
      if (path === LIVE_STREAMS_PATH && method === "POST") {
        const body = await helpers.parseBody<unknown>(req, { maxBytes: 1024 });
        const name = isRecord(body) && typeof body.name === "string" ? body.name : "";
        helpers.json(res, await streams.create(name), 201);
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
