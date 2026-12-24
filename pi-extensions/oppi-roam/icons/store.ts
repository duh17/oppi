// The icons people chose, by the project's id, in Roam's own database. Checks no caller.

import { eq, type FacetHost, json, method, nul, obj, arr, type PiRoamPrincipal, query, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import { Icon, PictureId } from "./contract.ts";

const Icons = oppiMobile.table("project-icons", {
  version: 1,
  columns: { project: WorkspaceId, icon: json(Icon, { version: 1 }) },
  key: ["project"],
});
/** Apart from the icons, which are read whole. `png`: base64. */
const Pictures = oppiMobile.table("project-pictures", {
  version: 1,
  columns: { project: WorkspaceId, picture: str(), png: str() },
  key: ["project"],
});
/** More projects than a Pi has. */
const ALL = 10_000;

const Chosen = obj({ project: WorkspaceId, icon: Icon });

export const IconStore = oppiMobile.local("icon-store", {
  version: 1,
  params: {},
  members: {
    chosen: arr(Chosen),
    /** `png`: a picture's, "" for another icon. */
    put: method(obj({ project: WorkspaceId, icon: Icon, png: str() })),
    drop: method(obj({ project: WorkspaceId })),
    png: method(obj({ project: WorkspaceId, picture: PictureId }), union([str(), nul()])),
  },
});

export function serveIconStore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(IconStore, (_params, self) => {
    const icons = self.table(Icons);
    const pictures = self.table(Pictures);
    return {
      chosen: self.derive([self.query(icons, query(Icons), ALL)], ([rows]) => rows.map(({ project, icon }) => ({ project, icon }))),
      put: ({ project, icon, png }, ctx) =>
        self.tx(async (tx) => {
          tx.put(icons, { project, icon });
          tx.deleteWhere(pictures, (row) => eq(row.project, project));
          if (icon.kind === "image") tx.put(pictures, { project, picture: icon.assetId, png });
          return null;
        }, ctx),
      drop: ({ project }, ctx) =>
        self.tx(async (tx) => {
          tx.deleteWhere(icons, (row) => eq(row.project, project));
          tx.deleteWhere(pictures, (row) => eq(row.project, project));
          return null;
        }, ctx),
      png: ({ project, picture }, ctx) =>
        self.tx(async (tx) => {
          const row = await tx.get(pictures, { project });
          return row?.picture === picture ? row.png : null;
        }, ctx),
    };
  });
}
