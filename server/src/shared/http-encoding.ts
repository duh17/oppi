import { brotliCompressSync, constants as zlibConstants, gzipSync } from "node:zlib";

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

/**
 * Bodies are coded on the event loop, so the level drops for big ones. Medians on Node 26 and
 * Bun 1.4: a 643 KB trace page takes 7.0–7.5 ms at Brotli 5 (22.8% of the bytes) and 4.2–8.3 ms
 * at gzip 5 (24%); a 2.6 MB slice of a full trace takes 31–32 ms at Brotli 5 (23.3%) but 6.4–6.7 ms
 * at Brotli 1 (26.8%), and a 16.9 MB trace 44–46 ms at Brotli 1 (27%), 208–211 ms at Brotli 5.
 * Gzip goes only to clients without Brotli.
 */
const LEVELS: Record<ContentCoding, { small: number; large: number }> = {
  br: { small: 5, large: 1 },
  gzip: { small: 5, large: 1 },
};
/** Bodies from this many bytes are coded at the fast `large` level. */
const LARGE_BODY_BYTES = 1024 * 1024;
/** Bodies under this many encoded bytes go plain: coding them saves too little to pay for. */
const MIN_COMPRESSED_BYTES = 1024;

function compress(coding: ContentCoding, body: Buffer): Buffer {
  const { small, large } = LEVELS[coding];
  const level = body.length < LARGE_BODY_BYTES ? small : large;
  return coding === "br"
    ? brotliCompressSync(body, {
        params: {
          [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_TEXT,
          [zlibConstants.BROTLI_PARAM_QUALITY]: level,
          [zlibConstants.BROTLI_PARAM_SIZE_HINT]: body.length,
        },
      })
    : gzipSync(body, { level });
}

/** `data` as JSON, coded as `acceptEncoding` allows. */
export function encodeJson(
  data: unknown,
  acceptEncoding: string | string[] | undefined,
): { body: Buffer; coding: ContentCoding | null } {
  // `JSON.stringify(undefined)` is undefined: send an empty body, as `res.end(undefined)` did.
  const body = Buffer.from(JSON.stringify(data) ?? "");
  const coding = body.length >= MIN_COMPRESSED_BYTES ? negotiatedEncoding(acceptEncoding) : null;
  return { body: coding ? compress(coding, body) : body, coding };
}
