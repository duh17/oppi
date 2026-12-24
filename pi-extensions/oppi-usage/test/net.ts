// Made-up servers: `fetch` to a name in `servers` is answered here. Another made-up name, one in `.example`, is away; any
// other goes on, and test/home.ts lets none out.

const { fetch: real } = globalThis;
export type Asked = { readonly url: string; readonly method: string; readonly headers: Headers };

export const servers: Record<string, (asked: Asked, init: RequestInit) => Response | Promise<Response>> = {};
/** What was asked of them, oldest first. */
export const asked: Asked[] = [];

globalThis.fetch = async (input, init = {}) => {
  const url = new URL(input instanceof Request ? input.url : input);
  const answer = servers[url.hostname];
  if (answer === undefined && !url.hostname.endsWith(".example")) return real(input, init);
  init.signal?.throwIfAborted();
  const each = { url: url.href, method: init.method ?? "GET", headers: new Headers(init.headers) };
  asked.push(each);
  if (answer === undefined) throw new TypeError("fetch failed");
  return answer(each, init);
};
