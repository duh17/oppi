import assert from "node:assert/strict";
import { createServer, type Server } from "node:net";
import { after, before, it } from "node:test";
import { freePort, openGate } from "./port.ts";
import { phonePort, type Roam, roam } from "./roam.ts";

let pi: Roam;
before(async () => {
  pi = await roam();
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

it("takes another port when somebody took the one it had found free", async () => {
  const others: Server[] = [];
  const found: number[] = [];
  // Two of them, each between the look and the use.
  const pick = async () => {
    const port = await freePort();
    found.push(port);
    if (others.length < 2) {
      const other = createServer().listen(port, "127.0.0.1");
      await new Promise((resolve) => other.once("listening", resolve));
      others.push(other);
    }
    return port;
  };
  try {
    const port = await phonePort(pi.server, pick);
    assert.deepEqual([found.length, port], [3, found[2]]);
    assert.equal((await (await fetch(`http://127.0.0.1:${port}/health`)).json()).ok, true);
  } finally {
    for (const other of others) other.close();
  }
});

it("tries nothing else again, and no port for ever", async () => {
  const tried: number[] = [];
  const gate = () => ({ port: tried.at(-1)!, open: false });
  const set = async (port: number) => void tried.push(port);
  await assert.rejects(openGate(set, gate), /didn't open/);
  assert.equal(tried.length, 1);
  const taken = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => taken.once("listening", resolve));
  try {
    tried.length = 0;
    await assert.rejects(openGate(set, gate, async () => (taken.address() as { port: number }).port), /didn't open/);
    assert.equal(tried.length, 5);
  } finally {
    taken.close();
  }
});
