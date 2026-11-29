// The Server Metrics screen's one page: the live document over this plugin's `metrics/*` sources
// (`document.ts`), or the sampling switch while sampling is off. Pure: tests read it directly.
import type { ScreenPage, ScreenSection, ScreenSidebarEntry } from "../../src/types/screens.js";
import { SERVER_METRICS_DOCUMENT } from "./document.js";

export const SERVER_METRICS_SCREEN_ID = "oppi.server-metrics";

/**
 * The entry the server serves but does not list: the app opens Server Metrics from its server
 * menu, never from the sidebar (`SidebarContribution.listed`).
 */
export const SERVER_METRICS_ENTRY: ScreenSidebarEntry = {
  id: SERVER_METRICS_SCREEN_ID,
  title: "Server Metrics",
  icon: "chart.bar",
  order: 90,
  scopes: ["server"],
};

/** The page the app opens: every entry's root page is `list`. */
export const SERVER_METRICS_PAGE = "list";

const TITLE = "Server Metrics";

/** A document cannot act, so the page leads with the switch while sampling is off. */
const SAMPLING_OFF: ScreenSection = {
  id: "off",
  header: "Sampling Is Off",
  rows: [
    {
      kind: "text",
      id: "explain",
      text: "Turn on to sample this server's CPU, memory, disk, and GPU every 30 seconds. Samples stay on the server.",
    },
    {
      kind: "toggle",
      id: "sampling",
      label: "Sample This Server",
      value: false,
      action: "sampling",
    },
  ],
};

const footer = (intervalMs: number): string =>
  `Sampled every ${Math.round(intervalMs / 1000)}s and kept 30 days on the server. Turn sampling off in Server Settings.`;

/**
 * Server Metrics as a live document (`document.ts`): one static `markdown` row whose blocks
 * read the `metrics/*` sources, with its range and period as the document's own controls. The
 * page never changes while sampling is on: the app asks the sources again as their answers age.
 */
export function metricsPage(read: {
  readonly enabled: boolean;
  readonly intervalMs: number;
}): ScreenPage {
  if (!read.enabled) return { title: TITLE, sections: [SAMPLING_OFF] };
  return {
    title: TITLE,
    sections: [
      {
        id: "document",
        rows: [
          {
            kind: "markdown",
            id: "document",
            markdown: SERVER_METRICS_DOCUMENT,
            // The server's own page: its sources read as it opens.
            loadsLiveData: true,
          },
        ],
        footer: footer(read.intervalMs),
      },
    ],
  };
}
