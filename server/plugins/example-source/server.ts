/**
 * Example plugin: two live-document sources.
 *
 * - `example/waves` answers rows: a made-up daily wave over the `range` a document asks for, one
 *   row per `period`, laid over now by `shift`. It reads no file and no service, so its rows are
 *   the same on every server, and it shows `timeWindow` turning `range`, `period` and `shift`
 *   into the window to read.
 * - `example/places` answers a map: up to `limit` points as GeoJSON.
 *
 * A document charts them with `"data": {"url": "source:example/waves.csv?range=7d"}` and embeds
 * the map with `![](source:example/places.geojson)`. It ships off. Turn it on with
 * `oppi extensions enable example-source`; see README.md and docs/extensions/sources.md.
 */
import {
  defineExtension,
  defineFacet,
  defineDataSource,
  Extensions,
  DataSources,
  timeWindow,
} from "oppi/v1";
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

export default defineFacet((_host, self) => {
  // The extension is the sources' switch: `oppi extensions disable example-source` hides them.
  self.contribute(Extensions, defineExtension({ name: "example-source" }));
  self.contribute(DataSources, [waves, places]);
});
