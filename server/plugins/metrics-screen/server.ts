import {
  defineExtension,
  definePlugin,
  defineView,
  oppiHost,
  serverMenu,
  ViewError,
  type OppiServerMetricsHost,
} from "oppi/v1";
import { metricsPage, SERVER_METRICS_PAGE, SERVER_METRICS_SCREEN_ID } from "./pages.js";
import { metricsNow, metricsSeries } from "./sources.js";

/**
 * Server Metrics as a view in the server menu: a live document (`document.ts`) over this plugin's
 * `metrics/*` sources (`sources.ts`), drawn by the app's generic list screen.
 *
 * The page reads no samples: the app asks the sources itself, with the range and period the
 * person picks on their own device. The page only follows the sampling switch, which it offers
 * while sampling is off.
 */

function sampler(): OppiServerMetricsHost {
  const host = oppiHost().serverMetrics();
  if (!host) throw new Error("Server metrics are unavailable on this server.");
  return host;
}

/** The sources' switch: `oppi extensions disable server-telemetry` hides them from documents. */
const SERVER_TELEMETRY_EXTENSION = "server-telemetry";

export const serverMetrics = defineView({
  id: SERVER_METRICS_SCREEN_ID,
  title: "Server Metrics",
  icon: "gauge.with.dots.needle.50percent",
  // Sampling is opt-in, so the menu lists the page only while it is on: Server Settings is the
  // on-ramp, and its switch tells apps to read the menu again.
  placement: serverMenu({
    order: 90,
    listedWhen: () => oppiHost().serverMetrics()?.isEnabled() === true,
  }),
  load: ({ page }) =>
    page === SERVER_METRICS_PAGE
      ? { enabled: sampler().isEnabled(), intervalMs: sampler().intervalMs }
      : undefined,
  page: (read) => metricsPage(read),
  actions: {
    sampling: {
      title: "Sample This Server",
      run: ({ row, values }) => {
        const value = row === undefined ? undefined : values[row];
        if (typeof value !== "boolean") throw new ViewError("This page has no switch.");
        sampler().setEnabled(value);
      },
    },
  },
  // Server Settings and `oppi config` turn sampling on and off too: follow the switch.
  watch: (_at, changed) => {
    let enabled = sampler().isEnabled();
    const timer = setInterval(() => {
      if (sampler().isEnabled() === enabled) return;
      enabled = !enabled;
      changed();
    }, sampler().intervalMs);
    return () => clearInterval(timer);
  },
});

export default definePlugin({
  // It offers a session nothing (no tool, no prompt text), so it is safe in either runtime.
  extension: defineExtension({ name: SERVER_TELEMETRY_EXTENSION, runtimes: ["host", "sandbox"] }),
  dataSources: [metricsSeries, metricsNow()],
  views: [serverMetrics],
});
