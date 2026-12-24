// The plugin on Roam's server: the reporters, the readings, and what a person reads of them.

import { allow, constant, type Ctx, defineFacet, deny, forbidden, type PiRoamPrincipal, type Reference } from "@earendil-works/pi-roam/v1";
import { composeReporters, Reporters } from "./contract.server.ts";
import { PhoneUsage, UsageReader } from "./contract.ts";
import { quotasForPhone } from "./phone.ts";
import { readers } from "./readers.ts";
import { Readings, serveReadings } from "./readings.ts";

const NOT_A_PERSON = deny("usage: only people see their providers' usage");

/** What `principal` themself may see: whose usage it is comes from nowhere else. */
const readingsOf = (readings: Reference<typeof Readings>, principal: PiRoamPrincipal) => (_args: object, ctx: Ctx) => {
  if (principal.kind !== "person") throw forbidden("usage: only people see their providers' usage");
  return readings.read({ person: principal.person }, ctx);
};

export default defineFacet((host, self) => {
  host.serve(Reporters, { compose: composeReporters });
  self.contribute(Reporters, readers);
  serveReadings(host);
  const admission = { admit: (_params: unknown, principal: PiRoamPrincipal) => constant(principal.kind === "person" ? allow({}) : NOT_A_PERSON) };
  host.serve(UsageReader, (_params, principal, _admitted, self) => ({ read: readingsOf(self.get(Readings, {}), principal) }), admission);
  host.serve(
    PhoneUsage,
    (_params, principal, _admitted, self) => {
      const read = readingsOf(self.get(Readings, {}), principal);
      return {
        read: async (args, ctx) => {
          const { providers, fetchedAt } = quotasForPhone(await read(args, ctx), ({ provider }) => provider, Date.now());
          return { providers: providers.map((each) => ({ ...each })), fetchedAt };
        },
      };
    },
    admission,
  );
});
