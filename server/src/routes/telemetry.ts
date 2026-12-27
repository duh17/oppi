import { join } from "node:path";

import { createLogger, type Logger } from "../logger.js";
import { TelemetryEventWriter } from "../shared/telemetry/event-writer.js";
import { TelemetryUploads, type UploadAnswer } from "../shared/telemetry/uploads.js";
import { telemetryUploadsEnabledFromEnv } from "../types.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

const log = createLogger({ base: { component: "telemetry_routes" } });
const writerLog = createLogger({ base: { component: "telemetry_event_writer" } });

export function createTelemetryRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
  logger: Logger = log,
): RouteDispatcher {
  let made: TelemetryUploads | undefined;
  const uploads = (): TelemetryUploads =>
    (made ??= new TelemetryUploads(
      new TelemetryEventWriter(join(ctx.storage.getDataDir(), "diagnostics", "telemetry"), {
        log: writerLog,
      }),
      { log: logger },
    ));

  const answers: Readonly<Record<string, (body: unknown) => UploadAnswer>> = {
    "/telemetry/metrickit": (body) => uploads().metricKit(body),
    "/telemetry/events": (body) => uploads().events(body),
    "/telemetry/client-logs": (body) => uploads().clientLogs(body),
  };

  return async ({ method, path, req, res }) => {
    const answer = method === "POST" && Object.hasOwn(answers, path) ? answers[path] : undefined;
    if (!answer) return false;

    if (!telemetryUploadsEnabledFromEnv()) {
      helpers.error(res, 403, "telemetry uploads disabled by OPPI_TELEMETRY_MODE");
      return true;
    }
    const { status, body } = answer(await helpers.parseBody<unknown>(req));
    if (status === 200) helpers.json(res, body);
    else helpers.error(res, status, (body as { error: string }).error);
    return true;
  };
}
