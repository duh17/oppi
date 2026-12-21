import assert from "node:assert/strict";
import { createServer, type IncomingHttpHeaders, request } from "node:http";
import { type AddressInfo, connect } from "node:net";
import { it } from "node:test";
import { gatePath, makeGate } from "../gate.ts";

it("passes plain paths below the plugin, and refuses every way out", () => {
  for (const path of ["/", "/health", "/workspaces/", "/a/b?next=/../x", "/files/a..b/.env", "/a%20b"])
    assert.equal(gatePath(path, "/x/oppi.mobile"), `/x/oppi.mobile${path}`);
  const out = ["/..", "/../../", "/a/../b", "/%2e%2e/x", "/.%2E/x", "/./x", "/..%2f..%2fx", "/a%2Fb", "/..\\x", "/%5c..", "//x", "/a//b", "http://other/x", "*", "", undefined];
  for (const path of out) assert.equal(gatePath(path, "/x/oppi.mobile"), undefined, String(path));
});

it("shows Roam a loopback request, without what the front added", async () => {
  let seen: { url: string | undefined; headers: IncomingHttpHeaders } | undefined;
  const roam = createServer((incoming, response) => {
    seen = { url: incoming.url, headers: incoming.headers };
    response.end("ok");
  }).listen(0, "127.0.0.1");
  await new Promise((resolve) => roam.once("listening", resolve));
  const { port } = roam.address() as AddressInfo;
  const gate = makeGate("/x/oppi.mobile", () => port);
  gate.server.listen(0, "127.0.0.1");
  await new Promise((resolve) => gate.server.once("listening", resolve));
  const ask = (path: string) =>
    new Promise<number | undefined>((resolve, reject) => {
      const headers = { host: "mac.example.ts.net:8443", "x-forwarded-for": "100.1.1.1", "tailscale-user-login": "a@b", authorization: "Bearer at_1" };
      request({ host: "127.0.0.1", port: (gate.server.address() as AddressInfo).port, path, headers }, (answer) => {
        answer.resume();
        resolve(answer.statusCode);
      }).on("error", reject).end();
    });
  try {
    assert.equal(await ask("/me"), 200);
    assert.equal(seen?.url, "/x/oppi.mobile/me");
    assert.deepEqual([seen?.headers.host, seen?.headers["x-forwarded-for"], seen?.headers["tailscale-user-login"]], [`127.0.0.1:${port}`, undefined, undefined]);
    assert.equal(seen?.headers.authorization, "Bearer at_1");
    seen = undefined;
    assert.equal(await ask("/../../_pi-roam/sign-in/link/"), 400);
    assert.equal(seen, undefined);
  } finally {
    gate.close();
    roam.close();
  }
});

it("answers instead of throwing: Roam still starting, a header Node refuses, an answer cut short", async () => {
  const roam = createServer((_incoming, response) => {
    response.writeHead(200, { "content-length": "100" });
    response.write("ten bytes.");
    setTimeout(() => response.destroy(), 20);
  }).listen(0, "127.0.0.1");
  await new Promise((resolve) => roam.once("listening", resolve));
  let starting = true;
  const gate = makeGate("/x/oppi.mobile", () => {
    if (starting) throw new Error("not listening yet");
    return (roam.address() as AddressInfo).port;
  });
  gate.server.listen(0, "127.0.0.1");
  await new Promise((resolve) => gate.server.once("listening", resolve));
  const { port } = gate.server.address() as AddressInfo;
  /** What the gate sends for `head`, once it closes. */
  const raw = (head: string) =>
    new Promise<string>((resolve) => {
      let got = "";
      const end = head.includes("Upgrade") ? "" : "Connection: close\r\n";
      const socket = connect(port, "127.0.0.1", () => socket.write(`${head}\r\nHost: x\r\n${end}\r\n`));
      socket.on("data", (data) => {
        got += data;
      });
      socket.on("error", () => {});
      socket.on("close", () => resolve(got));
    });
  try {
    assert.match(await raw("GET /health HTTP/1.1"), /^HTTP\/1.1 502/);
    assert.equal(await raw("GET /s HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: websocket"), "");
    starting = false;
    assert.match(await raw("GET /health HTTP/1.1\r\nTrailer: x"), /^HTTP\/1.1 502/);
    assert.match(await raw("GET /health HTTP/1.1"), /ten bytes\.$/);
  } finally {
    gate.close();
    roam.close();
  }
});
