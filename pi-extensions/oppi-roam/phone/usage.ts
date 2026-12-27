// What is left of the model providers' limits, for the app's Providers page and its model picker: read as the person whose
// phone it is from whichever plugin serves the two contracts below (docs/plugins.md, "Say what is left of the model limits"). It
// may be missing, switched off or reloaded at any moment.

import { arr, type Ctx, type Host, int, map, method, obj, PI_WORKSPACE, type PiRoamPrincipal, plugin, Server, unknown, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";
import { type AsServer, providersIn } from "./session.ts";

const usage = plugin("oppi.usage");
/** Declared for as long as such a plugin runs: Pi Roam would wait for one that isn't there. */
const Reporters = usage.registry<readonly unknown[], unknown>("reporters", { version: 1 });
/** Written in docs/plugins.md, to the letter: one that differs in anything is not served. */
const PhoneUsage = usage.remote("phone", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), obj({ providers: arr(map(unknown())), fetchedAt: int() })) },
});
/** A provider may take 8 seconds there, and their list 5. */
const LONGEST_MS = 15_000;

/** `GET /server/provider-quotas`. Each provider goes by the id it has in `/models`; one that isn't there is left out. */
export async function usageNow(host: Pick<Host<PiRoamPrincipal>, "root" | "usableRegistry">, ctx: Ctx, asServer: AsServer): Promise<JsonRecord> {
  const isOn = () => host.usableRegistry(Reporters) !== undefined;
  const nothing = (note: string) => ({ providers: [], fetchedAt: Date.now(), note });
  const off = () => nothing("No plugin in this Pi Roam says what is left of your limits.");
  if (!isOn()) return off();
  try {
    const [read, named] = await Promise.all([
      host.root(async (own) => (await own.get(PhoneUsage, {})).read({}, own), withAbortSignal(AbortSignal.timeout(LONGEST_MS), ctx), { principal: ctx.principal as PiRoamPrincipal }),
      asServer((root) => providersIn(root, PI_WORKSPACE, "new")),
    ]);
    const ids = new Map(named.map(({ provider, id }) => [provider as unknown, id]));
    return {
      providers: read.providers.flatMap((each) => {
        const providerId = ids.get(each.providerId);
        return providerId === undefined ? [] : [{ ...each, providerId }];
      }),
      fetchedAt: read.fetchedAt,
    };
  } catch (error) {
    if (ctx.abortSignal?.aborted) throw error;
    return isOn() ? nothing("Pi Roam couldn't read the usage just now. Try again.") : off();
  }
}
