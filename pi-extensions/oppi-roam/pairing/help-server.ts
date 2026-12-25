// The agents' part of setting up Oppi on Roam's server. It looks and says; it makes, saves and answers nothing. Only for
// what the machine's owner asked for: the state names this Pi's address, and the card is theirs.

import { allow, constant, type Ctx, deny, type FacetHost, forbidden, type PersonId, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { PairedPhones } from "../phone/phones.ts";
import type { Senders } from "../phone/tool-kind.ts";
import { partiesIn } from "../phone/tool-who.ts";
import { connectionOf, nextOf, stepsOf } from "./connection.ts";
import { addressNow, coreOf, PairingCore } from "./core.ts";
import { SetupHelp } from "./help-contract.ts";
import { MachineOwner } from "./owner.ts";
import { Settings } from "./settings.ts";

/**
 * Whether a person other than `owner` made `session`, as Roam's Share says it. Of one another owner of the Pi made it says
 * only that they are an owner, so a call goes by who wrote as well.
 */
async function madeByAnother(session: string, owner: PersonId, ctx: Ctx): Promise<boolean> {
  return (await partiesIn(session, ctx)).some(({ party, from, by }) => from === null && by.kind === "system" && by.as === "maker" && party.kind === "person" && party.person !== owner);
}

export function setupHelp(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(
    SetupHelp,
    ({ session }, _principal, _admitted, self) => {
      const runtime = self.registry(ServerRuntime);
      const core = self.registry(PairingCore);
      const settings = self.registry(Settings);
      const phones = self.registry(PairedPhones);
      const { person } = self.get(MachineOwner, {});
      const asOwner = <T>(work: (as: Ctx) => Promise<T>, ctx: Ctx) => runtime.value.host.root((as) => work(as as Ctx), ctx, { principal: { kind: "person", person: person.value, name: "" } });
      /** Throws unless the owner wrote what led to a call, and with them nobody but agents of their own sessions. */
      const theirs = async ({ people, sessions }: Senders, ctx: Ctx) => {
        const others = people.length === 0 || people.some((each) => each !== person.value) || (await asOwner(async (as) => (await Promise.all([session, ...sessions].map((each) => madeByAnother(each, person.value, as)))).some(Boolean), ctx));
        if (others) throw forbidden("Only the person this Pi was set up for can do this.");
      };
      return {
        on: self.follow(async (_observer, ctx) => ({ value: !(await asOwner((as) => madeByAnother(session, person.value, as), ctx as Ctx)), detach: () => {} })),
        status: async ({ senders }, ctx) => {
          await theirs(senders, ctx as Ctx);
          const tailscale = await coreOf(core.value).look();
          // The address in use is the owner's own choice, and this try saves nothing. Any other is tried in the card.
          if (settings.value?.address !== undefined) await coreOf(core.value).check({}, {}, ctx);
          const { checked, waiting } = coreOf(core.value);
          const connection = connectionOf(addressNow(settings.value, core.value, runtime.value.listening()?.port), tailscale, checked);
          return {
            steps: stepsOf(connection, phones.value?.length, waiting.length, settings.value?.relay !== undefined),
            next: nextOf(connection, phones.value?.length ?? 0, waiting.length),
          };
        },
        open: async ({ senders }, ctx) => {
          await theirs(senders, ctx as Ctx);
          return { sees: settings.value?.address === undefined ? "what is still missing for the phone's way to this Pi, or the button Use this address when nothing is, and after that the button Show code" : "the button Show code, which only they can press" };
        },
      };
    },
    { admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("oppi.mobile: a session's own agents only")) },
  );
}
