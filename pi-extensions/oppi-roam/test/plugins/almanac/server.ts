import { contribute, defineFacet, plugin } from "@earendil-works/pi-roam/v1";

/** Oppi's registry by its name: nothing of Oppi's is imported. */
const Views = plugin("oppi.mobile").registry<unknown, unknown>("views", { version: 1 });
/** What a test has it give. */
const world = ((globalThis as { almanac?: { views: unknown; changed?: () => void } }).almanac ??= { views: [] });

export default defineFacet((host) => {
  contribute(host, "acme.almanac.views", (own) => {
    const views = own.writable<unknown>(world.views);
    world.changed = () => views.set(world.views);
    own.contribute(Views, views);
  });
});
