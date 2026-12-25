import { defineFacet } from "@earendil-works/pi-roam/v1";
import { thingServer } from "@earendil-works/pi-roam/v1/server";
import { Crate, CrateLinks } from "./contract.ts";

export default defineFacet((host) => {
  thingServer(host, Crate, {
    values: [CrateLinks],
    implement: ({ thing, self }) => {
      const links = CrateLinks.at(self, thing);
      return { links: () => links.value, setLinks: ({ links: now }, ctx) => links.update(() => now, ctx) };
    },
  });
});
