/**
 * Feature switches: whether each larger feature exists on this server, for every device that uses
 * it. Plain Pi (chat, sessions and files) has no switch. Stored as `features` in `config.json`,
 * where an absent key is its default: on, so an older config and an older app see every feature,
 * except an opt-in feature that adds a footprint of its own (`OFF_BY_DEFAULT`). Listed whole in
 * `/server/info` and `GET /server/features`.
 *
 * Readers: the app hides an off feature's entry points (sidebar, pane launcher, chat bar, links);
 * the server stops loading MCP tools into new sessions while `mcp` is off, lists a plugin
 * sidebar entry only while its feature is on (`plugin-screens.ts`, `screens-stream.ts`), and
 * binds the RTMP ingest only while `liveStreams` is on (`live-streams/live-streams.ts`).
 */
import type { ServerConfig, ServerFeature } from "./types.js";
import { isRecord } from "./json-shape.js";

/** Every switch, in the order Server Settings lists them. */
export const SERVER_FEATURES = [
  "agents",
  "schedules",
  "skills",
  "extensions",
  "mcp",
  "terminal",
  "rex",
  "herdr",
  "browserPane",
  "liveStreams",
] as const satisfies readonly ServerFeature[];

/** Opt-in switches: off until the owner turns them on. Live Streams opens a loopback listener. */
const OFF_BY_DEFAULT: ReadonlySet<ServerFeature> = new Set<ServerFeature>(["liveStreams"]);

// A feature added to the type but not to the list fails here.
type Unlisted = Exclude<ServerFeature, (typeof SERVER_FEATURES)[number]>;
const everyFeatureListed: [Unlisted] extends [never] ? true : never = true;
void everyFeatureListed;

export type ServerFeatureSwitches = Record<ServerFeature, boolean>;
export type ServerFeaturePatch = Partial<ServerFeatureSwitches>;

function every(on: boolean): ServerFeatureSwitches {
  return Object.fromEntries(
    SERVER_FEATURES.map((feature) => [feature, on]),
  ) as ServerFeatureSwitches;
}

/** Named sets of switches: `all` turns every feature on, `plainPi` every feature off. */
export const SERVER_FEATURE_PRESETS = {
  all: every(true),
  plainPi: every(false),
} as const satisfies Record<string, ServerFeatureSwitches>;

/** Every switch as a new server has it: on, except the opt-in ones. */
export const SERVER_FEATURE_DEFAULTS: Readonly<ServerFeatureSwitches> = Object.fromEntries(
  SERVER_FEATURES.map((feature) => [feature, !OFF_BY_DEFAULT.has(feature)]),
) as ServerFeatureSwitches;

/**
 * Switches an earlier server had, skipped wherever switches are read, even strictly, so an older
 * config file or app still saves: `godotPane` switched the removed Godot pane.
 */
const RETIRED_FEATURES: ReadonlySet<string> = new Set(["godotPane"]);

export function isServerFeature(value: unknown): value is ServerFeature {
  return typeof value === "string" && (SERVER_FEATURES as readonly string[]).includes(value);
}

/** Every switch as the server applies it: what is saved, and its default for the rest. */
export function serverFeatures(config: Pick<ServerConfig, "features">): ServerFeatureSwitches {
  return Object.fromEntries(
    SERVER_FEATURES.map((feature) => [feature, featureOn(config, feature)]),
  ) as ServerFeatureSwitches;
}

export function featureOn(config: Pick<ServerConfig, "features">, feature: ServerFeature): boolean {
  return config.features?.[feature] ?? SERVER_FEATURE_DEFAULTS[feature];
}

/**
 * `value` as switches to save: an object of feature names to booleans. Returns the reason when it
 * is not one. `unknown: "drop"` skips names this server does not have (a config file a newer
 * server wrote); `"refuse"` reports the first. A retired switch is skipped either way.
 */
export function parseFeaturePatch(
  value: unknown,
  unknown: "drop" | "refuse",
): ServerFeaturePatch | string {
  if (!isRecord(value)) return "expected an object of feature switches";
  const patch: ServerFeaturePatch = {};
  for (const [key, on] of Object.entries(value)) {
    if (RETIRED_FEATURES.has(key)) continue;
    if (!isServerFeature(key)) {
      if (unknown === "refuse") {
        return `unknown feature ${JSON.stringify(key)}; features are ${SERVER_FEATURES.join(", ")}`;
      }
      continue;
    }
    if (typeof on !== "boolean") return `${key}: expected true or false`;
    patch[key] = on;
  }
  return patch;
}
