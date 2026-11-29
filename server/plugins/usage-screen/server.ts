import {
  defineExtension,
  defineFacet,
  defineScreen,
  Extensions,
  Sidebar,
  DataSources,
  SCREEN_REFRESH_ACTION,
  type ScreenActArgs,
  type ScreenActResult,
} from "oppi/v1";
import { USAGE_ENTRY, USAGE_PAGE, USAGE_SCREEN_ID, USAGE_SCREEN_PAGE } from "./pages.js";
import { USAGE_SOURCES } from "./sources.js";

/**
 * Usage as a plugin screen: a live document (`document.ts`) over this plugin's `usage/*` sources
 * (`sources.ts`), drawn by the app's generic list screen. The entry is not listed in the sidebar;
 * the app opens it from its server menu.
 *
 * The page reads no usage and never changes: the app asks the sources itself, with the range,
 * metric, model, workspace and day the person picks on their own device.
 */
const Screen = defineScreen(USAGE_SCREEN_ID);

/** The sources' switch: `oppi extensions disable server-usage` hides them from documents. */
const SERVER_USAGE_EXTENSION = "server-usage";

export default defineFacet((host, self) => {
  self.contribute(Sidebar, { ...USAGE_ENTRY, listed: false, screen: Screen });
  // It offers a session nothing (no tool, no prompt text), so it is safe in either runtime.
  self.contribute(
    Extensions,
    defineExtension({ name: SERVER_USAGE_EXTENSION, runtimes: ["host", "sandbox"] }),
  );
  self.contribute(DataSources, USAGE_SOURCES);

  host.serve(Screen.contract, ({ page }, self) => {
    const doc = self.state(Screen.document);
    self.onLive((context) =>
      doc.change((draft) => {
        for (const key of Object.keys(draft)) delete (draft as Record<string, unknown>)[key];
        Object.assign(draft, page === USAGE_PAGE ? USAGE_SCREEN_PAGE : { gone: true });
      }, context),
    );
    // A pull asks the document's sources again on the device; the page itself has nothing to read.
    const act = async (args: ScreenActArgs): Promise<ScreenActResult> =>
      args.action === SCREEN_REFRESH_ACTION
        ? { ok: true }
        : { ok: false, message: `Unknown action ${args.action}` };
    return { page: doc, act };
  });
});
