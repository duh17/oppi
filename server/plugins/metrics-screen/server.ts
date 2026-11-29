import { createHash, randomUUID } from "node:crypto";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { arch, platform } from "node:os";
import { join } from "node:path";
import {
  defineExtension,
  defineFacet,
  defineScreen,
  Extensions,
  oppiHost,
  Sidebar,
  DataSources,
  SCREEN_REFRESH_ACTION,
  sleep,
  type Context,
  type OppiServerMetricsHost,
  type ScreenActArgs,
  type ScreenActResult,
  type ServerMetricsRange,
} from "oppi/v1";
import type { ScreenPage } from "../../src/types/screens.js";
import {
  csvFileName,
  DEFAULT_RANGE,
  DOCUMENT_PAGE,
  LIVE_RANGES,
  metricsCsv,
  metricsDocumentPage,
  metricsPage,
  RANGES,
  SERVER_METRICS_ENTRY,
  SERVER_METRICS_SCREEN_ID,
  type MetricsRead,
} from "./pages.js";
import { metricsNow, metricsSeries } from "./sources.js";

/**
 * Server Metrics as a plugin screen: the server's resource sampler drawn as charts by the app's
 * generic list screen. The entry is not listed in the sidebar; the app opens it from its server
 * menu. Each read writes the range's history as a CSV into the sampler's screen folder (atomic
 * rename) and names it in the page's `markdown` row, with a `rev` that changes with its bytes, so
 * the app reads the file again only when it changed. While watched, the 1h and 24h ranges read
 * again every sampler interval, as the sampler writes; the longer ranges read a month of daily
 * files, so they read again on a pull.
 *
 * The range is the page object's own: devices watching the page together share it.
 *
 * The same samples are also live-document sources (`sources.ts`), and the `document` page draws
 * Server Metrics from them as one static document (`document.ts`), pushed from the charts
 * page's bar so the two can be compared. That page only follows the sampling switch: the app
 * asks the sources itself, with the range and period the person picks on their own device.
 */
const Screen = defineScreen(SERVER_METRICS_SCREEN_ID);

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function sampler(): OppiServerMetricsHost {
  const host = oppiHost().serverMetrics();
  if (!host) throw new Error("Server metrics are unavailable on this server.");
  return host;
}

/**
 * Writes `text` to `folder/name` whole: a reader sees the old file or the new, never half. Each
 * write has its own temporary file, since reads of one range overlap (a pull during the live
 * read, two devices) and a shared one is renamed away under the other write.
 */
async function writeAtomically(folder: string, name: string, text: string): Promise<void> {
  await mkdir(folder, { recursive: true });
  const temporary = join(folder, `.${name}.${randomUUID()}.tmp`);
  try {
    await writeFile(temporary, text, "utf8");
    await rename(temporary, join(folder, name));
  } catch (error) {
    await rm(temporary, { force: true });
    throw error;
  }
}

/** The sources' switch: `oppi extensions disable server-telemetry` hides them from documents. */
const SERVER_TELEMETRY_EXTENSION = "server-telemetry";

export default defineFacet((host, self) => {
  self.contribute(Sidebar, { ...SERVER_METRICS_ENTRY, listed: false, screen: Screen });
  // It offers a session nothing (no tool, no prompt text), so it is safe in either runtime.
  self.contribute(
    Extensions,
    defineExtension({ name: SERVER_TELEMETRY_EXTENSION, runtimes: ["host", "sandbox"] }),
  );
  self.contribute(DataSources, [metricsSeries, metricsNow]);

  host.serve(Screen.contract, ({ page }, self) => {
    const doc = self.state(Screen.document);
    let range: ServerMetricsRange = DEFAULT_RANGE;

    const put = (value: ScreenPage | { gone: true }, context: Context): Promise<void> =>
      doc.change((draft) => {
        for (const key of Object.keys(draft)) delete (draft as Record<string, unknown>)[key];
        Object.assign(draft, value);
      }, context);

    const read = async (context: Context): Promise<void> => {
      const metrics = sampler();
      if (page === DOCUMENT_PAGE)
        return put(
          metricsDocumentPage({ enabled: metrics.isEnabled(), intervalMs: metrics.intervalMs }),
          context,
        );
      if (page !== "list") return put({ gone: true }, context);
      const base = {
        range,
        enabled: metrics.isEnabled(),
        intervalMs: metrics.intervalMs,
        serverStartedAt: metrics.serverStartedAt,
        now: Date.now(),
        platform: platform(),
        arch: arch(),
        latest: metrics.latestSample(),
      } satisfies MetricsRead;
      if (!base.enabled) return put(metricsPage(base), context);
      let shown: MetricsRead;
      try {
        const history = await metrics.history(range);
        const csv = metricsCsv(history);
        await writeAtomically(metrics.folder, csvFileName(range), csv);
        const rev = createHash("sha256").update(csv).digest("hex").slice(0, 16);
        shown = { ...base, history, folder: metrics.folder, rev };
      } catch (error) {
        shown = { ...base, error: message(error) };
      }
      // A range chosen while this read ran draws on its own read.
      if (shown.range === range) await put(metricsPage(shown), context);
    };

    self.onLive(async (context) => {
      await read(context);
      while (!context.abortSignal?.aborted) {
        await sleep(sampler().intervalMs, context);
        // The document page reads no samples: it only follows the sampling switch.
        if (page === DOCUMENT_PAGE || LIVE_RANGES.has(range) || !sampler().isEnabled())
          await read(context);
      }
    });

    const act = async (args: ScreenActArgs, context: Context): Promise<ScreenActResult> => {
      try {
        const value = args.values?.find((item) => item.field === args.row)?.value;
        switch (args.action) {
          case SCREEN_REFRESH_ACTION:
            await read(context);
            return { ok: true };
          case "range": {
            const chosen = RANGES.find((option) => option.value === value);
            if (!chosen) return { ok: false, message: "Choose 1h, 24h, 7d, or 30d." };
            range = chosen.value;
            await read(context);
            return { ok: true };
          }
          case "sampling":
            if (typeof value !== "boolean")
              return { ok: false, message: "This page has no switch." };
            sampler().setEnabled(value);
            await read(context);
            return { ok: true };
          default:
            return { ok: false, message: `Unknown action ${args.action}` };
        }
      } catch (error) {
        return { ok: false, message: message(error) };
      }
    };

    return { page: doc, act };
  });
});
