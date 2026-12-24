#!/usr/bin/env bun
// Development only: an isolated Pi Roam with this plugin, a slow fake model, and an HTTPS front to the plugin's gate (the
// part Tailscale plays for a real phone). `bun scripts/dev-roam.ts` runs until stopped and prints an invite.
// OPPI_ROAM_DEV_DIR and OPPI_ROAM_DEV_PORTS (Roam's, the model's, HTTPS, the gate's) let copies run side by side;
// OPPI_ROAM_DEV_PLUGIN is a copy of this plugin to install in its place (`dev-inbox.ts` changes it);
// OPPI_ROAM_DEV_RELEASE is an unpacked Pi Roam release (`node/`, `node_modules/`) to run instead of npm's.
import { X509Certificate, createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import { createServer as createTlsServer } from "node:tls";
import { $ } from "bun";
import { invite } from "./dev-desktop.ts";

const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
const plugin = process.env.OPPI_ROAM_DEV_PLUGIN ?? join(import.meta.dir, "..");
// The Pi Roam this plugin is built against, not the one installed on this machine. A copy of its own: Pi Roam refuses a
// plugin folder it lies in itself, as it does in this plugin's `node_modules`.
const { devDependencies } = await Bun.file(join(plugin, "package.json")).json();
const release = process.env.OPPI_ROAM_DEV_RELEASE;
const node = release ? join(release, "node/bin/node") : "node";
const pi = join(release ?? dir, "node_modules/@earendil-works/pi-roam/dist");
const roam = join(pi, "pi-roam.js");
const [roamPort, modelPort, tlsPort, gatePort] = (process.env.OPPI_ROAM_DEV_PORTS ?? "18799,18999,18443,18798").split(",").map(Number) as [number, number, number, number];
mkdirSync(join(dir, "pi"), { recursive: true, mode: 0o700 });
chmodSync(dir, 0o700);
if (!release)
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
// OPPI_ROAM_DEV_FRESH: no address yet, as for somebody who just installed the plugin: the page Oppi in Pi's Settings is to
// find it out. Only the port stands in the file, for others may use the common one here.
const fresh = process.env.OPPI_ROAM_DEV_FRESH !== undefined;
// OPPI_ROAM_DEV_URL: a real address that leads to the plugin (Tailscale), instead of the front below.
const url = process.env.OPPI_ROAM_DEV_URL;
writeFileSync(join(dir, "pi", "oppi.mobile.json"), JSON.stringify(fresh ? { port: gatePort } : { port: gatePort, pages: true, ...(url ? { url } : { url: `https://localhost:${tlsPort}`, tlsCertFingerprint: pin }) }));

/** OPPI_ROAM_DEV_SCRIPT: a JSON file, read at each request, of what the model does when it is told those words. */
type Scripted = { readonly code?: string; readonly answer: string; /** Its provider refuses instead, with these words. */ readonly error?: string };
const scripted = (said: string): Scripted | undefined => {
  const file = process.env.OPPI_ROAM_DEV_SCRIPT;
  const script = file ? (JSON.parse(readFileSync(file, "utf8")) as Record<string, Scripted>) : {};
  return script[Object.keys(script).find((words) => said.includes(words)) ?? ""];
};
const textOf = (content: unknown) => (Array.isArray(content) ? content.map((part: { text?: string }) => part.text ?? "").join("") : String(content ?? "")).trim();

/** Answers slowly, says whether it saw a picture, calls `bash` once when asked to "run", and asks what follows "ask". */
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
    const said = textOf(last?.content);
    const script = scripted(textOf(messages.findLast(({ role }) => role === "user")?.content));
    if (script?.error) return Response.json({ error: { message: script.error, type: "invalid_request_error" } }, { status: 400 });
    const question = last?.role === "user" ? /\bask (\{.*\})/.exec(said)?.[1] : undefined;
    const code = last?.role !== "user" ? undefined : (script?.code ?? (question && `return await tools.pi__things__workspace__ask(${question})`));
    const runs = last?.role === "user" && /\brun\b/i.test(words);
    const answer = (script?.answer ?? `${seen}Here is a slow answer so you can watch it arrive, one word at a time. `.repeat(/\blong\b/i.test(words) ? 12 : 2)).split(" ");
    const encoder = new TextEncoder();
    let gone = false;
    const body = new ReadableStream({
      async start(controller) {
        const chunk = (delta: object, finish: string | null = null) =>
          !gone && controller.enqueue(encoder.encode(`data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "slow", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`));
        if (code) {
          chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${Date.now()}`, type: "function", function: { name: "codemode", arguments: JSON.stringify({ code }) } }] });
          chunk({}, "tool_calls");
        } else if (runs) {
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

// Bytes as they come, so a browser's cookies, compression and sockets reach the gate untouched.
createTlsServer({ key: readFileSync(key), cert: readFileSync(cert) }, (phone) => {
  const gate = connect(gatePort, "127.0.0.1");
  const shown = (words: RegExp) => (chunk: Buffer) => {
    const line = words.exec(chunk.subarray(0, 300).toString("latin1"));
    if (line) console.log(line[0]);
  };
  phone.on("data", shown(/^[A-Z]+ \/\S*/)).pipe(gate).on("data", shown(/^HTTP\/1.1 \d+/)).pipe(phone);
  for (const [one, other] of [[phone, gate], [gate, phone]] as const) one.on("error", () => {}).on("close", () => other.destroy());
}).listen(tlsPort, "127.0.0.1");

const data = join(dir, "pi");
// A home of its own: `--dir` moves a Pi's data, but uploads and scratch folders stay in the home's Pi folder.
mkdirSync(join(dir, "home"), { recursive: true });
const { OPPI_DATA_DIR: _data, NOTEBOOK_DIR: _notes, ...env } = process.env;
$.env({ ...Object.fromEntries(Object.entries(env).filter(([name]) => !name.startsWith("XDG_"))), HOME: join(dir, "home"), NODE_EXTRA_CA_CERTS: cert });
await $`${node} ${roam} start --dir ${data} --port ${roamPort}`.quiet();
const installed = await $`${node} ${roam} plugin list --dir ${data}`.text();
if (!installed.includes("oppi.mobile")) console.log(await $`${node} ${roam} plugin install ${plugin} --yes --dir ${data}`.nothrow().text());
else console.log(await $`${node} ${roam} apply --dir ${data}`.nothrow().text());

if (!fresh) {
  await invite();
  console.log(`invite: ${join(dir, "invite.txt")}`);
}
const problems = readFileSync(join(data, "logs", "server.log"), "utf8").match(/^.*(activation_failed|route_failed).*$/gm);
if (problems) console.log(`PROBLEMS\n${problems.slice(-3).join("\n")}`);
process.on("SIGTERM", async () => {
  await $`${node} ${roam} stop --dir ${data}`.quiet().nothrow();
  process.exit(0);
});
