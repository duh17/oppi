// The icons as the plugin's other parts read them. A registry, so the phone part neither holds this part nor waits for it.

import type { RegistryTable } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import type { Icon } from "./contract.ts";

/** By the project's id, for whoever may know of the project. `on`: they can be chosen. */
export type ChosenIcons = { readonly on: boolean; readonly of: ReadonlyMap<string, Icon> };
export const NO_ICONS: ChosenIcons = { on: false, of: new Map() };
export const Chosen = oppiMobile.registry<ChosenIcons, ChosenIcons>("chosen-icons", { version: 1 });
export const composeChosen = (table: RegistryTable<ChosenIcons>): ChosenIcons => table[0]?.value ?? NO_ICONS;
