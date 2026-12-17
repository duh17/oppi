/**
 * Facet evaluation for `PluginHost`: imports a plugin's server facet via jiti with shared host
 * module instances (`oppi/v1`, Chord, pi-durable) and records its declared extension and views.
 */
import * as chord from "@earendil-works/chord";
import * as chordContext from "@earendil-works/chord/context";
import * as chordDelta from "@earendil-works/chord/delta";
import * as chordJson from "@earendil-works/chord/json";
import * as chordWatch from "@earendil-works/chord/watch";
import type { Facet, FacetHost, FacetSelf } from "@earendil-works/chord";
import * as piAi from "@earendil-works/pi-ai";
import * as piDurable from "@earendil-works/pi-durable";
import type { Extension } from "@earendil-works/pi-durable";
import * as piDurableEnv from "@earendil-works/pi-durable/env";
import * as piDurableEnvNode from "@earendil-works/pi-durable/env/node";
import * as piDurableTools from "@earendil-works/pi-durable/tools";
import * as piSchema from "@earendil-works/pi-schema";
import { createJiti } from "jiti";
import * as oppiV1 from "./oppi-v1.js";
import { Extensions } from "./oppi-v1.js";
import * as oppiV1Schema from "./oppi-v1-schema.js";
import { pluginCommands } from "./plugin-commands.js";
import { Views } from "./plugin-views.js";
import {
  pluginRuntimes,
  pluginSelection,
  type PluginExtensionSelection,
  type PluginRuntime,
} from "./plugin-runtimes.js";
import { DataSources } from "./sources.js";

/**
 * The modules plugin code shares with the server, one instance each (upstream's host packages):
 * a second pi-durable would make a plugin's documents and tasks unknown to the Harness.
 */
const HOST_MODULES: Record<string, unknown> = {
  "oppi/v1": oppiV1,
  "oppi/v1/schema": oppiV1Schema,
  "@earendil-works/pi-durable": piDurable,
  "@earendil-works/pi-durable/env": piDurableEnv,
  "@earendil-works/pi-durable/env/node": piDurableEnvNode,
  "@earendil-works/pi-durable/tools": piDurableTools,
  "@earendil-works/chord": chord,
  "@earendil-works/chord/context": chordContext,
  "@earendil-works/chord/delta": chordDelta,
  "@earendil-works/chord/json": chordJson,
  "@earendil-works/chord/watch": chordWatch,
  "@earendil-works/pi-ai": piAi,
  "@earendil-works/pi-schema": piSchema,
};

/**
 * Import a facet with a fresh jiti (no module cache, so a reload re-reads the facet and every file
 * it imports) and check its default export is a facet.
 */
export async function evaluateFacet(file: string): Promise<Facet<chord.Principal>> {
  const jiti = createJiti(import.meta.url, {
    moduleCache: false,
    tryNative: false,
    virtualModules: HOST_MODULES,
  });
  const facet: unknown = await jiti.import(file, { default: true });
  if (
    typeof facet !== "object" ||
    facet === null ||
    typeof (facet as Facet<chord.Principal>).setup !== "function"
  )
    throw new Error("The default export must be definePlugin(…) or defineFacet(…) from oppi/v1");
  return facet as Facet<chord.Principal>;
}

/**
 * The extension a facet contributes to `Extensions`, and its views as contributed, from running
 * its setup against a recorder (Chord runs it again when it loads the plugin; a setup only
 * declares). A facet may contribute to other registries only (its views); it then has no
 * extension. Throws when the setup throws, contributes nothing, or contributes an invalid
 * extension.
 */
export function contributionOf(facet: Facet<chord.Principal>): {
  extension?: Extension;
  runtimes: readonly PluginRuntime[];
  selection: PluginExtensionSelection;
  views: unknown;
} {
  let contributed: unknown;
  let views: unknown;
  let contributes = false;
  let contributesSource = false;
  const host: FacetHost = {
    serve: () => undefined,
    references: () => ({
      value: [],
      watch: () => Promise.reject(new Error("Not available while recording")),
    }),
    principalKey: () => {
      throw new Error("Not available while recording");
    },
  };
  const self: FacetSelf = {
    contribute: (registry, value) => {
      contributes = true;
      if (registry.name === Extensions.name) contributed = value;
      if (registry.name === DataSources.name) contributesSource = true;
      if (registry.name === Views.name) views = value;
    },
  };
  facet.setup(host, self);
  if (contributed === undefined) {
    if (!contributes) throw new Error("The facet contributes nothing");
    // A data source follows its extension's switch: without one it could never be turned off.
    if (contributesSource)
      throw new Error(
        "A plugin that contributes a data source must contribute its extension too (defineExtension), so it can be turned off",
      );
    return { runtimes: [], selection: "default", views };
  }
  const problem = notAnExtension(contributed);
  if (problem)
    throw new Error(`Its contribution is not a durable extension (defineExtension): ${problem}`);
  const extension = contributed as Extension & {
    runtimes?: unknown;
    selection?: unknown;
    commands?: unknown;
  };
  pluginCommands(extension.commands);
  return {
    extension,
    runtimes: pluginRuntimes(extension.runtimes),
    selection: pluginSelection(extension.selection),
    views,
  };
}

function notAnExtension(value: unknown): string | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return "not an object";
  const record = value as Record<string, unknown>;
  if (typeof record.name !== "string" || !record.name.trim()) return "it has no name";
  for (const key of [
    "tools",
    "sections",
    "hooks",
    "wraps",
    "tasks",
    "surfaces",
    "commands",
  ] as const)
    if (record[key] !== undefined && !Array.isArray(record[key]))
      return `its \`${key}\` is not an array`;
  if (record.onUIRequest !== undefined && typeof record.onUIRequest !== "function")
    return "its `onUIRequest` is not a function";
  return undefined;
}
