// The plugin on Roam's server: its parts, each in a folder of its own behind one function.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { ConfigFiles } from "@earendil-works/pi-roam/v1/server";
import { inbox } from "./inbox/server.ts";
import { AddressFile, phone } from "./phone/server.ts";

export default defineFacet((host, self) => {
  // A file must be declared before anything reads it.
  self.contribute(ConfigFiles, [AddressFile]);
  phone(host, self);
  inbox(host);
});
