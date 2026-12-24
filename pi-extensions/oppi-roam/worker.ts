// The plugin in a session's worker.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { questionsWorker } from "./ask/worker.ts";
import { phoneWorker } from "./phone/worker.ts";

export default defineFacet((host) => {
  phoneWorker(host);
  questionsWorker(host);
});
