import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { KeyIcon, thingPage } from "@earendil-works/pi-roam/v1/web";
import { BareProvider, label, MadeUpProvider } from "./contract.ts";

export default defineFacet((_host, self) => {
  thingPage(self, MadeUpProvider, { title: label.message("provider"), icon: KeyIcon, configuration: true, views: [] });
  self.contribute(Translations, label.translations);
  thingPage(self, BareProvider, { title: label.message("provider"), icon: KeyIcon, views: [] });
});
