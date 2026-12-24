// An agent's picture: only a WebP or PNG that lies right in the folder `pictures`, known by its bytes and not its name.

import type { Picture } from "./contract.ts";
import { fileIn } from "./files.ts";

const MAX_SIDE = 1024;
const MAX_FRAMES = 120;
/** A plain file name: no folder in it, and none that is hidden. */
export const PICTURE_NAME = /^[A-Za-z0-9_-][A-Za-z0-9._-]*$/;

type Facts = { readonly type: Picture["type"]; readonly width: number; readonly height: number; readonly frames: number };

function webpOf(bytes: Buffer): Facts | undefined {
  let [width, height, frames] = [0, 0, 0];
  for (let at = 12; at + 8 <= bytes.length; ) {
    const [name, size, data] = [bytes.toString("latin1", at, at + 4), bytes.readUInt32LE(at + 4), at + 8];
    if (data + size > bytes.length) return undefined;
    if (name === "VP8X" && size >= 10) [width, height] = [bytes.readUIntLE(data + 4, 3) + 1, bytes.readUIntLE(data + 7, 3) + 1];
    else if (name === "ANMF") frames += 1;
    else if (name === "VP8 " && size >= 10 && width === 0) [width, height] = [bytes.readUInt16LE(data + 6) & 0x3fff, bytes.readUInt16LE(data + 8) & 0x3fff];
    else if (name === "VP8L" && size >= 5 && width === 0) {
      const sides = bytes.readUInt32LE(data + 1);
      [width, height] = [(sides & 0x3fff) + 1, ((sides >>> 14) & 0x3fff) + 1];
    }
    at = data + size + (size % 2);
  }
  return { type: "image/webp", width, height, frames: Math.max(1, frames) };
}
function pngOf(bytes: Buffer): Facts | undefined {
  if (bytes.length < 33 || bytes.toString("latin1", 12, 16) !== "IHDR") return undefined;
  let frames = 1;
  for (let at = 8; at + 12 <= bytes.length; ) {
    const [size, name] = [bytes.readUInt32BE(at), bytes.toString("latin1", at + 4, at + 8)];
    if (at + 12 + size > bytes.length) return undefined;
    if (name === "acTL" && size >= 4) frames = bytes.readUInt32BE(at + 8);
    at += 12 + size;
  }
  return { type: "image/png", width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20), frames };
}
const factsOf = (bytes: Buffer): Facts | undefined =>
  bytes.toString("latin1", 0, 4) === "RIFF" && bytes.toString("latin1", 8, 12) === "WEBP" ? webpOf(bytes) : bytes.toString("latin1", 0, 8) === "\x89PNG\r\n\x1a\n" ? pngOf(bytes) : undefined;

/** The picture `name` of the agents in `folder`, or in words why there is none. */
export async function pictureIn(folder: string, name: string): Promise<Picture | string> {
  if (!PICTURE_NAME.test(name)) return `“${name}” is no plain file name`;
  const bytes = await fileIn(folder, `pictures/${name}`);
  if (typeof bytes === "string") return `${name} ${bytes}`;
  const facts = factsOf(bytes);
  if (facts === undefined) return `${name} is no WebP or PNG`;
  const { type, width, height, frames } = facts;
  if (width < 1 || height < 1 || width > MAX_SIDE || height > MAX_SIDE || frames > MAX_FRAMES) return `${name} is larger than ${MAX_SIDE} by ${MAX_SIDE} pixels or has more than ${MAX_FRAMES} frames`;
  return { type, bytes: new Uint8Array(bytes) };
}
