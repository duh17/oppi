import { editor, method, obj, plugin, str, viewer } from "@earendil-works/pi-roam/v1";

export const crates = plugin("acme.crates");
export const messages = crates.messages({ en: { read: "Read", crate: "Crate", weigh: "Weigh" } });

/** `links`: addresses the page shows, one to a line. */
export const Crate = crates.thing("crate", {
  version: 1,
  make: { atLeast: editor },
  state: { links: str() },
  methods: { setLinks: method(obj({ links: str() })) },
  ticks: { read: { label: messages.message("read"), gives: ["links", "setLinks"], atLeast: viewer } },
});
export const CrateLinks = crates.thingValue(Crate, "links", { version: 1, schema: str(), empty: "" });
export const CrateView = crates.view("crate");
