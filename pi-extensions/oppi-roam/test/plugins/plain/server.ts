import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";

plugin("acme.plain");
const PhoneRoutes = plugin("oppi.mobile").registry<object, unknown>("routes", { version: 1 });

export default defineFacet((_host, self) => self.contribute(PhoneRoutes, { routes: { "GET /plain": async () => ({ of: "plain" }) } }));
