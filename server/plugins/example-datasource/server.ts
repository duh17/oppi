/**
 * Example plugin: three data sources for live documents.
 *
 * - `example/waves` answers rows: a made-up daily wave over the `range` a document asks for, one
 *   row per `period`, laid over now by `shift`. It reads no file and no service, so its rows are
 *   the same on every server, and it shows `timeWindow` turning `range`, `period` and `shift`
 *   into the window to read.
 * - `example/places` answers a map: up to `limit` points as GeoJSON.
 * - `example/tune` answers audio: a minute-long tune in the `key` a document asks for, a WAV file
 *   the plugin makes on this server the first time it is read. The answer names the file and the
 *   words Now Playing shows; the app plays the file in byte ranges, so the path never leaves the
 *   server.
 *
 * A document charts them with `"data": {"url": "datasource:example/waves.csv?range=7d"}`, embeds
 * the map with `![](datasource:example/places.geojson)`, and the tune's player with
 * `![Tune](datasource:example/tune.audio?key=c)`. It ships off. Turn it on with
 * `oppi extensions enable example-datasource`; see README.md and docs/extensions/data-sources.md.
 */
import { access, mkdtemp, rename, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { defineExtension, definePlugin, defineDataSource, timeWindow } from "oppi/v1";
import { int, obj, oneOf, opt, str } from "oppi/v1/schema";

const PERIODS = ["5m", "1h", "1d"];
const DAY_MS = 86_400_000;

const waves = defineDataSource({
  name: "example/waves",
  description: "A made-up daily wave and its slow trend, one row per period.",
  params: obj({
    range: opt(str({ default: "24h", maxLength: 8, description: "How far back: 1h to 90d." })),
    period: opt(oneOf(["auto", ...PERIODS], { default: "auto", description: "Row width." })),
    shift: opt(str({ maxLength: 8, description: "Read this much earlier, laid over now: 7d." })),
  }),
  columns: {
    t: "Period start, UTC ISO time",
    wave: "The daily wave, 0–100",
    trend: "Its slow trend, 0–100",
  },
  async read(params) {
    // `auto` is the shortest period that keeps the range within 300 rows: 24h → 5m, 7d → 1h.
    // A range past 90d is refused in words (`DataSourceError`), which the block shows.
    const window = timeWindow(params, { periods: PERIODS, points: 300, maxRange: "90d" });
    const rows = [];
    for (let ts = window.from; ts < window.to; ts += window.periodMs) {
      const day = (ts % DAY_MS) / DAY_MS;
      rows.push({
        t: new Date(ts + window.shiftMs).toISOString(),
        wave: Math.round((Math.sin(day * 2 * Math.PI) * 40 + 50) * 10) / 10,
        trend: Math.round((Math.sin((ts / (30 * DAY_MS)) * 2 * Math.PI) * 20 + 50) * 10) / 10,
      });
    }
    // Fresh for one period, at most an hour: the app asks again while the block is on screen.
    return { rows, maxAge: Math.min(window.periodMs, 3_600_000) / 1000 };
  },
});

const PLACES: { name: string; lon: number; lat: number }[] = [
  { name: "Helsinki", lon: 24.94, lat: 60.17 },
  { name: "Tallinn", lon: 24.75, lat: 59.44 },
  { name: "Stockholm", lon: 18.07, lat: 59.33 },
  { name: "Riga", lon: 24.11, lat: 56.95 },
  { name: "Oslo", lon: 10.75, lat: 59.91 },
];

const places = defineDataSource({
  name: "example/places",
  kind: "geojson",
  description: "Up to five Baltic capitals as GeoJSON points.",
  params: obj({
    limit: opt(int({ minimum: 1, maximum: 5, default: 5, description: "How many." })),
  }),
  async read({ limit }) {
    return {
      geojson: {
        type: "FeatureCollection",
        features: PLACES.slice(0, limit).map((place) => ({
          type: "Feature",
          properties: { name: place.name },
          geometry: { type: "Point", coordinates: [place.lon, place.lat] },
        })),
      },
    };
  },
});

/** Each key's triad, from its root in Hz: root, major third, fifth, octave. */
const KEYS: Record<string, number> = { a: 440, c: 523.25, e: 329.63 };
const SAMPLE_RATE = 22_050;
const TUNE_SECONDS = 60;

/**
 * This process's folder for the tunes: made once, with a random name and only the server's user
 * allowed in (`mkdtemp`), so another local user cannot plant a file or a link where a tune goes.
 */
let tuneFolder: Promise<string> | undefined;

/**
 * The tune in `key` as a WAV file on this server, made once: a music-box arpeggio of the key's
 * triad, mono 16-bit. About 2.6 MB, more than a table may be, because a track is sent in byte
 * ranges, never whole.
 */
async function tuneFile(key: string): Promise<string> {
  tuneFolder ??= mkdtemp(join(tmpdir(), "oppi-example-datasource-")).catch((error: unknown) => {
    tuneFolder = undefined;
    throw error;
  });
  const dir = await tuneFolder;
  const file = join(dir, `tune-${key}.wav`);
  try {
    await access(file);
    return file;
  } catch {
    // Not made yet in this process's folder: make it.
  }
  const root = KEYS[key] ?? 440;
  const steps = [1, 1.26, 1.498, 2, 1.498, 1.26];
  const noteSeconds = 0.5;
  const samples = SAMPLE_RATE * TUNE_SECONDS;
  const wav = Buffer.alloc(44 + samples * 2);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(36 + samples * 2, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20); // PCM
  wav.writeUInt16LE(1, 22); // mono
  wav.writeUInt32LE(SAMPLE_RATE, 24);
  wav.writeUInt32LE(SAMPLE_RATE * 2, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(samples * 2, 40);
  for (let index = 0; index < samples; index++) {
    const t = index / SAMPLE_RATE;
    const note = Math.floor(t / noteSeconds);
    const frequency = root * (steps[note % steps.length] as number);
    const sinceNote = t - note * noteSeconds;
    const envelope = Math.min(1, sinceNote / 0.01) * Math.exp(-sinceNote * 5);
    const tone =
      Math.sin(2 * Math.PI * frequency * t) + 0.3 * Math.sin(4 * Math.PI * frequency * t);
    wav.writeInt16LE(Math.round(tone * envelope * 0.25 * 32_767), 44 + index * 2);
  }
  // Written beside it, then renamed, so a read never meets half a file.
  const partial = `${file}.partial`;
  try {
    await writeFile(partial, wav);
  } catch (error) {
    // The system cleared its temporary files under a running server: a new folder next time.
    tuneFolder = undefined;
    throw error;
  }
  await rename(partial, file);
  return file;
}

const tune = defineDataSource({
  name: "example/tune",
  kind: "audio",
  description: "A made-up minute-long tune in a key, made once on this server.",
  params: obj({
    key: opt(oneOf(["a", "c", "e"], { default: "a", description: "The tune's key." })),
  }),
  async read({ key }) {
    const name = (key ?? "a").toUpperCase();
    // The file is the server's; the app hears it, and shows these words over the file's tags.
    return {
      audio: { file: await tuneFile(key ?? "a"), title: `Tune in ${name}`, artist: "Oppi example" },
      maxAge: 3600,
    };
  },
});

export default definePlugin({
  // The extension is the data sources' switch: `oppi extensions disable example-datasource`
  // hides them.
  extension: defineExtension({ name: "example-datasource" }),
  dataSources: [waves, places, tune],
});
