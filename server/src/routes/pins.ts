import { isRecord } from "../shared/json-shape.js";
import { isRevision } from "../settings/revision.js";
import { validateSetting } from "../settings/registry.js";
import { PinsError } from "../storage/pins-store.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/**
 * `GET /pins`, `POST /pins`, `PUT /pins`: the server's pins (`PinsService`, which says what each
 * checks and when it changes). Changes send `pins_changed`.
 */
export function createPinRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, req, res }) => {
    if (path !== "/pins" || !ctx.pins) return false;
    const pins = ctx.pins;
    try {
      if (method === "GET") {
        helpers.json(res, await pins.list());
      } else if (method === "POST") {
        helpers.json(
          res,
          await pins.add(await helpers.parseBody<unknown>(req, { maxBytes: 4096 })),
        );
      } else if (method === "PUT") {
        const body = await helpers.parseBody<unknown>(req, { maxBytes: 16_384 });
        if (
          !isRecord(body) ||
          Object.keys(body).length !== 2 ||
          !isRevision(body.baseRevision) ||
          !("pins" in body)
        ) {
          throw new PinsError(400, "Expected baseRevision and pins");
        }
        const result = await pins.put(body.baseRevision, validateSetting("pins", body.pins));
        if ("conflict" in result) {
          helpers.json(
            res,
            { error: "Pins changed", code: "revision_conflict", current: result.conflict },
            409,
          );
          return true;
        }
        helpers.json(res, result);
      } else {
        return false;
      }
    } catch (error) {
      if (!answerStatusError(helpers, res, error)) {
        helpers.error(res, 400, error instanceof Error ? error.message : "Invalid pins request");
      }
    }
    return true;
  };
}
