// Where each schedule lives and its name, as Roam's own tree has them: one in an archived project is in none of its rows.

import { contribute, type FacetHost, PI_WORKSPACE, type PiRoamPrincipal, type RegistryTable, SelectionList, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { serveSelections } from "@earendil-works/pi-roam/v1/server";
import { ScheduleKind } from "./contract.ts";
import { schedulePlugin } from "./plugin.ts";

const EverySchedule = schedulePlugin.selection("every-schedule", { kinds: [ScheduleKind], depth: "everything", sort: [] });

/** By the schedule's id; undefined until all are read. */
export type Places = Readonly<Record<string, { readonly name: string; readonly workspace: WorkspaceId }>> | undefined;
export const Book = schedulePlugin.registry<Places, Places>("book", { version: 1 });

export function serveBook(host: FacetHost<PiRoamPrincipal>): void {
  serveSelections(host, [EverySchedule]);
  host.serve(Book, { compose: (table: RegistryTable<Places>) => table[0]?.value });
  contribute(host, schedulePlugin.id("reading"), (own) => {
    const rows = own.get(SelectionList, { screen: schedulePlugin.id("book"), selection: EverySchedule.name, workspace: PI_WORKSPACE });
    const places = own.writable<Places>(undefined);
    own.contribute(Book, places);
    own.on(rows.list, async ({ value }, ctx) => {
      // Roam gives a page of rows at a time; the book needs them all.
      if (value.moreAfter) await rows.more(ctx);
      else places.set(Object.fromEntries(value.rows.map(({ row, name, parent }) => [row, { name, workspace: parent }])));
    });
  });
}
