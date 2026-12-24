// A picture somebody chose, drawn anew: decoded and written again as a small PNG, so nothing of the file itself is kept
// or served. By the image library Pi Roam comes with, in a thread of its own: a large or broken picture neither holds up
// Roam nor outlives its time.

import { createHash } from "node:crypto";
import { createRequire } from "node:module";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { Worker } from "node:worker_threads";
import { invalid } from "@earendil-works/pi-roam/v1";
import { PI_ROAM_CODE } from "@earendil-works/pi-roam/v1/server";
import { messages } from "../phone/messages.ts";
import { PICTURE_SIDE } from "./contract.ts";

const LONGEST_MS = 5_000;
/** At once, for everybody: each may take the memory of a large picture. */
const AT_ONCE = 2;
/** What may wait for its turn; one more is refused. Each keeps its file in memory. */
const MAY_WAIT = 4;

/** What the library is asked to read: it knows others too. */
const FORMATS: readonly RegExp[] = [/^\x89PNG\r\n\x1a\n/, /^\xff\xd8\xff/, /^GIF8[79]a/, /^RIFF[^]{4}WEBP/];

/** Says `library: false` when it isn't the one this was written for; no `png`: the bytes are no picture it can read. */
const THREAD = `
const { parentPort, workerData } = require("node:worker_threads");
const { readFile } = require("node:fs/promises");
(async () => {
  let job;
  try {
    const { compileImages, openImageJob } = await import(workerData.library);
    job = await openImageJob(await compileImages(await readFile(workerData.wasm)));
    const fitted = job.fit(workerData.bytes, workerData.side, workerData.side, 1);
    parentPort.postMessage({ library: true, png: fitted && job.png()?.slice() });
  } catch (error) {
    // The library gives up on a picture that takes too much memory with a trap of its own.
    parentPort.postMessage({ library: job !== undefined && error instanceof WebAssembly.RuntimeError });
  }
})();`;

type Library = { readonly library: string; readonly wasm: string };
/** The image library inside Pi Roam, a dependency its docs don't promise to plugins; undefined: it is gone. */
function roamsLibrary(): Library | undefined {
  const roam = createRequire(join(PI_ROAM_CODE.root, "package.json"));
  try {
    return { library: pathToFileURL(roam.resolve("@earendil-works/pi-images")).href, wasm: roam.resolve("@earendil-works/pi-images/pi-images.wasm") };
  } catch {
    return undefined;
  }
}

/** In words for a person, on Roam's page in their language. */
export const refusal = (key: "iconBadPicture" | "iconBusy" | "iconNoRedraw" | "iconOneEmoji" | "iconOff") => invalid("args", messages.in(undefined)(key), { message: messages.message(key) });

let running = 0;
/** Whose turn comes next, first come first. */
const waiting = new Set<() => void>();

/** Waits for a turn, which `running` counts from then on; one whose caller goes gives up its place. */
async function turn(signal: AbortSignal | undefined): Promise<void> {
  signal?.throwIfAborted();
  if (running < AT_ONCE) return void (running += 1);
  if (waiting.size >= MAY_WAIT) throw refusal("iconBusy");
  await new Promise<void>((resolve, reject) => {
    const next = () => {
      signal?.removeEventListener("abort", gone);
      resolve();
    };
    const gone = () => {
      waiting.delete(next);
      reject(signal?.reason);
    };
    waiting.add(next);
    signal?.addEventListener("abort", gone, { once: true });
  });
}
/** Hands the turn on, or ends it. */
function done(): void {
  const [next] = waiting;
  if (next === undefined) return void (running -= 1);
  waiting.delete(next);
  next();
}

/**
 * `bytes` as a PNG at most `PICTURE_SIDE` pixels on a side: of an animation, its first picture. Refuses anything else.
 * Dropped, waiting or under way, once `signal` says that its caller has gone.
 */
export async function redrawn(bytes: Uint8Array, signal?: AbortSignal, library = roamsLibrary()): Promise<{ readonly picture: string; readonly png: string }> {
  const head = Buffer.from(bytes.buffer, bytes.byteOffset, Math.min(16, bytes.byteLength)).toString("latin1");
  if (!FORMATS.some((format) => format.test(head))) throw refusal("iconBadPicture");
  if (library === undefined) throw refusal("iconNoRedraw");
  await turn(signal);
  try {
    const png = await inThread({ ...library, bytes, side: PICTURE_SIDE }, signal);
    return { picture: `ia_${createHash("sha256").update(png).digest("base64url")}`, png: Buffer.from(png).toString("base64") };
  } finally {
    done();
  }
}

async function inThread(workerData: object, signal: AbortSignal | undefined): Promise<Uint8Array> {
  const thread = new Worker(THREAD, { eval: true, workerData });
  let late: NodeJS.Timeout | undefined;
  let gone = () => {};
  try {
    return await new Promise<Uint8Array>((resolve, reject) => {
      gone = () => reject(signal?.reason);
      signal?.addEventListener("abort", gone, { once: true });
      late = setTimeout(() => reject(refusal("iconBadPicture")), LONGEST_MS);
      thread.once("message", ({ library, png }: { library: boolean; png?: Uint8Array }) => (png ? resolve(png) : reject(refusal(library ? "iconBadPicture" : "iconNoRedraw"))));
      // It never started, or ended without a word.
      thread.once("error", () => reject(refusal("iconNoRedraw")));
      thread.once("exit", () => reject(refusal("iconNoRedraw")));
    });
  } finally {
    clearTimeout(late);
    signal?.removeEventListener("abort", gone);
    await thread.terminate();
  }
}
