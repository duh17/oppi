import { defineFacet, until } from "@earendil-works/pi-roam/v1";
import { conversationId } from "@earendil-works/pi-roam/v1/harness";
import { admitBySessionAccess } from "@earendil-works/pi-roam/v1/worker";
import { SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { Scribe } from "./contract.ts";

export default defineFacet((host) => {
  host.serve(
    Scribe,
    (_params, _principal, _admitted, self) => {
      const harness = self.registry(SessionHarness);
      return {
        write: async ({ conversation, entries }, ctx) => {
          const open = (await until(harness, (found) => found !== undefined, ctx))!;
          await open.durable.commit(async (tx) => {
            for (const entry of entries) await tx.appendEntry(conversationId(conversation), entry as never);
          }, ctx);
          return null;
        },
      };
    },
    { admit: admitBySessionAccess(Scribe) },
  );
});
