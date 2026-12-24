// The plugin on Roam's server: its parts, each in a folder of its own behind one function.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { ConfigFiles, serveRequestTypes } from "@earendil-works/pi-roam/v1/server";
import { Ask } from "./ask/contract.ts";
import { questions } from "./ask/server.ts";
import { icons } from "./icons/server.ts";
import { SessionFailed } from "./inbox/failed-request.ts";
import { inbox } from "./inbox/server.ts";
import { FileReadLimiter } from "./phone/browse.ts";
import { PairDevice } from "./phone/pair-request.ts";
import { AddressFile, phone } from "./phone/server.ts";
import { phoneTool } from "./phone/tool-server.ts";

export default defineFacet((host, self) => {
  // A file must be declared before anything reads it.
  self.contribute(ConfigFiles, [AddressFile]);
  serveRequestTypes(self, [PairDevice, Ask, SessionFailed]);
  const fileReads = new FileReadLimiter();
  phone(host, self, fileReads);
  inbox(host);
  phoneTool(host);
  questions(host, fileReads);
  icons(host);
});
