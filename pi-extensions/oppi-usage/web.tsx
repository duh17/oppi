// The plugin on the page: the sidebar's row and the page it opens.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { appView, MonitoringIcon } from "@earendil-works/pi-roam/v1/web";
import { CodingRailSections } from "@earendil-works/pi-roam/v1/web/coding";
import { UsageApp } from "./contract.ts";
import { messages } from "./messages.ts";
import { usagePlugin } from "./plugin.ts";
import { UsageRow } from "./rail-row.tsx";
import { UsageView } from "./usage-view.tsx";

export default defineFacet((_host, self) => {
  // Listed among the apps: without a row in the sidebar it is the way to why nothing shows.
  appView(self, { id: UsageApp, title: messages.message("usage"), icon: MonitoringIcon, component: UsageView });
  // Right below Search, whose order is 2.
  self.contribute(CodingRailSections, [{ slot: "header", part: usagePlugin.id("row"), order: 3, component: UsageRow }]);
  self.contribute(Translations, messages.translations);
});
