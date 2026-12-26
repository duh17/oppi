// The agents as their files say now, for the rest of the server. A start reads them anew; what is kept here is for those
// who wait for a change: an open page, and a session that is told whom it may start.

import { watch } from "node:fs";
import { realpath } from "node:fs/promises";
import { contribute, type FacetHost, type FacetSelf, obj, opt, type PiRoamPrincipal, type RegistryTable, reportError, sleep, str } from "@earendil-works/pi-roam/v1";
import { ConfigFiles, configFile, defineConfigFile } from "@earendil-works/pi-roam/v1/server";
import type { Picture } from "./contract.ts";
import { fullPath, type Read, readFolder } from "./folder.ts";
import { pictureIn } from "./pictures.ts";
import { agentsPlugin } from "./plugin.ts";

const REPORTER = agentsPlugin.id("folder");
/** `oppi.agents.json`: `{ "folder": "/full/path" }`. */
const AgentsFile = defineConfigFile({ name: "oppi.agents.json", format: "jsonc", schema: obj({ folder: opt(str({ min: 1, max: 4_096 })) }), display: { "/folder": "value" }, reporters: [REPORTER] });

export type SavedAgents = {
  /** Undefined until they were read once. */
  readonly last: Read | undefined;
  readonly read: () => Promise<Read>;
  readonly picture: (file: string) => Promise<Picture | string>;
};
export const Saved = agentsPlugin.registry<SavedAgents, SavedAgents | undefined>("saved", { version: 1 });

/**
 * A folder that can't be watched, as it isn't there yet, is looked at again after this. So is one that has just changed:
 * macOS loses what happens while a process makes a watcher, whichever folder that is for, and never tells of it.
 */
const AGAIN_MS = 5_000;
/** One that is watched and didn't change is looked at again after this, for the same reason. */
const QUIET_MS = 60_000;
/** Several files are often written one after the other. */
const SETTLE_MS = 200;

export function serveSaved(host: FacetHost<PiRoamPrincipal>, facet: FacetSelf): void {
  facet.contribute(ConfigFiles, [AgentsFile]);
  host.serve(Saved, { compose: (table: RegistryTable<SavedAgents>) => table[0]?.value });
  contribute(host, REPORTER, (own) => {
    const file = configFile(own, AgentsFile);
    const settings = own.follow(file.attach);
    const folder = () => {
      const layer = settings.value.layers.pi;
      return fullPath(layer.kind === "read" ? layer.value.folder : undefined);
    };
    const read = () => readFolder(folder());
    const picture = async (name: string) => {
      const at = folder();
      return at === undefined ? "no folder of agents is set" : pictureIn(at, name);
    };
    const saved = own.writable<SavedAgents>({ last: undefined, read, picture });
    own.contribute(Saved, saved);
    let changed = () => {};
    own.on(settings, ({ value }) => {
      const { pi } = value.layers;
      const wrong = pi.kind === "read" && pi.value.folder !== undefined && fullPath(pi.value.folder) === undefined;
      file.report({ generation: value.generation, reporter: REPORTER, entries: wrong ? [{ at: "/folder", status: "not-applied", text: "The folder needs a full path." }] : [] });
      changed();
    });
    own.onLive(async (ctx) => {
      // One watcher for as long as the folder stays: each new one is a moment in which a change can get lost.
      let watcher: { readonly at: string; readonly stop: AbortController } | undefined;
      const unwatch = () => {
        watcher?.stop.abort();
        watcher = undefined;
      };
      while (!ctx.abortSignal?.aborted) {
        const woken = Promise.withResolvers<void>();
        changed = woken.resolve;
        const folderNow = folder();
        try {
          // Watched before it is read: a change in between is seen.
          const at = folderNow === undefined ? undefined : await realpath(folderNow);
          if (at !== watcher?.at) unwatch();
          if (at !== undefined && watcher === undefined) {
            const stop = new AbortController();
            watch(at, { recursive: true, signal: stop.signal }, () => changed()).on("error", () => {
              if (watcher?.stop === stop) unwatch();
              changed();
            });
            watcher = { at, stop };
          }
        } catch {
          // Not there, or not readable: `read` says so.
          unwatch();
        }
        try {
          const last = await read();
          const same = last.revision === saved.value.last?.revision;
          if (!same) saved.set({ last, read, picture });
          await Promise.race([woken.promise, sleep(folderNow === undefined ? 2 ** 30 : same && watcher !== undefined ? QUIET_MS : AGAIN_MS, ctx)]);
          await sleep(SETTLE_MS, ctx);
        } catch (error) {
          if (ctx.abortSignal?.aborted) break;
          reportError("agents: reading the folder", error, ctx);
          await sleep(AGAIN_MS, ctx).catch(() => {});
        }
      }
      unwatch();
    });
  });
}
