// What the made-up providers and reporters are and do, shared by the tests and their plugins: all run in one process.

import type { Reporter } from "../../contract.server.ts";

type Read = Exclude<Reporter["read"], string>;

export type MadeUp = {
  providerType: string;
  method?: "api_key" | "oauth";
  status?: "signedIn" | "signInAgain";
  /** Of a kind that has no configuration. */
  bare?: boolean;
  /** The address in its configuration; left out: none is set. */
  address?: string;
  /** The models in its configuration. */
  models?: Record<string, unknown>[];
  authorize?: () => unknown;
};
export type World = {
  /** By the name the test gives, which a provider is made with. */
  providers: Record<string, MadeUp>;
  /** By the provider's id. */
  names: Record<string, string>;
  /** Tells the held providers that something above changed. */
  changed: Set<() => void>;
  /** By provider type. */
  reads: Record<string, (usage: Parameters<Read>[0], reporter: unknown) => unknown>;
  /** How often each provider was asked for its sign-in, by name. */
  authorized: Record<string, number>;
};
const KEY = Symbol.for("oppi-usage-test");
const all = globalThis as unknown as Record<symbol, World>;
export const world: World = (all[KEY] ??= { providers: {}, names: {}, changed: new Set(), reads: {}, authorized: {} });
