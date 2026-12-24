import { defineFacet, type RegistryTable } from "@earendil-works/pi-roam/v1";
import { phonePlugin } from "./plugin.ts";

export const Routes = phonePlugin.registry<any, any>("routes", { version: 1 });
export default defineFacet((host) => void host.serve(Routes, { compose: (table: RegistryTable<any>) => table[0]?.value }));
