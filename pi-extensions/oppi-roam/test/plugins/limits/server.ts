// Says what a test tells it, by the contract's names alone, as in docs/plugins.md ("Say what is left of the model limits").
import { allow, arr, constant, defineFacet, deny, int, map, method, obj, plugin, Server, unknown } from "@earendil-works/pi-roam/v1";

const usage = plugin("oppi.usage");
const Reporters = usage.registry<readonly unknown[], unknown>("reporters", { version: 1 });
const PhoneUsage = usage.remote("phone", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), obj({ providers: arr(map(unknown())), fetchedAt: int() })) },
});
const { [Symbol.for("acme-limits")]: left } = globalThis as unknown as Record<symbol, (person: string) => Promise<Record<string, unknown>[]>>;

export default defineFacet((host) => {
  host.serve(Reporters, { compose: () => ({}) });
  host.serve(
    PhoneUsage,
    (_params, principal) => ({ read: async () => ({ providers: principal.kind === "person" ? await left!(principal.person) : [], fetchedAt: Date.now() }) }),
    { admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("limits: for people only")) },
  );
});
