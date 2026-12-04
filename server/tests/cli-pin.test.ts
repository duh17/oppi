import { createServer } from "node:http";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { afterEach, describe, expect, it } from "vitest";

import { parsePinTarget } from "../src/cli/pin-target.js";
import { runCli } from "../src/cli/runner.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { PinsService } from "../src/pins-service.js";
import { createPinRoutes } from "../src/routes/pins.js";
import type { RouteContext } from "../src/routes/types.js";
import { ConfigStore } from "../src/storage/config-store.js";
import { PinsStore } from "../src/storage/pins-store.js";
import type { PinsResponse } from "../src/types.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";
import { makeTempDir } from "./harness/temp-dir.js";

// `oppi pin` against the real `/pins` routes on a local API socket: what reaches the list, how a
// change survives another device's write, and which route each kind of target becomes.

const cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

/**
 * A data dir with owner credentials and a home folder, served by `createPinRoutes`. Before each
 * `PUT /pins`, `beforePut` may change the list as another device would.
 */
async function serve(beforePut?: (store: PinsStore) => void) {
  const dataDir = makeTempDir("oppi-cli-pin-");
  const home = makeTempDir("oppi-cli-pin-home-");
  mkdirSync(join(home, "notes"));
  mkdirSync(join(home, "docs"));
  writeFileSync(join(home, "docs", "plan.md"), "plan");
  writeFileSync(
    join(dataDir, "config.json"),
    JSON.stringify({
      ...ConfigStore.getDefaultConfig(dataDir),
      token: "test-owner-token",
      tls: { mode: "disabled" },
    }),
  );
  const sessions = new Set(["11111111-aaaa", "22222222-bbbb"]);
  const storage = {
    getDataDir: () => dataDir,
    getWorkspace: () => undefined,
    getSession: (id: string) => (sessions.has(id) ? { id } : undefined),
  } as unknown as RouteContext["storage"];
  const service = new PinsService({ storage, homeDir: home });
  const pins = createPinRoutes(
    { storage, pins: service } as unknown as RouteContext,
    createRouteHelpers(),
  );
  const store = new PinsStore(dataDir);
  let puts = 0;
  const server = createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://localhost");
    if (url.pathname === "/sessions") {
      const prefix = url.searchParams.get("idPrefix") ?? "";
      const matching = [...sessions].filter((id) => id.startsWith(prefix)).map((id) => ({ id }));
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ sessions: matching }));
      return;
    }
    if (req.method === "PUT") {
      puts += 1;
      beforePut?.(store);
    }
    void pins({ method: req.method ?? "GET", path: url.pathname, url, req, res });
  });
  await listenOnLocalApiFixture(server, dataDir);
  cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
  // The CLI and the server share one home folder, as they do on the server's Mac.
  const realHome = process.env.HOME;
  process.env.HOME = home;
  cleanups.push(async () => {
    process.env.HOME = realHome;
  });

  const pin = async (...args: string[]) => {
    const result = await runCli(["pin", ...args, "--json"], {
      dataDir,
      cwd: home,
      captureHuman: true,
    });
    return { ...result, data: (result.json?.ok ? result.json.data : undefined) as PinsResponse };
  };
  return { home, store, pin, puts: () => puts };
}

describe("oppi pin", () => {
  it("adds each kind of target, lists it with its status, renames, moves and removes it", async () => {
    const { pin, home } = await serve();

    expect((await pin("add", "notes", "--label", "Notes")).exitCode).toBe(0);
    expect((await pin("add", "~/docs/plan.md")).exitCode).toBe(0);
    expect((await pin("add", "22222222")).exitCode).toBe(0);
    expect((await pin("add", "https://example.com/status")).exitCode).toBe(0);

    const listed = await pin("list");
    expect(listed.data.pins).toMatchObject([
      { target: { kind: "files", origin: "host", path: "~/notes" }, label: "Notes", status: "ok" },
      { target: { kind: "file", origin: "host", path: "~/docs/plan.md", line: null } },
      { target: { kind: "session", id: "22222222-bbbb" }, status: "ok" },
      { target: { kind: "browser", url: "https://example.com/status" }, status: "ok" },
    ]);
    const [notes, plan, session, page] = listed.data.pins.map((entry) => entry.id);

    // The status is the route's own: a file gone from disk reads missing.
    writeFileSync(join(home, "gone.md"), "x");
    const gone = await pin("add", "gone.md", "--label", "Gone");
    rmSync(join(home, "gone.md"));
    expect((await pin("list")).data.pins.at(-1)).toMatchObject({
      label: "Gone",
      status: "missing",
    });
    expect((await pin("remove", "Gone")).data.pins).toHaveLength(4);
    expect(gone.exitCode).toBe(0);

    // A pin is named by its label, its id, or a unique id prefix.
    expect((await pin("rename", "Notes", "Field notes")).data.pins[0]?.label).toBe("Field notes");
    const moved = await pin("move", plan!.slice(0, 10), "--to", "4");
    expect(moved.data.pins.map((entry) => entry.id)).toEqual([notes, session, page, plan]);
    expect(
      (await pin("move", "Field notes", "--to", "3")).data.pins.map((entry) => entry.id),
    ).toEqual([session, page, notes, plan]);

    const removed = await pin("remove", session!);
    expect(removed.data.pins.map((entry) => entry.id)).toEqual([page, notes, plan]);
    // Labels the change did not touch stay as they were.
    expect(removed.data.pins[1]?.label).toBe("Field notes");
  });

  it("refuses a position outside the list and a pin it cannot name, changing nothing", async () => {
    const { pin, puts } = await serve();
    await pin("add", "notes");
    await pin("add", "docs");

    const ambiguous = await pin("move", "pin_", "--to", "1");
    expect(ambiguous.json).toMatchObject({ ok: false, error: { code: "pin_ambiguous" } });
    const [first] = (await pin("list")).data.pins;
    for (const to of ["0", "3"]) {
      const result = await pin("move", first!.id, "--to", to);
      expect(result.exitCode).toBe(1);
      expect(result.json).toMatchObject({ ok: false, error: { code: "pin_position_invalid" } });
    }
    expect((await pin("remove", "nothing")).json).toMatchObject({
      ok: false,
      error: { code: "pin_not_found", status: 404 },
    });
    expect(puts()).toBe(0);
  });

  it("pins a word that names nothing on disk only when it is a session's id", async () => {
    const { pin, home } = await serve();

    // A typo, or a short word that happens to prefix a session id, is not a session.
    for (const word of ["README", "2222"]) {
      expect((await pin("add", word)).json).toMatchObject({
        ok: false,
        error: {
          code: "pin_target_invalid",
          message: `Nothing at ${join(home, word)}, and ${word} is not a session id`,
        },
      });
    }
    // A session id that names no session says both.
    expect((await pin("add", "deadbeef")).json).toMatchObject({
      ok: false,
      error: {
        code: "session_not_found",
        message: `Nothing at ${join(home, "deadbeef")}, and Session not found: deadbeef`,
      },
    });
    expect((await pin("list")).data.pins).toEqual([]);
  });

  it("reapplies a change over another device's write, and gives up after three conflicts", async () => {
    let interfere = 1;
    const { pin, store, puts } = await serve((pins) => {
      if (interfere-- > 0) pins.add({ kind: "session", id: `other-${interfere}` }, undefined);
    });
    await pin("add", "notes");
    await pin("add", "docs");
    const [notes] = store.list().pins;

    const moved = await pin("move", notes!.id, "--to", "2");
    expect(moved.exitCode).toBe(0);
    expect(puts()).toBe(2);
    // The other device's pin stays; the move applied to the list it left.
    expect(moved.data.pins.map((entry) => entry.target)).toEqual([
      { kind: "files", origin: "host", path: "~/docs" },
      { kind: "files", origin: "host", path: "~/notes" },
      { kind: "session", id: "other-0" },
    ]);

    interfere = 10;
    const before = store.list();
    const failed = await pin("remove", notes!.id);
    expect(failed.exitCode).toBe(1);
    expect(failed.json).toMatchObject({ ok: false, error: { code: "revision_conflict" } });
    expect(puts()).toBe(5);
    // Nothing of its own was written: the list holds what it held, plus the other device's pins.
    const after = store.list().pins.map((entry) => entry.id);
    expect(after.slice(0, before.pins.length)).toEqual(before.pins.map((entry) => entry.id));
    expect(after).toContain(notes!.id);
  });
});

describe("parsePinTarget", () => {
  const home = makeTempDir("oppi-pin-target-home-");
  mkdirSync(join(home, "work", "site"), { recursive: true });
  writeFileSync(join(home, "work", "site", "index.html"), "<p>");
  const cwd = join(home, "work");

  it("maps a path in the home folder to a Home file or folder, by what is on disk", () => {
    expect(parsePinTarget("site", cwd, home)).toEqual({
      route: { kind: "files", origin: "host", path: "~/work/site" },
    });
    expect(parsePinTarget("./site/index.html", cwd, home)).toEqual({
      route: { kind: "file", origin: "host", path: "~/work/site/index.html", line: null },
    });
    expect(parsePinTarget(join(home, "work/"), "/", home)).toEqual({
      route: { kind: "files", origin: "host", path: "~/work" },
    });
    expect(parsePinTarget("~", cwd, home)).toEqual({
      route: { kind: "files", origin: "host", path: null },
    });
    expect(() => parsePinTarget("/etc/hosts", cwd, home)).toThrow(/outside the home folder/);
    expect(() => parsePinTarget("./absent", cwd, home)).toThrow(/Nothing at/);
  });

  it("takes a word that names nothing on disk as a session, and a URL as a web page", () => {
    expect(parsePinTarget("1f2e3d4c", cwd, home)).toEqual({
      session: "1f2e3d4c",
      path: join(cwd, "1f2e3d4c"),
    });
    const uuid = "0198C0DE-1111-7222-8333-444455556666";
    expect(parsePinTarget(uuid, cwd, home)).toEqual({ session: uuid, path: join(cwd, uuid) });
    expect(() => parsePinTarget("cafe", cwd, home)).toThrow("cafe is not a session id");
    expect(() => parsePinTarget("site2", cwd, home)).toThrow(
      `Nothing at ${join(cwd, "site2")}, and site2 is not a session id`,
    );
    expect(parsePinTarget("https://example.com/a?b=1", cwd, home)).toEqual({
      route: { kind: "browser", url: "https://example.com/a?b=1" },
    });
  });

  it("decodes oppi:// pane links as the app pins them", () => {
    const route = (link: string) => parsePinTarget(link, cwd, home);
    expect(route("oppi://file?workspace=ws-1&path=src/a.ts#L12")).toEqual({
      route: {
        kind: "file",
        origin: "workspace",
        workspace: "ws-1",
        worktree: null,
        path: "src/a.ts",
        line: null,
      },
    });
    expect(route("oppi://files?workspace=ws-1&path=/docs/")).toEqual({
      route: { kind: "files", workspace: "ws-1", path: "docs" },
    });
    expect(route("oppi://files?host=1&path=~")).toEqual({
      route: { kind: "files", origin: "host", path: null },
    });
    expect(route("oppi://session/abc-123")).toEqual({ route: { kind: "session", id: "abc-123" } });
    expect(route("oppi://stream/sim")).toEqual({ route: { kind: "stream", name: "sim" } });
    expect(route("oppi://panel?session=s1&id=notes&page=today")).toEqual({
      route: { kind: "panel", session: "s1", workspace: null, id: "notes", page: "today" },
    });
    expect(() => route("oppi://git?workspace=ws-1")).toThrow(/Git and commit/);
    expect(() => route("oppi://session/abc?server=sha256:ff")).toThrow(/names a server/);
    expect(() => route("oppi://pins")).toThrow(/not an oppi:\/\/ pane link/);
    expect(() => route("oppi://files?workspace=ws-1&bogus=1")).toThrow(/unknownParameter/);
  });
});
