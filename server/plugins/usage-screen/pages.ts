// The Usage view's one page: the live document over this plugin's `usage/*` sources
// (`document.ts`). Pure: tests read it directly.
import type { ScreenPage } from "oppi/v1";
import { USAGE_DOCUMENT } from "./document.js";

export const USAGE_SCREEN_ID = "oppi.usage";

/** The page the app opens: every view's first page is `list`. */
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
