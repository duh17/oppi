#!/usr/bin/env bun
/** Isolated native two-server iOS journey. Run from the checkout with:
 * bun server/scripts/e2e-two-server.ts
 * TWO_SERVER_TEST=<E2E test class>[/<test>] picks the journey (default OfflinePairedServerE2ETests).
 * The ordinary clients/apple/scripts/e2e.sh run owns the first server; this wrapper owns only the second.
 *
 * The test reaches this wrapper through a per-run fixture file (TwoServerFixture in the E2E target):
 * the first server's port, a URL that mints a fresh invite for the second server, a URL that
 * stops it, and a URL that holds it asleep (SIGSTOP) for `?seconds=N` before it answers again. The invite is minted when the test asks for it, not up front: the run waits on a
 * machine-wide build slot and a cold build first, so an invite minted before that outlives its
 * lifetime on a busy machine and the second pairing fails with "expired or already used".
 *
 * Exit: a failed test keeps the second server's data dir (`[two-server] preserving failure data`) for
 * debugging; every other end, including SIGTERM (exit 143) and SIGINT (130), stops the test run, the
 * second server and the approver and removes the fixture, workspace and data dirs (the fixture and data dirs hold the second server's tokens).
 */
import { spawn, type ChildProcess } from "node:child_process";
import { createServer } from "node:http";
import { createServer as createTCPServer } from "node:net";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { openSync, closeSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { randomUUID } from "node:crypto";

const root = resolve(import.meta.dir, "../..");
const serverDir = join(root, "server");
const e2eScript = join(root, "clients/apple/scripts/e2e.sh");
const e2eFirewallPreflight = join(root, "clients/apple/scripts/e2e-firewall-preflight.sh");
const dataDir = await mkdtemp(join(tmpdir(), "oppi-e2e-second-"));
// /tmp, like e2e.sh's run dir: the UI test runner reads it by the path in its environment.
const fixtureDir = await mkdtemp("/tmp/oppi-e2e-two-server-");
const fixturePath = join(fixtureDir, "fixture.json");
// The second server's workspace mount: its own empty folder, like e2e.sh's. Never /tmp itself,
// where a stray `.pi/` makes every session start wait on Pi's project-trust prompt.
const workspaceDir = await mkdtemp("/tmp/oppi-e2e-two-server-workspace-");
const name = "Offline E2E";
let second: ChildProcess | undefined;
let first: ChildProcess | undefined;
let approver: ChildProcess | undefined;
let stoppedForTest = false;
// The iOS test to run against the two servers: `<class>` or `<class>/<test>`. The offline journey
// must ask the harness to stop the second, the wake journey to hold it asleep.
const testSelector = process.env.TWO_SERVER_TEST ?? "OfflinePairedServerE2ETests";
const requiredControl = ({ OfflinePairedServerE2ETests: "stop", ServerWakeE2ETests: "sleep" } as Record<string, string>)[testSelector.split("/")[0]];
const controlsUsed = new Set<string>();
let failed = true;
const controlPath = `/two-server/${randomUUID()}`;

/** A port nothing listens on right now. Take it only just before its owner binds it: another run can claim a port while a slow step sits between. */
async function freePort(): Promise<number> {
  const socket = createTCPServer();
  await new Promise<void>((ok, fail) => socket.once("error", fail).listen(0, "127.0.0.1", ok));
  const address = socket.address();
  if (!address || typeof address === "string") throw Error("Missing TCP port");
  await new Promise<void>((ok) => socket.close(() => ok()));
  return address.port;
}
const helpers = new Set<ChildProcess>();
function run(command: string, args: string[], env: NodeJS.ProcessEnv = process.env): Promise<string> {
  return new Promise((ok, fail) => {
    const child = spawn(command, args, { cwd: serverDir, env });
    helpers.add(child);
    child.once("close", () => helpers.delete(child));
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => { stderr += chunk; });
    child.once("error", fail);
    child.once("exit", (code) => code === 0 ? ok(stdout.trim()) : fail(Error(`${command} exited ${code}: ${stderr}`)));
  });
}
/** e2e.sh runs this preflight for its own server; this wrapper's second server needs it for its invite host. */
function firewallBlocksPairing(host: string): Promise<boolean> {
  return new Promise((ok, fail) => {
    const child = spawn(e2eFirewallPreflight, ["--host", host], { stdio: "inherit" });
    child.once("error", fail);
    child.once("exit", (code) => ok(code !== 0));
  });
}
async function stopSecond(): Promise<void> {
  const child = second;
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  await new Promise<void>((ok) => {
    child.once("exit", () => ok());
    // One held asleep handles SIGTERM only once it runs again.
    child.kill("SIGCONT");
    child.kill("SIGTERM");
    setTimeout(() => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); }, 5000).unref();
  });
}
let serverEnv: NodeJS.ProcessEnv = process.env;
// E2E_APP_HOST names a LAN or tailnet host for the second server's invite; e2e.sh is pinned to
// 127.0.0.1 for the first one.
const secondHost = process.env.E2E_APP_HOST || "127.0.0.1";
let mintQueue: Promise<unknown> = Promise.resolve();
/** One signed invite for the second server. Each issue replaces the outstanding one, so mints run one at a time. */
function mintInvite(): Promise<string> {
  const minted = mintQueue.then(() => run("node", ["--input-type=module", "-e", `
    import { Storage } from "./dist/src/storage.js";
    import { generateInvite } from "./dist/src/invite.js";
    const s = new Storage(process.env.OPPI_DATA_DIR);
    console.log(generateInvite(s, () => process.env.E2E_APP_HOST || "127.0.0.1", () => "${name}", { requestedName: "${name}", pairingTokenTtlMs: 600000 }).inviteURL);
  `], { ...serverEnv, E2E_APP_HOST: secondHost }));
  mintQueue = minted.catch(() => undefined);
  return minted;
}
const control = createServer(async (request, response) => {
  if (request.method === "POST" && request.url === `${controlPath}/invite` && !stoppedForTest) {
    try {
      response.writeHead(200).end(await mintInvite());
    } catch (error) {
      console.error("[two-server] invite mint failed", error);
      response.writeHead(500).end("invite mint failed");
    }
    return;
  }
  const url = new URL(request.url ?? "/", "http://control");
  const seconds = Number(url.searchParams.get("seconds"));
  if (request.method === "POST" && url.pathname === `${controlPath}/sleep` && !stoppedForTest
    && Number.isFinite(seconds) && seconds > 0 && seconds <= 300 && second?.pid !== undefined) {
    // A sleeping server: connections reach it, nothing answers until it wakes `seconds` later.
    controlsUsed.add("sleep");
    const child = second;
    child.kill("SIGSTOP");
    setTimeout(() => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGCONT"); }, seconds * 1000).unref();
    response.writeHead(200).end("asleep");
    return;
  }
  if (request.method !== "POST" || request.url !== `${controlPath}/stop` || stoppedForTest) {
    response.writeHead(404).end();
    return;
  }
  // The UI calls this only after it has verified both servers are paired.
  stoppedForTest = true;
  controlsUsed.add("stop");
  await stopSecond();
  response.writeHead(200).end("offline");
});
let terminated = false;
let cleaning: Promise<void> | undefined;
/** Stops every process this wrapper started and removes what it created. Runs once, on any exit path. */
function cleanup(keepData: boolean): Promise<void> {
  cleaning ??= (async () => {
    control.close();
    for (const helper of helpers) helper.kill("SIGTERM");
    approver?.kill("SIGTERM");
    await rm(fixtureDir, { recursive: true, force: true });
    await rm(workspaceDir, { recursive: true, force: true });
    await stopSecond();
    if (keepData) console.error(`[two-server] preserving failure data: ${dataDir}`);
    else await rm(dataDir, { recursive: true, force: true });
  })();
  return cleaning;
}
/** The test run gets the signal first, so e2e.sh and sim-pool clean up after themselves, then this wrapper does. */
async function stopFirst(signal: NodeJS.Signals): Promise<void> {
  const child = first;
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  await new Promise<void>((ok) => {
    child.once("exit", () => ok());
    child.kill(signal);
    setTimeout(() => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); }, 20_000).unref();
  });
}
for (const [signal, code] of [["SIGTERM", 143], ["SIGINT", 130]] as const) {
  process.once(signal, () => {
    terminated = true;
    void stopFirst(signal).then(() => cleanup(false)).finally(() => process.exit(code));
  });
}
try {
  // Both servers here come from this checkout's `node`, and the firewall's rule is per resolved
  // binary path: a node it blocks has to fail now, not as a pairing timeout after the build.
  if (await firewallBlocksPairing(secondHost)) throw Error("The firewall blocks the node these E2E servers run on; see the fix above.");
  await run("npm", ["run", "build"]);
  // After the slow build, so the port is free when the server binds it moments later.
  const secondPort = await freePort();
  const env = { ...process.env, OPPI_DATA_DIR: dataDir };
  serverEnv = env;
  await run("node", ["dist/src/cli.js", "config", "set", "port", String(secondPort)], env);
  await run("node", ["dist/src/cli.js", "config", "set", "host", "0.0.0.0"], env);
  await run("node", ["dist/src/cli.js", "config", "set", "tls", '{"mode":"self-signed"}'], env);
  await run("node", ["--input-type=module", "-e", 'import { Storage } from "./dist/src/storage.js"; new Storage(process.env.OPPI_DATA_DIR).ensurePaired();'], env);
  // The model lane the first server gets: a chat on the second server answers a
  // turn from the same provider, so a two-server test has a live chat on each.
  await run("node", ["e2e/model-lane.ts", "write", join(dataDir, "pi-agent")], { ...env, E2E_SOURCE_PI_AGENT_DIR: process.env.E2E_SOURCE_PI_AGENT_DIR });
  const logPath = join(dataDir, "server.log");
  const logFD = openSync(logPath, "a");
  second = spawn("node", ["dist/src/cli.js", "serve"], {
    cwd: serverDir,
    env: { ...env, OPPI_LOCAL_SESSIONS_ROOT: join(dataDir, "pi-agent/sessions"), PI_CODING_AGENT_DIR: join(dataDir, "pi-agent"), OPPI_E2E_UI_HARNESS: "1" },
    stdio: ["ignore", logFD, logFD],
  });
  closeSync(logFD);
  // Health is unauthenticated and is used only to check this child, never to attach.
  let healthy = false;
  for (let i = 0; i < 80; i++) {
    if (second.exitCode !== null) throw Error(`Second E2E server exited ${second.exitCode}`);
    try {
      await run("curl", ["-kfsS", "--max-time", "1", `https://127.0.0.1:${secondPort}/health`]);
      healthy = true;
      break;
    } catch { /* first TLS bootstrap */ }
    await Bun.sleep(500);
  }
  if (!healthy) throw Error(`Second E2E server unhealthy; log: ${logPath}`);
  // Seed a real workspace before issuing the app's single-use invite.
  const token = await run("node", ["--input-type=module", "-e", 'import { Storage } from "./dist/src/storage.js"; console.log(new Storage(process.env.OPPI_DATA_DIR).issuePairingToken(600000));'], env);
  const credentialFile = join(dataDir, "bootstrap-device.json");
  const secondTLSEnv = {
    ...env, NODE_TLS_REJECT_UNAUTHORIZED: "0", E2E_BASE_URL: `https://127.0.0.1:${secondPort}`,
    E2E_BOOTSTRAP_CREDENTIAL_FILE: credentialFile,
  };
  const access = await run("node", ["scripts/e2e-precreate-pair.mjs"], { ...secondTLSEnv, PAIRING_TOKEN: token });
  // The app's long invite to the second server needs the bootstrap device's approval.
  const approverLogFD = openSync(join(dataDir, "pairing-approver.log"), "a");
  approver = spawn("node", ["scripts/e2e-pairing-approver.mjs"], {
    cwd: serverDir, env: secondTLSEnv, stdio: ["ignore", approverLogFD, approverLogFD],
  });
  closeSync(approverLogFD);
  await run("node", ["--input-type=module", "-e", `
    const response = await fetch(process.env.E2E_BASE_URL + "/workspaces", {
      method: "POST", headers: { "Content-Type": "application/json", Authorization: "Bearer " + process.env.E2E_ACCESS_TOKEN },
      body: JSON.stringify({ name: "Offline E2E Workspace", hostMount: process.env.E2E_WORKSPACE_DIR }),
    });
    if (!response.ok) throw Error("Second E2E workspace seed failed: " + response.status + " " + await response.text());
  `], {
    ...env, NODE_TLS_REJECT_UNAUTHORIZED: "0", E2E_BASE_URL: `https://127.0.0.1:${secondPort}`, E2E_ACCESS_TOKEN: access,
    E2E_WORKSPACE_DIR: workspaceDir,
  });
  await new Promise<void>((ok, fail) => control.once("error", fail).listen(0, "127.0.0.1", ok));
  const address = control.address();
  if (!address || typeof address === "string") throw Error("Missing control port");
  const controlURL = `http://127.0.0.1:${address.port}${controlPath}`;
  // Its own file per run, named to the test in the environment: concurrent runs cannot meet.
  // `baseURL` and `token` are the second server's own API as its bootstrap
  // device: a test makes the session only that server has. They live in the
  // run's own 0600 file beside the invite, and go with it.
  await writeFile(fixturePath, JSON.stringify({
    inviteURL: `${controlURL}/invite`, stopURL: `${controlURL}/stop`, sleepURL: `${controlURL}/sleep`,
    baseURL: `https://127.0.0.1:${secondPort}`, token: access,
  }), { mode: 0o600 });
  // e2e.sh binds this port a short while from now; claim it as late as possible.
  const firstPort = await freePort();
  console.log(`[two-server] isolated first port=${firstPort} second port=${secondPort} second PID=${second.pid} data=${dataDir}`);
  first = spawn(e2eScript, ["--native", "--record-video=always", "--only-testing", `OppiE2ETests/${testSelector}`], {
    cwd: root, stdio: "inherit",
    env: {
      ...process.env, OPPI_ROOT: root, E2E_PORT: String(firstPort),
      E2E_APP_HOST: "127.0.0.1",
      // The UI test runner sees TEST_RUNNER_-prefixed variables with the prefix stripped.
      TEST_RUNNER_OPPI_TWO_SERVER_FIXTURE: fixturePath,
    },
  });
  const exit = await new Promise<number>((ok, fail) => { first?.once("error", fail); first?.once("exit", (code) => ok(code ?? 1)); });
  const missedControl = requiredControl !== undefined && !controlsUsed.has(requiredControl);
  failed = exit !== 0 || missedControl;
  if (missedControl) console.error(`[two-server] test did not ask the harness to ${requiredControl} the second server`);
  if (exit !== 0) console.error(`[two-server] e2e.sh exited ${exit}`);
} catch (error) {
  console.error("[two-server]", error);
} finally {
  // A failed test keeps the second server's data dir for debugging; every other end removes it.
  await cleanup(failed && !terminated);
}
process.exitCode = failed ? 1 : 0;
