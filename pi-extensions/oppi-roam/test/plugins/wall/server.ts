import { contribute, defineFacet, plugin } from "@earendil-works/pi-roam/v1";

const wall = plugin("acme.wall");
const PhoneRoutes = plugin("oppi.mobile").registry<object, unknown>("routes", { version: 1 });
const mine = async () => ({ of: "wall" });
const thrown = () => {
  throw new Error("not to be read");
};

export default defineFacet((host, self) => {
  self.contribute(PhoneRoutes, {
    feature: "sessions",
    routes: {
      "GET /shelf/books": mine,
      "GET /shelf/books/:other": mine,
      "GET /wall/pictures": mine,
      get "GET /wall/broken"() {
        return thrown();
      },
      "GET /wall/after": mine,
    },
  });
  const more: Record<string, object | null> = {
    nothing: null,
    unread: { get routes() { return thrown(); } },
    "unread-part": { get feature() { return thrown(); }, routes: { "GET /wall/partless": mine } },
  };
  // It names a part of the app, but serves none of it.
  more.elsewhere = { feature: "schedules", routes: { "GET /wall/elsewhere": mine } };
  for (const [name, value] of Object.entries(more)) contribute(host, wall.id(name), (own) => own.contribute(PhoneRoutes, value as object));
});
