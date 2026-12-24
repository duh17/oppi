import { defineFacet, type RegistryTable } from "@earendil-works/pi-roam/v1";
import { phonePlugin } from "./plugin.ts";

export const Routes = phonePlugin.registry<any, any>("routes", { version: 1 });
export const Senders = phonePlugin.registry<any, any>("senders", { version: 1 });
export default defineFacet((host) => {
  for (const each of [Routes, Senders]) host.serve(each, { compose: (table: RegistryTable<any>) => table[0]?.value });
});
