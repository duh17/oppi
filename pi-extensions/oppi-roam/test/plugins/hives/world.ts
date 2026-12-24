// What the hives' sign-ins do, shared by a test and the plugin: both run in one process.
const KEY = Symbol.for("acme.hives");
type World = { authorize: () => Promise<{ auth: { apiKey?: string; baseUrl?: string } }>; asked: number };
export const hives = ((globalThis as unknown as Record<symbol, World>)[KEY] ??= { authorize: async () => ({ auth: { apiKey: "made-up" } }), asked: 0 });
