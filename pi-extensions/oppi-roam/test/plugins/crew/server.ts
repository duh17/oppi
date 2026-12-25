import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";

const oppi = plugin("oppi.mobile");
const PhoneRoutes = oppi.registry<object, unknown>("routes", { version: 1 });
const PhoneAgents = oppi.registry<object, unknown>("agents", { version: 1 });
const PICTURE = Buffer.concat([Buffer.from("RIFF\x04\0\0\0WEBP", "latin1"), Buffer.from("rose")]);

export default defineFacet((_host, self) => {
  self.contribute(PhoneRoutes, { feature: "agents", routes: { "GET /agents": async () => ({ agents: [{ id: "gardener" }] }), "GET /agents/:id": async () => undefined } });
  self.contribute(PhoneAgents, {
    sessions: async (sessions: readonly string[]) => Object.fromEntries(sessions.map((session) => [session, { agent: "gardener" }])),
    picture: async () => PICTURE,
  });
});
