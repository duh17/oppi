import { createServer } from "node:http";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { stripVTControlCharacters } from "node:util";
import { afterEach, describe, expect, it } from "vitest";
import { runCli } from "../src/cli/runner.js";
import { ConfigStore } from "../src/storage/config-store.js";
import type { LiveStreamCreateResponse } from "../src/types.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";

// `oppi stream add` against a local API that answers as the server does: what it tells an agent
// about watching the stream it added, in words and in `--json`.

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

const CREATED: LiveStreamCreateResponse = {
  stream: {
    name: "blender",
    live: false,
    paused: false,
    viewers: 0,
    url: "rtmp://127.0.0.1:1935/live/blender-test-key",
    createdAt: 1,
    readers: 0,
  },
  ingest: { enabled: true, listening: true, port: 1935 },
};

/** A data dir with owner credentials, and a local API whose stream add answers `CREATED`. */
async function serve(): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "oppi-cli-stream-"));
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({
      ...ConfigStore.getDefaultConfig(dir),
      token: "test-owner-token",
      tls: { mode: "disabled" },
    }),
  );
  const server = createServer((req, res) => {
    const added = req.method === "POST" && req.url === "/media/v1/streams";
    res.writeHead(added ? 201 : 404, { "Content-Type": "application/json" });
    res.end(JSON.stringify(added ? CREATED : { error: "Not found" }));
  });
  await listenOnLocalApiFixture(server, dir);
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
  return dir;
}

describe("oppi stream add", () => {
  it("says how to show the stream under the calling tool row, and where else it plays", async () => {
    const dataDir = await serve();
    const human = await runCli(["stream", "add", "blender"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(human.exitCode).toBe(0);
    const lines = stripVTControlCharacters(human.humanOutput).split("\n");
    expect(lines.filter((line) => line.includes("oppi stream show blender"))).toHaveLength(1);
    expect(lines.some((line) => line.includes("![blender](stream:blender)"))).toBe(true);

    const json = await runCli(["stream", "add", "blender", "--json"], {
      dataDir,
      captureHuman: true,
    });
    expect(json.exitCode).toBe(0);
    expect(json.json).toMatchObject({
      ok: true,
      data: {
        stream: { name: "blender" },
        watch: {
          link: "oppi://stream/blender",
          embed: "![blender](stream:blender)",
          show: "oppi stream show blender",
        },
      },
    });
  });
});
