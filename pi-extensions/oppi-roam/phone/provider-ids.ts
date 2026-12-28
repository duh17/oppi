// The plain name the app knows each model provider by. The Oppi plugins for the chats, agents and schedules hold this same
// file and its test: a model has one id in all of them.

import { BUILT_IN_PROVIDERS, COMPATIBLE_NAME } from "@earendil-works/pi-roam/v1/providers";

const slugOf = (name: string) => name.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-");
const KIND = slugOf(COMPATIBLE_NAME);

/**
 * Pi Roam's list of providers, nearest first, each with its `id`: its kind's name, numbered from the second on. An endpoint
 * a person added goes by the name they gave it, `formerId` what it was called before that; it takes neither the id of
 * another here, former ones too, nor that of a provider Pi Roam has built in. One with its kind's name, or with no letter
 * or digit of a-z in its own, goes by its kind.
 */
export function namedProviders<T extends { readonly providerName: string; readonly name?: string }>(rows: readonly T[]): (T & { readonly id: string; readonly formerId?: string })[] {
  const taken = new Set<string>();
  const take = (plain: string) => {
    let id = plain;
    for (let count = 2; taken.has(id); count += 1) id = `${plain}-${count}`;
    taken.add(id);
    return id;
  };
  // Pi Roam's list has the nearest last.
  const byKind = rows.toReversed().map((row) => ({ ...row, id: take(slugOf(row.providerName)) }));
  for (const { providerType, name } of BUILT_IN_PROVIDERS) taken.add(providerType).add(slugOf(name));
  return byKind.map((row) => {
    const own = slugOf(row.name ?? "");
    return row.providerName !== COMPATIBLE_NAME || own.startsWith(KIND) || !/[a-z0-9]/.test(own) ? row : { ...row, id: take(own), formerId: row.id };
  });
}
