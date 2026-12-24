// What the owner calls each phone, and which phones Roam's Inbox has told of, by the device's id, in Roam's own database.
// Checks no caller.

import { arr, bool, eq, type FacetHost, method, obj, type PiRoamPrincipal, query, str } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

const Names = oppiMobile.table("device-names", { version: 1, columns: { device: str(), name: str() }, key: ["device"] });
/** `request`: its notice. `over`: seen, or the phone is gone. */
const Notices = oppiMobile.table("device-notices", { version: 1, columns: { device: str(), request: str(), over: bool() }, key: ["device"] });
/** More devices than a Pi has paired. */
const ALL = 10_000;

export const Notice = obj({ device: str(), request: str(), over: bool() });

export const DeviceStore = oppiMobile.local("device-store", {
  version: 1,
  params: {},
  members: {
    names: arr(obj({ device: str(), name: str() })),
    notices: arr(Notice),
    /** `name` "": none. */
    rename: method(obj({ device: str(), name: str() })),
    note: method(Notice),
  },
});

export function serveDeviceStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(DeviceStore, (_params, self) => {
    const names = self.table(Names);
    const notices = self.table(Notices);
    return {
      names: self.derive([self.query(names, query(Names), ALL)], ([rows]) => rows.map(({ device, name }) => ({ device, name }))),
      notices: self.derive([self.query(notices, query(Notices), ALL)], ([rows]) => rows.map(({ device, request, over }) => ({ device, request, over }))),
      rename: ({ device, name }, ctx) =>
        self.tx(async (tx) => {
          if (name === "") tx.deleteWhere(names, (row) => eq(row.device, device));
          else tx.put(names, { device, name });
          return null;
        }, ctx),
      note: (notice, ctx) =>
        self.tx(async (tx) => {
          tx.put(notices, notice);
          return null;
        }, ctx),
    };
  });
}
