// The plugin on Roam's server: its parts, each in a folder of its own behind one function.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { serveRequestTypes } from "@earendil-works/pi-roam/v1/server";
import { Ask } from "./ask/contract.ts";
import { canvasOffer } from "./canvas/server.ts";
import { chats } from "./chats/server.ts";
import { questions } from "./ask/server.ts";
import { icons } from "./icons/server.ts";
import { SessionFailed } from "./inbox/failed-request.ts";
import { inbox } from "./inbox/server.ts";
import { FileReadLimiter } from "./phone/browse.ts";
import { McpApps } from "./mcp-apps/server.ts";
import { setupHelp } from "./pairing/help-server.ts";
import { DevicePaired } from "./pairing/paired-request.ts";
import { pageLinks } from "./page/server.ts";
import { extras } from "./pairing/extras.ts";
import { pairing } from "./pairing/server.ts";
import { settings } from "./pairing/settings.ts";
import { PairDevice } from "./phone/pair-request.ts";
import { phone } from "./phone/server.ts";
import { phoneTool } from "./phone/tool-server.ts";
import { writing } from "./phone/writing.ts";

export default defineFacet((host, self) => {
  serveRequestTypes(self, [PairDevice, DevicePaired, Ask, SessionFailed]);
  settings(host);
  extras(host);
  const fileReads = new FileReadLimiter();
  const apps = new McpApps();
  apps.serve(host);
  apps.offer(host);
  phone(host, self, fileReads, apps);
  inbox(host);
  phoneTool(host);
  writing(host);
  chats(host);
  questions(host, fileReads);
  icons(host);
  pairing(host);
  setupHelp(host);
  pageLinks(host, self);
  canvasOffer(self);
});
