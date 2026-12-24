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

/** A folder that can't be watched, as it isn't there yet, is looked at again after this. */
const AGAIN_MS = 5_000;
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
      while (!ctx.abortSignal?.aborted) {
        const woken = Promise.withResolvers<void>();
        changed = woken.resolve;
        const at = folder();
        const stop = new AbortController();
        let watched = at === undefined;
        try {
          // Watched before it is read: a change in between is seen.
          if (at !== undefined) {
            const watcher = watch(await realpath(at), { recursive: true, signal: stop.signal }, () => woken.resolve());
            watcher.on("error", () => woken.resolve());
            watched = true;
          }
        } catch {
          // Not there, or not readable: `read` says so.
        }
        try {
          const last = await read();
          if (last.revision !== saved.value.last?.revision) saved.set({ last, read, picture });
          await Promise.race([woken.promise, sleep(watched ? 2 ** 30 : AGAIN_MS, ctx)]);
          await sleep(SETTLE_MS, ctx);
        } catch (error) {
          if (ctx.abortSignal?.aborted) return;
          reportError("agents: reading the folder", error, ctx);
          await sleep(AGAIN_MS, ctx);
        } finally {
          stop.abort();
        }
      }
    });
  });
}
