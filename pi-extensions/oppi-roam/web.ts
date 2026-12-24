// The plugin on Roam's own page.

import { defineFacet } from "@earendil-works/pi-roam/v1";
import { requestForm } from "@earendil-works/pi-roam/v1/web";
import { PairDevice } from "./phone/pair-request.ts";

export default defineFacet((_host, self) => {
  requestForm(self, PairDevice);
});
