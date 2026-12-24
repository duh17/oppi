// What one person may see of their providers' usage: the object the page reads, and a phone route may read as well. Data only.

import { arr, EpochMs, int, KindName, map, method, nul, num, obj, oneOf, Server, type Static, str, ThingId, union, unknown, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { usagePlugin } from "./plugin.ts";

const DAY_SECONDS = 86_400;

/** One usage limit. */
export const Window = obj({
  key: str({ min: 1, max: 48 }),
  /** "5-hour", "Weekly". */
  title: str({ min: 1, max: 80 }),
  usedPercent: num({ min: 0, max: 100 }),
  /** Its length in seconds; null: not known. */
  seconds: union([int({ min: 1, max: 366 * DAY_SECONDS }), nul()]),
  /** When it resets, in seconds since 1970; null: not known. The bound (the year 2100) refuses milliseconds. */
  resetAt: union([int({ min: 0, max: 4_102_444_800 }), nul()]),
});
export type Window = Static<typeof Window>;

/** Money left, in whole units of an ISO 4217 currency. */
export const Balance = obj({ amount: num({ min: -1e9, max: 1e9 }), currency: str({ pattern: "^[A-Z]{3}$" }) });
export type Balance = Static<typeof Balance>;

/** What a provider said at `at`; the shortest limit first. */
export const Reading = obj({ at: EpochMs, windows: arr(Window), balance: union([Balance, nul()]), note: union([str(), nul()]) });
export type Reading = Static<typeof Reading>;

/**
 * `ok`: read within the last minute. `old`: it couldn't be read now, and the reading is an earlier one of the same sign-in. Without a reading:
 * `noReporter`: nothing here can read this provider. `needsSignIn`: it is kept in models.json, and Pi
 * Roam gives its sign-in to chats alone. `ownSettings`: the same for one with settings of its own that isn't kept there.
 * `signInAgain`: its sign-in no longer works. `otherAddress`: it is set to an address that
 * isn't its own, so its key isn't used. `unknownAddress`: nothing says where it goes, so neither. `local`: it runs on this computer or in its network.
 * `payAsYouGo`: signed in with a key, where only a plan has usage to read.
 * `refused`: the provider said no. `failed`: it couldn't be read.
 */
const Without = oneOf("noReporter", "needsSignIn", "ownSettings", "signInAgain", "otherAddress", "unknownAddress", "local", "payAsYouGo", "refused", "failed");
export const Usage = union([obj({ state: oneOf("ok", "old"), reading: Reading }), obj({ state: Without, reading: nul() })]);
export type Usage = Static<typeof Usage>;
export type State = Usage["state"];

export const ProviderUsage = obj({
  provider: ThingId,
  /** Where it lives. */
  workspace: WorkspaceId,
  kind: KindName,
  /** What its people call it. */
  name: str(),
  usage: Usage,
});
export type ProviderUsage = Static<typeof ProviderUsage>;

/** For people only. `read` answers the providers the caller may manage at that moment, by name. */
export const UsageReader = usagePlugin.remote("reader", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), arr(ProviderUsage)) },
});

/**
 * The same readings for the same people, as Oppi's app knows them (`phone.ts`): `providerId` is the provider's thing. The
 * Oppi plugin declares this again by name, to the letter, so it holds nothing that changes when a state is added above.
 */
export const PhoneUsage = usagePlugin.remote("phone", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), obj({ providers: arr(map(unknown())), fetchedAt: int() })) },
});

export const UsageApp = usagePlugin.app("app");
