import assert from "node:assert/strict";
import { createServer, type IncomingHttpHeaders, request } from "node:http";
import { type AddressInfo, connect } from "node:net";
import { it } from "node:test";
import { gatePath, makeGate } from "../phone/gate.ts";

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
      const headers = { host: "mac.example.ts.net:8443", "x-forwarded-for": "10.9.9.9, 100.1.1.1", "x-oppi-from": "10.8.8.8", "tailscale-user-login": "a@b", authorization: "Bearer at_1", cookie: "a=1" };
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
    // No cookie goes on, with pages off either.
    assert.equal(seen?.headers.cookie, undefined);
    // The address the front saw, not one the caller wrote.
    assert.equal(seen?.headers["x-oppi-from"], "100.1.1.1");
    seen = undefined;
    // Without X-Forwarded-For, falls back to the peer socket's address rather than leaving x-oppi-from empty.
    const askPlain = (path: string) =>
      new Promise<number | undefined>((resolve, reject) => {
        request({ host: "127.0.0.1", port: (gate.server.address() as AddressInfo).port, path }, (answer) => {
          answer.resume();
          resolve(answer.statusCode);
        }).on("error", reject).end();
      });
    assert.equal(await askPlain("/me"), 200);
    assert.equal((seen as { headers: IncomingHttpHeaders } | undefined)?.headers["x-oppi-from"], "127.0.0.1");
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
    assert.equal(await raw("GET /app/events/stream HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: websocket"), "");
    starting = false;
    assert.match(await raw("GET /health HTTP/1.1\r\nTrailer: x"), /^HTTP\/1.1 502/);
    assert.match(await raw("GET /health HTTP/1.1"), /ten bytes\.$/);
  } finally {
    gate.close();
    roam.close();
  }
});

it("upgrades only real WebSocket paths, forwards nothing before 101, and destroys on anything else", async () => {
  const seen: { url: string | undefined; headers: IncomingHttpHeaders }[] = [];
  const plainRoam = createServer((incoming, response) => {
    seen.push({ url: incoming.url, headers: incoming.headers });
    response.writeHead(200, { "content-length": "2" });
    response.end("ok");
  });
  plainRoam.listen(0, "127.0.0.1");
  await new Promise((resolve) => plainRoam.once("listening", resolve));
  const plainPort = (plainRoam.address() as AddressInfo).port;

  const wsSeen: { url: string | undefined; head: string; data: string }[] = [];
  let rejectStream = false;
  const wsRoam = createServer((_incoming, response) => response.writeHead(404).end()).on("upgrade", (incoming, socket, head) => {
    socket.on("error", () => {});
    const entry = { url: incoming.url, head: head.toString("utf8"), data: "" };
    wsSeen.push(entry);
    if (rejectStream) {
      socket.write("HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nno");
      socket.on("data", (chunk) => {
        entry.data += chunk.toString("utf8");
      });
      setTimeout(() => socket.destroy(), 50);
      return;
    }
    socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n");
    socket.on("data", (chunk) => {
      entry.data += chunk.toString("utf8");
      if ((entry.head + entry.data).includes("ping")) socket.end("pong");
    });
  });
  wsRoam.listen(0, "127.0.0.1");
  await new Promise((resolve) => wsRoam.once("listening", resolve));
  const wsPort = (wsRoam.address() as AddressInfo).port;

  let targetPort = plainPort;
  const gate = makeGate("/x/oppi.mobile", () => targetPort);
  gate.server.listen(0, "127.0.0.1");
  await new Promise((resolve) => gate.server.once("listening", resolve));
  const { port } = gate.server.address() as AddressInfo;

  const sendRaw = (payload: string) =>
    new Promise<string>((resolve) => {
      let got = "";
      const socket = connect(port, "127.0.0.1", () => socket.write(payload));
      socket.on("data", (chunk) => {
        got += chunk.toString("utf8");
      });
      socket.on("error", () => {});
      socket.on("close", () => resolve(got));
    });

  try {
    const smuggled = `GET /_pi-roam/internal HTTP/1.1\r\nHost: 127.0.0.1:${plainPort}\r\nCookie: injected=1\r\nConnection: close\r\n\r\n`;

    // Attack 1: upgrade on a non-WebSocket path smuggling a second HTTP request directly to Roam.
    const attack1 = await sendRaw(
      `GET /health HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n${smuggled}`,
    );
    assert.equal(attack1, "");
    assert.deepEqual(seen, []);

    // Attack 2: non-websocket Upgrade header on a real WebSocket path.
    targetPort = wsPort;
    const attack2 = await sendRaw(
      `GET /app/events/stream HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n${smuggled}`,
    );
    assert.equal(attack2, "");
    assert.equal(wsSeen.length, 0);

    // Attack 3: real WebSocket path where Roam answers non-101; early head bytes must never reach Roam.
    rejectStream = true;
    const attack3 = await sendRaw(
      `GET /app/events/stream HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n${smuggled}`,
    );
    assert.equal(attack3, "");
    assert.equal(wsSeen.length, 1);
    assert.equal(wsSeen.at(0)?.head, "");
    assert.equal(wsSeen.at(0)?.data, "");

    // Honest WebSocket upgrade on a real stream path forwards head and pipes after 101.
    rejectStream = false;
    const ok = await sendRaw(
      "GET /workspaces/w1/sessions/s1/stream HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: WebSocket\r\n\r\nping",
    );
    assert.match(ok, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
    assert.match(ok, /pong$/);
    assert.equal(wsSeen.length, 2);
    assert.equal(wsSeen.at(1)?.url, "/x/oppi.mobile/workspaces/w1/sessions/s1/stream");
    assert.equal(`${wsSeen.at(1)?.head ?? ""}${wsSeen.at(1)?.data ?? ""}`, "ping");
  } finally {
    gate.close();
    plainRoam.closeAllConnections();
    plainRoam.close();
    wsRoam.closeAllConnections();
    wsRoam.close();
  }
});
