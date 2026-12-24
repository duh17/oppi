// How another plugin adds a provider: it contributes a reporter for that provider's type.

import { arr, checkValue, type ComposeContext, int, keyedEntries, map, nul, obj, opt, type RegistryTable, type Static, str, type TableItem, union } from "@earendil-works/pi-roam/v1";
import type { SignInMethod } from "@earendil-works/pi-roam/v1/providers";
import { Balance, Window } from "./contract.ts";
import { usagePlugin } from "./plugin.ts";
import type { SignedRequest } from "./request.ts";

const Note = str({ min: 1, max: 200 });

/** What a reporter answers: at least one of the three. Anything else in it is refused, and so is the whole answer. */
export const Report = obj({
  windows: opt(arr(Window, { max: 12 })),
  balance: opt(union([Balance, nul()])),
  /** One line for the person, plain text. */
  note: opt(union([Note, nul()])),
});
export type Report = Static<typeof Report>;

/** What a reporter answers instead when the provider gives no usage: how it answered, for the plugin to know when to ask again. */
export const Refusal = obj({
  /** The answer's status. 401, 403 and 429 are shown as a refusal, any other as a failure. */
  refused: int({ min: 400, max: 599 }),
  /** The answer's `retry-after` header as it came. It is kept to, within a minute and six hours. */
  retryAfter: opt(union([str({ max: 100 }), nul()])),
});
export type Refusal = Static<typeof Refusal>;

export type Reporter = {
  /** The type of the providers it reads, as Pi Roam has it (`info.providerType`): "openrouter". */
  readonly providerType: string;
  /**
   * The names of the provider's own servers, first the one it uses with no address set. The sign-in is used only for a
   * provider known to go to one of them, and goes to that one alone. Not known: Pi Roam shows no configuration for it and
   * its sign-in names no address, or the sign-in comes with settings of its own, which may name one.
   */
  readonly hosts: readonly string[];
  /** Other servers of the provider that tell the usage, by the one of `hosts` they belong to. The sign-in may go there as well. */
  readonly usageHosts?: Readonly<Record<string, readonly string[]>>;
  /**
   * The servers where Pi Roam renews a plan sign-in. Each must answer (HEAD /, no sign-in, below 500) before Pi Roam is
   * asked for it: it takes a renewal the network broke for a sign-in that ended, and then refuses chats too. Without
   * any, a plan sign-in isn't read, only a key.
   */
  readonly signInHosts?: readonly string[];
  /** Only a plan has usage to read: of a provider signed in with a key the plugin says that it is paid as it is used, and doesn't use the key. */
  readonly planOnly?: true;
  /**
   * Reads the usage now. `host` is the one of `hosts` this provider goes to. `request` asks it, or its `usageHosts`, with
   * the sign-in put on: HTTPS only, no redirects, an answer of at most 256 KiB, and only until `read` ends. `method`: how
   * the person signed in. It has 8 seconds, then `signal` aborts. What it throws is shown to nobody.
   *
   * Or one line of plain text that says why nobody can read it. Then the sign-in isn't asked for.
   */
  readonly read: ((usage: { readonly host: string; readonly method: SignInMethod; readonly request: SignedRequest; readonly signal: AbortSignal }) => Promise<Report | Refusal>) | string;
};

/** The reporters by provider type. Any plugin may contribute an array of them; the first by plugin name keeps a type. */
export const Reporters = usagePlugin.registry<readonly Reporter[], ReadonlyMap<string, TableItem<Reporter>>>("reporters", { version: 1 });

const Host = str({ pattern: "^[a-z0-9-]+(\\.[a-z0-9-]+)+$", max: 253 });
const Declared = obj({
  providerType: str({ pattern: "^[a-z0-9][a-z0-9._-]{0,79}$" }),
  hosts: arr(Host, { min: 1, max: 20 }),
  usageHosts: map(arr(Host, { max: 20 })),
  signInHosts: arr(Host, { max: 20 }),
});
const isReporter = ({ providerType, hosts, usageHosts = {}, signInHosts = [], planOnly, read }: Reporter) =>
  checkValue(Declared, { providerType, hosts, usageHosts, signInHosts }) === undefined && Object.keys(usageHosts).every((host) => hosts.includes(host)) && (planOnly === undefined || planOnly === true) && (typeof read === "function" || checkValue(Note, read) === undefined);

/** Composes `Reporters`: other plugins' values come unchecked, and a throw here would take the others' away. */
export function composeReporters(table: RegistryTable<readonly Reporter[]>, { report }: ComposeContext) {
  const sound = table.filter(({ value, plugin }) => {
    try {
      if (value.every(isReporter)) return true;
    } catch {
      // Reading them throws.
    }
    report({ message: "its usage reporters are no reporters", plugins: [plugin] });
    return false;
  });
  return keyedEntries(sound, (reporters) => Object.fromEntries(reporters.map((each) => [each.providerType, each])), report);
}
