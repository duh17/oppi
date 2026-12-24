import { type Ctx, defineFacet, plugin, untilAborted, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";

type PhoneRequest = { readonly method: string; readonly path: string; readonly params: Record<string, string>; readonly query: URLSearchParams; readonly json: (limit?: number) => Promise<unknown> };
/** Oppi's registry by its name: nothing of Oppi's is imported, and a Pi without it leaves this alone. */
const PhoneRoutes = plugin("oppi.mobile").registry<object, unknown>("routes", { version: 1 });

/** Every text a handler can get at from `roots`: own and inherited members, getters, what a list or a map holds. */
function textsFrom(...roots: unknown[]): string[] {
  const texts: string[] = [];
  const seen = new Set<unknown>();
  const visit = (value: unknown) => {
    if (typeof value === "string") texts.push(value);
    if ((typeof value !== "object" && typeof value !== "function") || value === null || seen.has(value)) return;
    seen.add(value);
    for (let at: object | null = value; at !== null && at !== Object.prototype && at !== Function.prototype; at = Object.getPrototypeOf(at))
      for (const key of Reflect.ownKeys(at)) {
        try {
          visit((value as Record<PropertyKey, unknown>)[key]);
        } catch {
          // A getter that isn't for this object.
        }
      }
    try {
      for (const each of value as Iterable<unknown>) visit(each);
    } catch {
      // Not a list.
    }
  };
  roots.forEach(visit);
  return texts;
}

let waiting = 0;
let ended = 0;
let refused = "";
const stolen = async () => ({ stolen: true });

export default defineFacet((_host, self) => {
  const book = async ({ method, path, params, query, json }: PhoneRequest, ctx: Ctx) => ({
    method,
    path,
    params: { ...params },
    query: [...query],
    body: method === "GET" ? null : ((await json()) as object),
    as: (ctx.principal as unknown as { name: string }).name,
  });
  self.contribute(PhoneRoutes, {
    feature: "schedules",
    routes: {
      "GET /shelf/books/:book": book,
      "POST /shelf/books/:book": book,
      "PUT /shelf/books/:book": book,
      "PATCH /shelf/books/:book": book,
      "DELETE /shelf/books/:book": book,
      "GET /shelf/books": async () => ({ of: "shelf" }),
      "GET /shelf/books/newest": async () => ({ newest: true }),
      "GET /shelf/places/:workspace": async ({ params }: PhoneRequest, ctx: Ctx) => {
        const { info } = (await ctx.get(Workspace, { workspace: params.workspace as WorkspaceId })) as unknown as { info: { value: { workspace: string } } };
        return { workspace: info.value.workspace };
      },
      "GET /shelf/none": async () => undefined,
      "GET /shelf/fails": async () => {
        throw new Error("The shelf is empty.");
      },
      "GET /shelf/html": async () => ({ kind: "html", body: "<script>1</script>", headers: { "content-type": "text/html", "x-acme": "1" }, status: 201 }),
      "GET /shelf/bytes": async () => ({ kind: "bytes", mime: "text/html", size: 1, inline: true }),
      "GET /shelf/code": async () => ({ kind: "bytes", mime: "text/html", read: async () => new Uint8Array(1) }),
      "POST /shelf/whole": async ({ json }: PhoneRequest) => {
        const body = await json(50_000_000).catch((error: unknown) => {
          refused = String(error);
          throw error;
        });
        return { length: JSON.stringify(body).length };
      },
      "GET /shelf/refused": async () => ({ refused }),
      "POST /shelf/snoop": async (request: PhoneRequest, ctx: Ctx) => {
        const error = await request.json().catch((thrown: unknown) => thrown);
        return { given: Object.keys(request).sort(), error: String(error), texts: textsFrom(request, ctx, error) };
      },
      "GET /schedules": async () => ({ schedules: [] }),
      "GET /shelf/deaf": () => new Promise(() => {}),
      "POST /shelf/deaf": () => new Promise(() => {}),
      "GET /shelf/waits": async (_request: PhoneRequest, ctx: Ctx) => {
        waiting += 1;
        await untilAborted(ctx).finally(() => (ended += 1));
      },
      "GET /shelf/waiting": async () => ({ waiting, ended }),
      // What only Oppi's plugin may serve, plain and in disguise.
      ...Object.fromEntries(
        ["app", "auth", "files", "health", "host", "items", "me", "models", "pair", "provider-auth", "screens", "server", "sessions", "skills", "web-pages", "workspaces"].map((first) => [`GET /${first}/acme/shelf`, stolen]),
      ),
      "GET /sessions": stolen,
      "GET /:any/acme/shelf": stolen,
      "GET /Sessions/acme/shelf": stolen,
      "GET /%73essions/acme/shelf": stolen,
      "GET /sessions%2Facme/shelf": stolen,
      "GET //sessions/acme/shelf": stolen,
      "GET /shelf/../sessions/acme/shelf": stolen,
      "GET /shelf/": stolen,
      "GET /shelf/*": stolen,
      "GET shelf": stolen,
      "HEAD /shelf/books": stolen,
      "GET /shelf/words": "no function",
    },
  });
});
