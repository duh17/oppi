#!/usr/bin/env bun
// Development only: an isolated Pi Roam with this plugin, a slow fake model, and an HTTPS front to the plugin's gate (the
// part Tailscale plays for a real phone). `bun scripts/dev-roam.ts` runs until stopped and prints an invite.
import { X509Certificate, createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { $ } from "bun";

const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
const plugin = join(import.meta.dir, "..");
// The Pi Roam this plugin is built against, not the one installed on this machine. A copy of its own: Pi Roam refuses a
// plugin folder it lies in itself, as it does in this plugin's `node_modules`.
const { devDependencies } = await Bun.file(join(plugin, "package.json")).json();
const pi = join(dir, "node_modules/@earendil-works/pi-roam/dist");
const roam = join(pi, "pi-roam.js");
const [roamPort, modelPort, tlsPort, gatePort] = [18799, 18999, 18443, 18798];
mkdirSync(join(dir, "pi"), { recursive: true, mode: 0o700 });
chmodSync(dir, 0o700);
await $`npm install --prefix ${dir} --ignore-scripts --no-audit --no-fund @earendil-works/pi-roam@${devDependencies["@earendil-works/pi-roam"]}`.quiet();

const key = join(dir, "key.pem");
const cert = join(dir, "cert.pem");
if (!existsSync(cert))
  await $`openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ${key} -out ${cert} -days 30 -subj /CN=localhost -addext subjectAltName=DNS:localhost -addext extendedKeyUsage=serverAuth`.quiet();
const pin = `sha256:${createHash("sha256").update(new X509Certificate(readFileSync(cert)).raw).digest("base64url")}`;

writeFileSync(
  join(dir, "pi", "models.json"),
  JSON.stringify({
    providers: {
      fake: {
        baseUrl: `http://127.0.0.1:${modelPort}/v1`,
        api: "openai-completions",
        apiKey: "x",
        models: [{ id: "slow", name: "Slow", input: ["text", "image"], contextWindow: 100000, maxTokens: 4000 }],
      },
    },
  }),
);
// OPPI_ROAM_DEV_URL: a real address that leads to the plugin (Tailscale), instead of the front below.
const url = process.env.OPPI_ROAM_DEV_URL;
writeFileSync(join(dir, "pi", "oppi.mobile.json"), JSON.stringify({ port: gatePort, ...(url ? { url } : { url: `https://localhost:${tlsPort}`, tlsCertFingerprint: pin }) }));

/** Answers slowly, says whether it saw a picture, and calls `bash` once when asked to "run". */
Bun.serve({
  port: modelPort,
  hostname: "127.0.0.1",
  idleTimeout: 120,
  async fetch(request) {
    const { messages = [] } = (await request.json()) as { messages?: { role: string; content: unknown }[] };
    if (process.env.OPPI_ROAM_DEV_TRACE) console.log(`model: ${JSON.stringify(messages.filter(({ role }) => role !== "system").map(({ role, content }) => [role, content])).slice(-1500)}`);
    const last = messages.at(-1);
    const words = JSON.stringify(last?.content ?? "");
    const seen = /data:image\//.test(words) ? "I can see your picture. " : "";
    const runs = last?.role === "user" && /\brun\b/i.test(words);
    const answer = `${seen}Here is a slow answer so you can watch it arrive, one word at a time. `.repeat(/\blong\b/i.test(words) ? 12 : 2).split(" ");
    const encoder = new TextEncoder();
    let gone = false;
    const body = new ReadableStream({
      async start(controller) {
        const chunk = (delta: object, finish: string | null = null) =>
          !gone && controller.enqueue(encoder.encode(`data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "slow", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`));
        if (runs) {
          chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${Date.now()}`, type: "function", function: { name: "bash", arguments: JSON.stringify({ command: "echo hello from Pi Roam; seq 1 5" }) } }] });
          chunk({}, "tool_calls");
        } else {
          for (const word of answer) {
            if (gone) return;
            chunk({ role: "assistant", content: `${word} ` });
            await Bun.sleep(120);
          }
          chunk({}, "stop");
        }
        if (!gone) controller.enqueue(encoder.encode("data: [DONE]\n\n")), controller.close();
      },
      cancel: () => void (gone = true),
    });
    return new Response(body, { headers: { "content-type": "text/event-stream" } });
  },
});

type Upstream = { up: WebSocket; waiting: (string | Buffer)[] };
Bun.serve<Upstream>({
  port: tlsPort,
  hostname: "127.0.0.1",
  tls: { key: readFileSync(key), cert: readFileSync(cert) },
  async fetch(request, server) {
    const at = new URL(request.url);
    const target = `127.0.0.1:${gatePort}${at.pathname}${at.search}`;
    const headers = new Headers(request.headers);
    headers.delete("host");
    if (request.headers.get("upgrade") === "websocket") {
      const up = new WebSocket(`ws://${target}`, { headers: { authorization: headers.get("authorization") ?? "" } } as never);
      return server.upgrade(request, { data: { up, waiting: [] } }) ? undefined : new Response(null, { status: 400 });
    }
    const answer = await fetch(`http://${target}`, { method: request.method, headers, body: request.body, redirect: "manual" });
    console.log(`${answer.status} ${request.method} ${at.pathname}${at.search}`);
    return answer;
  },
  websocket: {
    maxPayloadLength: 16 * 1024 * 1024,
    open(socket) {
      const { up, waiting } = socket.data;
      console.log("socket open");
      up.onopen = () => waiting.splice(0).forEach((message) => up.send(message));
      up.onmessage = ({ data }) => void socket.send(data as string);
      up.onclose = ({ code, reason }) => (console.log(`socket closed ${code} ${reason}`), socket.close(code === 1006 || code === 1005 ? 1011 : code, reason));
    },
    message(socket, message) {
      if (process.env.OPPI_ROAM_DEV_TRACE) console.log(`> ${String(message).slice(0, 300)}`);
      const { up, waiting } = socket.data;
      if (up.readyState === WebSocket.OPEN) up.send(message);
      else waiting.push(message as string);
    },
    close: (socket) => socket.data.up.close(),
  },
});

const data = join(dir, "pi");
// A home of its own: `--dir` moves a Pi's data, but uploads and scratch folders stay in the home's Pi folder.
mkdirSync(join(dir, "home"), { recursive: true });
$.env({ ...process.env, HOME: join(dir, "home") });
await $`node ${roam} start --dir ${data} --port ${roamPort}`.quiet();
const installed = await $`node ${roam} plugin list --dir ${data}`.text();
if (!installed.includes("oppi.mobile")) console.log(await $`node ${roam} plugin install ${plugin} --yes --dir ${data}`.nothrow().text());
else console.log(await $`node ${roam} apply --dir ${data}`.nothrow().text());

const { askServer } = (await import(join(pi, "src/local-socket.js"))) as { askServer(dir: string, request: object, ms: number): Promise<{ answer?: { value?: { url: string } } }> };
const reply = await askServer(data, { kind: "command", name: "oppi-pair" }, 5000);
if (!reply.answer?.value?.url) throw new Error(`no invite: ${JSON.stringify(reply)}`);
writeFileSync(join(dir, "invite.txt"), reply.answer.value.url, { mode: 0o600 });
console.log(`invite: ${join(dir, "invite.txt")}`);
const problems = readFileSync(join(data, "logs", "server.log"), "utf8").match(/^.*(activation_failed|route_failed).*$/gm);
if (problems) console.log(`PROBLEMS\n${problems.slice(-3).join("\n")}`);
process.on("SIGTERM", async () => {
  await $`node ${roam} stop --dir ${data}`.quiet().nothrow();
  process.exit(0);
});
