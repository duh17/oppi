// The plugin on Roam's server: the reporters, the readings, and what a person reads of them.

import { allow, constant, defineFacet, deny, forbidden } from "@earendil-works/pi-roam/v1";
import { composeReporters, Reporters } from "./contract.server.ts";
import { UsageReader } from "./contract.ts";
import { Readings, serveReadings } from "./readings.ts";

const NOT_A_PERSON = deny("usage: only people see their providers' usage");

export default defineFacet((host) => {
  host.serve(Reporters, { compose: composeReporters });
  serveReadings(host);
  host.serve(
    UsageReader,
    (_params, principal, _admitted, self) => {
      const readings = self.get(Readings, {});
      return {
        read: (_args, ctx) => {
          if (principal.kind !== "person") throw forbidden("usage: only people see their providers' usage");
          return readings.read({ person: principal.person }, ctx);
        },
      };
    },
    { admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : NOT_A_PERSON) },
  );
});
