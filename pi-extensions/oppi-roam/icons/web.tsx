// The icons part on Roam's page: the icon in a project's row of the sidebar, and its menu's "Icon…". Everything else of
// the row stays Roam's, and so does all of it while the icons aren't known, are off, or another plugin draws these rows.

import { contribute, type FacetHost, type FacetSelf, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ImageIcon } from "@earendil-works/pi-roam/v1/web";
import { type CodingRailRow, CodingRailRows } from "@earendil-works/pi-roam/v1/web/coding";
import { modalRouteView, openModalRoute } from "@earendil-works/pi-roam/v1/web/kit";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";
import { ProjectIcons } from "./contract.ts";
import { IconPicker, pickerRoute } from "./picker.tsx";
import { ProjectIcon } from "./project-icon.tsx";

const Picker = oppiMobile.modalRoute("icon");

export function iconsPage(host: FacetHost<PiRoamPrincipal>, self: FacetSelf): void {
  modalRouteView(self, { id: Picker, component: IconPicker, route: pickerRoute });

  // It waits for the icons' server half: until that answers, it gives nothing.
  contribute(host, oppiMobile.id("icon-rows"), (own) => {
    const { projects } = own.get(ProjectIcons, {});
    const all = own.registry(CodingRailRows);
    const ours: CodingRailRow = {
      kind: Project.name,
      icon: ProjectIcon,
      actions: [
        {
          id: oppiMobile.id("icon"),
          title: messages.message("iconMenu"),
          // After Rename.
          order: 32,
          icon: ImageIcon,
          appliesTo: (row) => projects.value?.some(({ project, edit }) => edit && project === row.workspace) ?? false,
          run: async (row) => openModalRoute(Picker, pickerRoute.format(row.workspace)),
        },
      ],
    };
    const given = own.writable<readonly CodingRailRow[]>([]);
    own.contribute(CodingRailRows, given);
    /** The registry's value that first had ours. */
    let seen: typeof all.value | undefined;
    const settle = () => {
      const taken = all.value.get(Project.name);
      if (taken === undefined) {
        seen = undefined;
        given.set(projects.value === null ? [] : [ours]);
      } else if (taken !== ours || projects.value === null) given.set([]);
      else if (seen === undefined) seen = all.value;
      // The rows changed beside ours. Roam shows only the first plugin's of a kind, so ours step aside to see whether
      // another's stand behind them, and come back if none do.
      else if (seen !== all.value) given.set([]);
    };
    own.on(all, settle);
    own.on(projects, settle);
  });
}
