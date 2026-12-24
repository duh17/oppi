// Without this part a session's worker has none of its models. No request of a test gets as far as its code.
import { defineFacet } from "@earendil-works/pi-roam/v1";
import { thingHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { ModelProviderCode } from "@earendil-works/pi-roam/v1/worker/providers";
import { Hive } from "./kind.ts";

export default defineFacet((_host, self) => {
  thingHarness(self, Hive);
  self.contribute(ModelProviderCode, [{ kind: Hive.name, load: async () => Promise.reject(new Error("made up")) }]);
});
