// The things each person pinned, in Roam's own database. Roam's marks can't hold them: a mark goes with its row, so the pin
// of a removed or archived thing would vanish without a word, and Roam lists things by a mark to an owner alone. Checks no
// caller.

import { arr, bool, EpochMs, eq, type FacetHost, method, num, obj, PersonId, type PiRoamPrincipal, query, ThingId } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

/** `place`: where the person dragged it to among all their pins, from 1; 0: nowhere yet. */
const columns = { person: PersonId, thing: ThingId, place: num(), pinnedAt: EpochMs };
const Things = oppiMobile.table("pinned-things", { version: 1, columns, key: ["person", "thing"] });
/** Of one person: Roam names no more at once, and the app calls it the most pins there are. */
export const THINGS_MAX = 50;
/** More pinned things than a Pi has. */
const ALL = 10_000;

export const PinStore = oppiMobile.local("pin-store", {
  version: 1,
  params: {},
  members: {
    pins: arr(obj(columns)),
    /** Pins it last; one pinned already stays where it is. False: they have too many. */
    add: method(obj({ person: PersonId, thing: ThingId }), bool()),
    arrange: method(obj({ person: PersonId, gone: arr(ThingId), places: arr(obj({ thing: ThingId, place: num() })) })),
  },
});

export function servePinStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(PinStore, (_params, self) => {
    const things = self.table(Things);
    return {
      pins: self.derive([self.query(things, query(Things), ALL)], ([rows]) => rows.map(({ person, thing, place, pinnedAt }) => ({ person, thing, place, pinnedAt }))),
      add: ({ person, thing }, ctx) =>
        self.tx(async (tx) => {
          if (await tx.get(things, { person, thing })) return true;
          let count = 0;
          // Two pinned in the same millisecond have an order too.
          let pinnedAt = Date.now();
          for await (const row of tx.rows(things, query(Things).where((each) => eq(each.person, person)))) {
            count += 1;
            pinnedAt = Math.max(pinnedAt, row.pinnedAt + 1);
          }
          if (count >= THINGS_MAX) return false;
          tx.put(things, { person, thing, place: 0, pinnedAt: pinnedAt as EpochMs });
          return true;
        }, ctx),
      arrange: ({ person, gone, places }, ctx) =>
        self.tx(async (tx) => {
          for (const thing of gone) tx.delete(things, { person, thing });
          for (const { thing, place } of places) {
            const row = await tx.get(things, { person, thing });
            if (row) tx.put(things, { person, thing, place, pinnedAt: row.pinnedAt });
          }
          return null;
        }, ctx),
    };
  });
}
