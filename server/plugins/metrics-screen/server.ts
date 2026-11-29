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
  type ScreenPage,
} from "oppi/v1";
import {
  metricsPage,
  SERVER_METRICS_ENTRY,
  SERVER_METRICS_PAGE,
  SERVER_METRICS_SCREEN_ID,
} from "./pages.js";
import { metricsNow, metricsSeries } from "./sources.js";

/**
 * Server Metrics as a plugin screen: a live document (`document.ts`) over this plugin's
 * `metrics/*` sources (`sources.ts`), drawn by the app's generic list screen. The entry is not
 * listed in the sidebar; the app opens it from its server menu.
 *
 * The page reads no samples: the app asks the sources itself, with the range and period the
 * person picks on their own device. The page only follows the sampling switch, which it offers
 * while sampling is off.
 */
const Screen = defineScreen(SERVER_METRICS_SCREEN_ID);

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function sampler(): OppiServerMetricsHost {
  const host = oppiHost().serverMetrics();
  if (!host) throw new Error("Server metrics are unavailable on this server.");
  return host;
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
  self.contribute(DataSources, [metricsSeries, metricsNow()]);

  host.serve(Screen.contract, ({ page }, self) => {
    const doc = self.state(Screen.document);

    const put = (value: ScreenPage | { gone: true }, context: Context): Promise<void> =>
      doc.change((draft) => {
        for (const key of Object.keys(draft)) delete (draft as Record<string, unknown>)[key];
        Object.assign(draft, value);
      }, context);

    const read = (context: Context): Promise<void> => {
      if (page !== SERVER_METRICS_PAGE) return put({ gone: true }, context);
      const metrics = sampler();
      return put(
        metricsPage({ enabled: metrics.isEnabled(), intervalMs: metrics.intervalMs }),
        context,
      );
    };

    // Server Settings and `oppi config` turn sampling on and off too: follow the switch.
    self.onLive(async (context) => {
      await read(context);
      while (!context.abortSignal?.aborted) {
        await sleep(sampler().intervalMs, context);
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
