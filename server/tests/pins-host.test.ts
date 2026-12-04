import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { PinsService, pinsHost } from "../src/pins-service.js";
import type { RouteContext } from "../src/routes/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

// `oppiHost().pins()`: the server's one flat list as a built-in reads and changes it, with every
// change told to its watchers and to the app event, wherever it came from.

function pinsOf() {
  const dataDir = makeTempDir("oppi-pins-host-data-");
  const home = makeTempDir("oppi-pins-host-home-");
  for (const name of ["a", "b", "c", "d"]) writeFileSync(join(home, `${name}.md`), name);
  const events: number[] = [];
  const service = new PinsService({
    storage: {
      getDataDir: () => dataDir,
      getWorkspace: (id: string) =>
        id === "ws-1" ? { id, name: "Oppi", runtime: "host" } : undefined,
      getSession: (id: string) => (id === "sess-1" ? { id, name: "Lead" } : undefined),
    } as unknown as RouteContext["storage"],
    homeDir: home,
    changed: (revision) => events.push(revision),
  });
  return { service, host: pinsHost(service), events };
}

const file = (name: string) => ({
  target: { kind: "file", origin: "host", path: `~/${name}.md`, line: null },
});

describe("oppiHost().pins()", () => {
  it("lists each pin with its status and the names its route reads by", async () => {
    const { service, host } = pinsOf();
    await service.add(file("a"));
    await service.add({ target: { kind: "session", id: "sess-1" } });
    await service
      .add({ target: { kind: "file", origin: "host", path: "~/gone.md", line: null } })
      .catch(() => undefined);
    await service.add({ target: { kind: "sessions", workspace: "ws-1" } });
    const { pins } = await host.list();
    expect(pins.map((pin) => [pin.target.kind, pin.status, pin.names])).toEqual([
      ["file", "ok", {}],
      ["session", "ok", { session: "Lead" }],
      ["sessions", "ok", { workspace: "Oppi" }],
    ]);
  });

  it("reorders the pins it names in the places they held, removes and renames, telling each watcher once", async () => {
    const { service, host, events } = pinsOf();
    const ids: string[] = [];
    for (const name of ["a", "b", "c", "d"]) ids.push((await service.add(file(name))).pinId);
    const [a, b, c, d] = ids as [string, string, string, string];
    const heard: number[] = [];
    const stop = host.watch(() => heard.push(1));

    // d and b swap; a and c keep their places. An unknown id is left out.
    await host.reorder([d, "pin_unknown", b]);
    expect((await host.list()).pins.map((pin) => pin.id)).toEqual([a, d, c, b]);
    await host.rename(c, "  Charlie ");
    await expect(host.rename(a, "x".repeat(200))).rejects.toThrow(/at most/);
    await host.remove(a);
    // Nothing changes: nothing is told.
    await host.remove(a);
    await host.reorder([d, b]);
    expect((await host.list()).pins.map((pin) => [pin.id, pin.label])).toEqual([
      [d, undefined],
      [c, "Charlie"],
      [b, undefined],
    ]);
    // A change through the routes (`oppi pin`, another device) is told too.
    await service.rename(c, undefined);
    expect(heard).toHaveLength(4);
    expect(events).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);
    stop();
    await host.remove(c);
    expect(heard).toHaveLength(4);
  });
});
