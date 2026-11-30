import { defineExtension, definePlugin, defineView, serverMenu } from "oppi/v1";
import { USAGE_PAGE, USAGE_SCREEN_ID, USAGE_SCREEN_PAGE } from "./pages.js";
import { USAGE_SOURCES } from "./sources.js";

/**
 * Usage as a view in the server menu: a live document (`document.ts`) over this plugin's
 * `usage/*` sources (`sources.ts`), drawn by the app's generic list screen.
 *
 * The page reads no usage and never changes: the app asks the sources itself, with the range,
 * metric, model, workspace and day the person picks on their own device. A pull asks them again on
 * the device.
 */

/** The sources' switch: `oppi extensions disable server-usage` hides them from documents. */
const SERVER_USAGE_EXTENSION = "server-usage";

export const usage = defineView({
  id: USAGE_SCREEN_ID,
  title: "Usage",
  icon: "chart.bar",
  placement: serverMenu({ order: 80 }),
  load: ({ page }) => (page === USAGE_PAGE ? USAGE_SCREEN_PAGE : undefined),
  page: (page) => page,
});

export default definePlugin({
  // It offers a session nothing (no tool, no prompt text), so it is safe in either runtime.
  extension: defineExtension({ name: SERVER_USAGE_EXTENSION, runtimes: ["host", "sandbox"] }),
  dataSources: USAGE_SOURCES,
  views: [usage],
});
