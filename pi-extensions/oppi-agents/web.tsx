// The plugin on the page: the agents, one of them, and the way there from the start screen. Roam lists the page in its
// sidebar by itself, as any thing in Global.

import { agentTool, defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { SmartToyIcon, thingPage } from "@earendil-works/pi-roam/v1/web";
import { composerPart, entryRenderer, toolCard } from "@earendil-works/pi-roam/v1/web/transcript";
import { AGENTS_READ, AgentsPage } from "./agents-view.tsx";
import { AgentsKind, AgentsView, ReportEntry } from "./contract.ts";
import { messages } from "./messages.ts";
import { PLACE } from "./place.ts";
import { agentsPlugin } from "./plugin.ts";
import { ReportBody } from "./report-entry.tsx";
import { sessionFaces } from "./session-faces.tsx";
import { START_CARD } from "./start-card.tsx";
import { StartLink } from "./start-link.tsx";

export default defineFacet((host, self) => {
  thingPage(self, AgentsKind, {
    title: messages.message("agents"),
    icon: SmartToyIcon,
    views: [{ id: AgentsView, title: messages.message("agents"), area: "main", component: AgentsPage, read: AGENTS_READ, route: PLACE }],
  });
  composerPart(self, { slot: "below", part: agentsPlugin.id("start"), component: StartLink });
  sessionFaces(host);
  entryRenderer(self, ReportEntry, ReportBody);
  toolCard(self, agentTool(AgentsKind.name, "start"), START_CARD);
  self.contribute(Translations, messages.translations);
});
