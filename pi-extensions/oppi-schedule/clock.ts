// What time it is: this computer's clock, unless a test plugin gives another.
import type { RegistryTable } from "@earendil-works/pi-roam/v1";
import { schedulePlugin } from "./plugin.ts";

export type Now = () => number;
export const Clock = schedulePlugin.registry<Now, Now>("clock", { version: 1 });
export const composeClock = (table: RegistryTable<Now>): Now => table[0]?.value ?? Date.now;
