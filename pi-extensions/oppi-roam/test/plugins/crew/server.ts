import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";

const oppi = plugin("oppi.mobile");
const PhoneRoutes = oppi.registry<object, unknown>("routes", { version: 1 });
const PhoneAgents = oppi.registry<object, unknown>("agents", { version: 1 });
const PICTURE = Buffer.concat([Buffer.from("RIFF\x04\0\0\0WEBP", "latin1"), Buffer.from("rose")]);

export default defineFacet((_host, self) => {
  self.contribute(PhoneRoutes, { feature: "agents", routes: { "GET /agents": async () => ({ agents: [{ id: "gardener" }] }), "GET /agents/:id": async () => undefined, "POST /agents": async () => undefined, "PATCH /agents/:name": async () => { throw Object.assign(new Error("Ann changed it first."), { code: "AGENT_VERSION_CONFLICT" }); }, "DELETE /agents/:id": async () => undefined, "GET /agents/options": async () => ({ tools: [] }), "PUT /agents/:id/icon": async ({ bytes }: { bytes: (max: number) => Promise<Uint8Array> }) => ({ length: (await bytes(10)).length }) } });
  self.contribute(PhoneAgents, {
    sessions: async (sessions: readonly string[]) => Object.fromEntries(sessions.map((session) => [session, { agent: "gardener" }])),
    picture: async () => PICTURE,
  });
});
