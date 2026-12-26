// The plugin in a session's worker.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { questionsWorker } from "./ask/worker.ts";
import { noticesWorker } from "./inbox/notice-worker.ts";
import { setupHelpWorker } from "./pairing/help-worker.ts";
import { mcpAppsWorker } from "./mcp-apps/worker.ts";
import { phoneToolWorker } from "./phone/tool-worker.ts";
import { commentsWorker, phoneWorker } from "./phone/worker.ts";
import { writingWorker } from "./phone/writing-worker.ts";

export default defineFacet((host, self) => {
  phoneWorker(host);
  commentsWorker(self);
  phoneToolWorker(host);
  noticesWorker(host);
  questionsWorker(host);
  setupHelpWorker(host);
  writingWorker(host, self);
  mcpAppsWorker(host, self);
});
