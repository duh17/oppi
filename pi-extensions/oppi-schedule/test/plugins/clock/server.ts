// Development only: the schedules go by the time in `clock.json` in the Pi's data folder (`{ "now": <ms> }`), or by this
// computer's clock moved by `{ "ahead": <ms> }`.
import { readFileSync, unwatchFile, watchFile } from "node:fs";
import { join } from "node:path";
import { contribute, defineFacet, plugin } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { clockPlugin } from "./plugin.ts";

type Now = () => number;
const Clock = plugin("oppi.schedule").registry<Now, unknown>("clock", { version: 1 });

export default defineFacet((host) =>
  contribute(host, clockPlugin.id("time"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const file = () => join(runtime.value.dataDir, "clock.json");
    const read = (): Now => {
      try {
        const { now, ahead = 0 } = JSON.parse(readFileSync(file(), "utf8"));
        return () => now ?? Date.now() + ahead;
      } catch {
        return Date.now;
      }
    };
    const time = own.writable<Now>(() => read()());
    own.contribute(Clock, time);
    own.open(
      async () => {
        time.set(read());
        const at = file();
        watchFile(at, { interval: 100 }, () => {
          try {
            time.set(read());
          } catch {
            // Written while Roam stops: this one has ended.
          }
        });
        return at;
      },
      (at) => unwatchFile(at),
    );
  }),
);
