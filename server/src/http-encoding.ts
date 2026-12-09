/** A content coding the server sends: Brotli or gzip. */
export type ContentCoding = "br" | "gzip";

/** A coding's `q`: 1 when absent, 0 when malformed or outside 0–1. */
function qValue(param: string | undefined): number {
  if (param === undefined) return 1;
  const q = Number(param.slice(2));
  return q >= 0 && q <= 1 ? q : 0;
}

/**
 * The coding to send for `accept-encoding`: the one of Brotli and gzip with the higher `q`, Brotli
 * on a tie, else none. A coding offered with `q=0`, or a `q` that is not a number from 0 to 1, is
 * refused.
 */
export function negotiatedEncoding(
  acceptEncoding: string | string[] | undefined,
): ContentCoding | null {
  if (acceptEncoding === undefined) return null;
  const header = typeof acceptEncoding === "string" ? acceptEncoding : acceptEncoding.join(",");
  const offered = new Map<string, number>();
  for (const part of header.split(",")) {
    const [name, ...params] = part.trim().toLowerCase().split(";");
    const q = params.map((param) => param.trim()).find((param) => param.startsWith("q="));
    offered.set(name.trim(), qValue(q));
  }
  const br = offered.get("br") ?? 0;
  const gzip = offered.get("gzip") ?? 0;
  if (br > 0 && br >= gzip) return "br";
  if (gzip > 0) return "gzip";
  return null;
}
