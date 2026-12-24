import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";

const PhoneSenders = plugin("oppi.mobile").registry<object, unknown>("senders", { version: 1 });

export default defineFacet((_host, self) => {
  self.contribute(PhoneSenders, { names: async (asked: object, ctx: object) => (globalThis as { acmeNotices?: (asked: object, ctx: object) => unknown }).acmeNotices?.(asked, ctx) });
});
