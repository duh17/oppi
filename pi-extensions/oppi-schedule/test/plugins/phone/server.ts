import { contribute, defineFacet, type RegistryTable } from "@earendil-works/pi-roam/v1";
import { phonePlugin } from "./plugin.ts";

export const Routes = phonePlugin.registry<any, any>("routes", { version: 1 });
export const Senders = phonePlugin.registry<any, any>("senders", { version: 1 });
export const Askers = phonePlugin.registry<any, any>("askers", { version: 1 });
/** Called with who asks as soon as somebody says so. */
export const given = globalThis as { askersGiven?: (asker: any) => void };
export default defineFacet((host) => {
  contribute(host, phonePlugin.id("askers-now"), (own) => {
    own.on(own.registry(Askers), ({ value }) => value && given.askersGiven?.(value));
  });
  // Agents beside this plugin gives routes of its own.
  host.serve(Routes, { compose: (table: RegistryTable<any>) => (table.length === 0 ? undefined : { ...table[0]!.value, routes: Object.assign({}, ...table.map(({ value }) => value.routes)) }) });
  for (const each of [Senders, Askers]) host.serve(each, { compose: (table: RegistryTable<any>) => table[0]?.value });
});
