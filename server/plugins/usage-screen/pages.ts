// The Usage screen's one page: the live document over this plugin's `usage/*` sources
// (`document.ts`). Pure: tests read it directly.
import type { ScreenPage, ScreenSidebarEntry } from "oppi/v1";
import { USAGE_DOCUMENT } from "./document.js";

export const USAGE_SCREEN_ID = "oppi.usage";

/**
 * The entry the server serves but does not list: the app opens Usage from its server menu, never
 * from the sidebar (`SidebarContribution.listed`).
 */
export const USAGE_ENTRY: ScreenSidebarEntry = {
  id: USAGE_SCREEN_ID,
  title: "Usage",
  icon: "chart.bar",
  order: 80,
  scopes: ["server"],
};

/** The page the app opens: every entry's root page is `list`. */
export const USAGE_PAGE = "list";

/**
 * Usage as a live document (`document.ts`): one static `markdown` row whose blocks read the
 * `usage/*` sources, with its range, metric, model, workspace and day as the document's own
 * controls. The page never changes: the app asks the sources again as their answers age.
 */
export const USAGE_SCREEN_PAGE: ScreenPage = {
  title: "Usage",
  sections: [
    {
      id: "document",
      rows: [
        {
          kind: "markdown",
          id: "document",
          markdown: USAGE_DOCUMENT,
          // The server's own page: its sources read as it opens.
          loadsLiveData: true,
        },
      ],
      footer: "A session counts once, on the day it started, in this device's time zone.",
    },
  ],
};
