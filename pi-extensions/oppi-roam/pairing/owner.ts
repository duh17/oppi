// Whose Pi it is. Roam lets an owner make others owners, but every phone paired here signs in as one person: the machine's
// owner, whom Roam's own owner link signs in too. So only they may pair one, not everybody with the owner flag.

import { type AdmitSelf, allow, deny, type FacetHost, PersonId, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { People } from "@earendil-works/pi-roam/v1/server";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";

/** Read once: Roam names one person at its first start and never another. */
export const MachineOwner = oppiMobile.local("machine-owner", { version: 1, params: {}, members: { person: PersonId } });

export function serveMachineOwner(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(MachineOwner, (_params, self) => {
    const people = self.get(People, {});
    return { person: self.follow(async (_observer, ctx) => ({ value: (await people.owner({}, ctx)).person, detach: () => {} })) };
  });
}

/** The admission of what only the machine's owner may hold. */
export function admitMachineOwner(_params: unknown, principal: PiRoamPrincipal, self: AdmitSelf) {
  const { person: owner } = self.get(MachineOwner, {});
  return self.derive([owner], ([person]) =>
    principal.kind === "person" && principal.person === person ? allow({}) : deny("oppi.mobile: the machine's owner only", messages.message("machineOwnerOnly")),
  );
}
