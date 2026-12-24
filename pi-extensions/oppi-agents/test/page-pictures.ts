// Pictures for the made-up agents, drawn here: a fruit that sways, as an animated WebP the browser encodes frame by frame.

import type { Browser } from "@earendil-works/pi-roam/v1/testing";
import type { Picture } from "../contract.ts";

const SIDE = 128;
const FRAMES = 8;
const LOOKS = { gardener: ["#2f6f4e", "#e4574c"], grafter: ["#365f91", "#f2b134"], taster: ["#7b4b94", "#f28c8c"], "seed-keeper": ["#8a5a2b", "#a9cf54"], "weather-watcher": ["#4a90a4", "#f5e9c9"] } as const;

/** In the page: one frame, the fruit leaning by `lean`, as a still WebP in base64. */
const FRAME = `(async (ground, fruit, lean) => {
  const canvas = new OffscreenCanvas(${SIDE}, ${SIDE});
  const draw = canvas.getContext("2d", { alpha: false });
  draw.fillStyle = ground;
  draw.fillRect(0, 0, ${SIDE}, ${SIDE});
  draw.translate(64, 18);
  draw.rotate(lean);
  draw.strokeStyle = "#3b2a1a";
  draw.lineWidth = 6;
  draw.beginPath(); draw.moveTo(0, -30); draw.lineTo(0, 30); draw.stroke();
  draw.fillStyle = "#8fc866";
  draw.beginPath(); draw.ellipse(18, 18, 18, 9, -0.5, 0, 7); draw.fill();
  draw.fillStyle = fruit;
  draw.beginPath(); draw.arc(-14, 58, 28, 0, 7); draw.arc(14, 58, 28, 0, 7); draw.fill();
  const bytes = new Uint8Array(await (await canvas.convertToBlob({ type: "image/webp", quality: 0.9 })).arrayBuffer());
  return btoa(String.fromCharCode(...bytes));
})`;

const chunk = (id: string, data: Uint8Array) => {
  const head = Buffer.alloc(8);
  head.write(id, "latin1");
  head.writeUInt32LE(data.length, 4);
  return Buffer.concat([head, data, Buffer.alloc(data.length % 2)]);
};

/** The picture alone of a still WebP: Chrome puts a colour profile before it, which a frame may not have. */
const imageOf = (still: Buffer) => still.subarray(still.indexOf("VP8 ", 12, "latin1"));

/** `stills`, WebP files of one size, as one that goes through them for ever. */
function animated(stills: readonly Buffer[]): Uint8Array {
  const size = Buffer.alloc(6);
  size.writeUIntLE(SIDE - 1, 0, 3);
  size.writeUIntLE(SIDE - 1, 3, 3);
  const frames = stills.map((still) => chunk("ANMF", Buffer.concat([Buffer.alloc(6), size, Buffer.from([120, 0, 0, 0]), imageOf(still)])));
  const body = Buffer.concat([Buffer.from("WEBP"), chunk("VP8X", Buffer.concat([Buffer.from([2, 0, 0, 0]), size])), chunk("ANIM", Buffer.alloc(6)), ...frames]);
  return new Uint8Array(chunk("RIFF", body));
}

export async function drawPictures(browser: Browser): Promise<Record<string, Picture>> {
  const drawn: Record<string, Picture> = {};
  for (const [agent, [ground, fruit]] of Object.entries(LOOKS)) {
    const stills: Buffer[] = [];
    for (let at = 0; at < FRAMES; at += 1) stills.push(Buffer.from(await browser.evaluate<string>(`${FRAME}("${ground}", "${fruit}", ${0.3 * Math.sin((2 * Math.PI * at) / FRAMES)})`), "base64"));
    drawn[agent] = { type: "image/webp", bytes: animated(stills) as Picture["bytes"] };
  }
  return drawn;
}
