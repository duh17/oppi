/**
 * Canary proof for end-to-end-encrypted push (protocol/push/spec.md §6).
 *
 * Real server sealing (SessionPushNotifier → PushSender) sends session events whose session
 * name, workspace, session ID, and text are canary strings through the real relay to a mock
 * APNs: the Node adapter in capture mode, and the Cloudflare adapter in the local Workers
 * runtime (workerd via Miniflare). The canaries must appear nowhere in the relay's input,
 * logs, storage, or APNs output, in any common encoding, while the test receiver opens every
 * captured envelope back to them.
 *
 * The same run drives the Live Activity (LiveActivityNotifier → PushSender) for a canary-named
 * session: its APNs requests must be the fixed counts-only template, with no canary either.
 *
 * The phone registers as the app does: an X25519 and an X-Wing key, and every suite. So every
 * envelope, alerts and the card's top line, must arrive post-quantum (suite 0x03, 2,306
 * characters) through both relays, and open with the X-Wing key.
 *
 *   cd server && npx tsx scripts/push-canary.ts [--target node|cloudflare|all] [--write-capture]
 *
 * `--write-capture` records the Node run's APNs payloads in
 * protocol/push/vectors/canary-capture.json for the Apple test that decrypts them.
 * Needs `npm ci` in relay/. Real APNs and Cloudflare are not contacted.
 */

import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  randomBytes,
} from "node:crypto";
import {
  existsSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer, request as httpRequest, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  LIVE_ACTIVITY_SETTLE_MS,
  LIVE_ACTIVITY_STALE_AFTER_SECONDS,
  LiveActivityNotifier,
} from "../src/live-activity-notifier.js";
import { PushSender } from "../src/shared/push/push-sender.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "../src/shared/security.js";
import { SessionPushNotifier } from "../src/session-push-notifier.js";
import { Storage } from "../src/storage.js";
import type { Session } from "../src/types.js";
import { openPushEnvelopeForTest } from "../tests/helpers/push-envelope-open.js";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const relayRoot = path.join(repoRoot, "relay");
const vectorsDir = path.join(repoRoot, "protocol/push/vectors");
const APP_ID = "AZAQMY4SPZ.dev.chenda.Oppi";
const BUNDLE_ID = "dev.chenda.Oppi";

const args = process.argv.slice(2);
const targetIndex = args.indexOf("--target");
const target = targetIndex >= 0 ? args[targetIndex + 1] : "all";
const writeCapture = args.includes("--write-capture");

interface CapturedApns {
  host: string;
  path: string;
  headers: Record<string, string>;
  payload: string;
}

interface RelayUnderTest {
  url: string;
  logs: () => string;
  storage: () => string;
  apns: () => CapturedApns[];
  close: () => Promise<void>;
}

function fail(message: string): never {
  console.error(`FAIL ${message}`);
  process.exit(1);
}

function encodings(value: string): string[] {
  const bytes = Buffer.from(value, "utf8");
  return [
    value,
    bytes.toString("base64"),
    bytes.toString("base64url"),
    bytes.toString("hex"),
    Buffer.from(value, "utf16le").toString("latin1"),
    JSON.stringify(value).slice(1, -1),
  ];
}

function readTree(dir: string): string {
  if (!existsSync(dir)) return "";
  let text = "";
  for (const entry of readdirSync(dir)) {
    const full = path.join(dir, entry);
    text += statSync(full).isDirectory() ? readTree(full) : readFileSync(full).toString("latin1");
  }
  return text;
}

// ─── Relay input recorder ───

/** Forwards to the relay and records every request byte it was given: the relay's input. */
async function startRecordingProxy(
  upstream: string,
): Promise<{ url: string; input: () => string; server: Server }> {
  const chunks: Buffer[] = [];
  const upstreamUrl = new URL(upstream);
  const server = createServer((req, res) => {
    const body: Buffer[] = [];
    req.on("data", (chunk: Buffer) => body.push(chunk));
    req.on("end", () => {
      const requestBytes = Buffer.concat(body);
      chunks.push(
        Buffer.from(`${req.method} ${req.url}\n${JSON.stringify(req.headers)}\n`),
        requestBytes,
      );
      const forward = httpRequest(
        {
          host: upstreamUrl.hostname,
          port: upstreamUrl.port,
          method: req.method,
          path: req.url,
          headers: { ...req.headers, host: upstreamUrl.host },
        },
        (upstreamRes) => {
          res.writeHead(upstreamRes.statusCode ?? 502, upstreamRes.headers);
          upstreamRes.pipe(res);
        },
      );
      forward.on("error", () => {
        res.statusCode = 502;
        res.end();
      });
      forward.end(requestBytes);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    input: () => Buffer.concat(chunks).toString("latin1"),
    server,
  };
}

// ─── Relays ───

function ensureRelayBuilt(): void {
  if (!existsSync(path.join(relayRoot, "node_modules"))) fail("run `npm ci` in relay/ first");
  const build = spawnSync("npm", ["run", "build"], { cwd: relayRoot, encoding: "utf8" });
  if (build.status !== 0) fail(`relay build failed:\n${build.stdout}${build.stderr}`);
}

async function startNodeRelay(workDir: string): Promise<RelayUnderTest> {
  const capturePath = path.join(workDir, "apns.jsonl");
  const storePath = path.join(workDir, "relay-store.json");
  let logs = "";
  const child: ChildProcess = spawn(
    process.execPath,
    [path.join(relayRoot, "dist/node/main.js"), "--capture", capturePath],
    {
      env: {
        ...process.env,
        OPPI_RELAY_APP_ID: APP_ID,
        OPPI_RELAY_BUNDLE_ID: BUNDLE_ID,
        OPPI_RELAY_PORT: "0",
        OPPI_RELAY_STORE: storePath,
      },
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  const url = await new Promise<string>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("relay did not start")), 15_000);
    child.stdout?.on("data", (chunk: Buffer) => {
      logs += chunk.toString();
      const match = /"url":"([^"]+)"/.exec(logs);
      if (match?.[1]) {
        clearTimeout(timer);
        resolve(match[1]);
      }
    });
    child.stderr?.on("data", (chunk: Buffer) => (logs += chunk.toString()));
    child.on("exit", (code) => reject(new Error(`relay exited ${code}: ${logs}`)));
  });
  return {
    url,
    logs: () => logs,
    storage: () => (existsSync(storePath) ? readFileSync(storePath, "latin1") : ""),
    apns: () =>
      existsSync(capturePath)
        ? readFileSync(capturePath, "utf8")
            .trim()
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line) as CapturedApns)
        : [],
    close: async () => {
      child.removeAllListeners("exit");
      child.kill("SIGTERM");
    },
  };
}

async function startCloudflareRelay(workDir: string): Promise<RelayUnderTest> {
  const bundleDir = path.join(workDir, "worker");
  const build = spawnSync(
    path.join(relayRoot, "node_modules/.bin/wrangler"),
    ["deploy", "--dry-run", "--outdir", bundleDir],
    { cwd: relayRoot, encoding: "utf8", env: { ...process.env, WRANGLER_SEND_METRICS: "false" } },
  );
  if (build.status !== 0) fail(`wrangler build failed:\n${build.stdout}${build.stderr}`);
  const miniflarePath = path.join(relayRoot, "node_modules/miniflare/dist/src/index.js");
  // Miniflare comes from relay/; the server package does not depend on it.
  const { Miniflare } = (await import(miniflarePath)) as {
    Miniflare: new (options: Record<string, unknown>) => {
      ready: Promise<URL>;
      dispose(): Promise<void>;
    };
  };
  const persistDir = path.join(workDir, "durable-objects");
  const captured: CapturedApns[] = [];
  let logs = "";
  const apnsKey = generateKeyPairSync("ec", { namedCurve: "P-256" })
    .privateKey.export({ type: "pkcs8", format: "pem" })
    .toString();
  const mf = new Miniflare({
    modules: true,
    modulesRoot: bundleDir,
    scriptPath: path.join(bundleDir, "worker.js"),
    compatibilityDate: "2025-07-01",
    durableObjects: {
      REGISTRATIONS: { className: "RegistrationObject", useSQLite: true },
      APNS_TOKENS: { className: "ApnsTokenObject", useSQLite: true },
    },
    bindings: {
      APP_ID,
      BUNDLE_ID,
      APNS_KEY_P8: apnsKey,
      APNS_KEY_ID: "CANARYKEY1",
      APNS_TEAM_ID: "CANARYTEAM",
    },
    durableObjectsPersist: persistDir,
    handleRuntimeStdio: (stdout: NodeJS.ReadableStream, stderr: NodeJS.ReadableStream) => {
      stdout.on("data", (chunk: Buffer) => (logs += chunk.toString()));
      stderr.on("data", (chunk: Buffer) => (logs += chunk.toString()));
    },
    outboundService: async (request: Request) => {
      const url = new URL(request.url);
      const headers: Record<string, string> = {};
      request.headers.forEach((value, name) => {
        if (name.startsWith("apns-")) headers[name] = value;
      });
      captured.push({ host: url.host, path: url.pathname, headers, payload: await request.text() });
      return new Response("", { status: 200 });
    },
  });
  const url = (await mf.ready).toString().replace(/\/$/, "");
  return {
    url,
    logs: () => logs,
    storage: () => readTree(persistDir),
    apns: () => captured,
    close: () => mf.dispose(),
  };
}

// ─── App side (what the phone does at the relay) ───

/** The phone's random name for this server's Live Activity. */
const LIVE_ACTIVITY_SLOT = randomBytes(16).toString("base64url");

/** What the phone holds at the relay for this server. */
interface PhoneAtRelay {
  relay: string;
  registrationId: string;
  registrationSecret: string;
  permissionId: string;
  sendToken: string;
}

/** The phone's whole Live Activity state: this server's card listed (on) or not (off). */
async function putLiveActivityState(
  phone: PhoneAtRelay,
  card: { on: boolean; token?: string },
): Promise<void> {
  const activities = card.on
    ? [
        {
          permissionId: phone.permissionId,
          slot: LIVE_ACTIVITY_SLOT,
          token: card.token ?? null,
          dismissed: false,
        },
      ]
    : [];
  const response = await fetch(
    `${phone.relay}/v1/registrations/${phone.registrationId}/live-activity`,
    {
      method: "PUT",
      headers: {
        authorization: `Bearer ${phone.registrationSecret}`,
        "content-type": "application/json",
      },
      // The start token goes only while a card is listed.
      body: JSON.stringify({ startToken: card.on ? "5".repeat(160) : null, activities }),
    },
  );
  if (response.status !== 204) fail(`relay refused Live Activity state: ${response.status}`);
}

/** Register with the relay, mint this server's permission, and list its card. */
async function registerPhone(relay: string): Promise<PhoneAtRelay> {
  const challenge = (await (await fetch(`${relay}/v1/challenge`, { method: "POST" })).json()) as {
    challenge: string;
  };
  const registration = (await (
    await fetch(`${relay}/v1/registrations`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        challenge: challenge.challenge,
        apnsToken: "c".repeat(64),
        environment: "sandbox",
        attestation: null,
      }),
    })
  ).json()) as { registrationId: string; registrationSecret: string };
  const permission = (await (
    await fetch(`${relay}/v1/registrations/${registration.registrationId}/permissions`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${registration.registrationSecret}`,
        "content-type": "application/json",
      },
      body: "{}",
    })
  ).json()) as { permissionId?: string; sendToken?: string };
  if (!permission.sendToken || !permission.permissionId) fail("relay did not mint a send token");
  const phone = {
    relay,
    ...registration,
    permissionId: permission.permissionId,
    sendToken: permission.sendToken,
  };
  // The phone lets this permission drive the server's card.
  await putLiveActivityState(phone, { on: true });
  return phone;
}

// ─── Run ───

interface CanaryRun {
  canaries: Record<string, string>;
  apns: CapturedApns[];
  serverPublicKey: string;
  now: number;
}

async function runCanary(
  name: string,
  start: (workDir: string) => Promise<RelayUnderTest>,
): Promise<CanaryRun> {
  const workDir = mkdtempSync(path.join(tmpdir(), `oppi-push-canary-${name}-`));
  const relay = await start(workDir);
  const proxy = await startRecordingProxy(relay.url);
  const tag = randomBytes(6).toString("hex");
  const canaries = {
    sessionName: `CANARY-NAME-${tag}`,
    sessionId: `canary-session-${tag}`,
    workspaceId: `canary-workspace-${tag}`,
    agentTitle: `CANARY-TITLE-${tag}`,
    agentMessage: `CANARY-NOTIFY-${tag}`,
  };
  try {
    const dataDir = path.join(workDir, "server");
    const storage = new Storage(dataDir);
    storage.ensurePaired();
    const deviceJwk = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({
      format: "jwk",
    });
    const enrolled = storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: { kty: "EC", crv: "P-256", x: deviceJwk.x, y: deviceJwk.y },
    });
    if (!enrolled) fail("enrollment failed");
    type TestKey = { privateKey: string; publicKey: string; keyId: string };
    const vectors = JSON.parse(
      readFileSync(path.join(vectorsDir, "cryptokit-hpke.json"), "utf8"),
    ) as { recipient: TestKey; xwing: { recipient: TestKey } };
    storage.mutateConfig(() => ({ push: { mode: "relay", relays: [proxy.url] } }));
    const register = async () => {
      const phone = await registerPhone(proxy.url);
      storage.setPushRegistration({
        deviceId: enrolled.deviceId,
        keyId: vectors.recipient.keyId,
        publicKey: vectors.recipient.publicKey,
        sendToken: phone.sendToken,
        events: ["blocked", "error", "notify", "pairing_approval", "device_enrolled"],
        suites: ["chacha20-poly1305", "aes-256-gcm", "xwing-aes-256-gcm"],
        pqKeyId: vectors.xwing.recipient.keyId,
        pqPublicKey: vectors.xwing.recipient.publicKey,
      });
      return phone;
    };
    await register();
    const session = storage.createSession(canaries.sessionName, undefined, {
      id: canaries.sessionId,
    });
    storage.saveSession({ ...session, workspaceId: canaries.workspaceId });

    const identity = ensureIdentityMaterial(identityConfigForDataDir(dataDir));
    const sender = new PushSender(storage, {
      signingKey: createPrivateKey(identity.privateKeyPem),
    });
    const results: Array<Promise<unknown>> = [];
    const tracking = new Proxy(sender, {
      get(targetSender, property, receiver) {
        if (property === "send") {
          return (...sendArgs: Parameters<PushSender["send"]>) => {
            const result = targetSender.send(...sendArgs);
            results.push(result);
            return result;
          };
        }
        return Reflect.get(targetSender, property, receiver) as unknown;
      },
    });
    const notifier = new SessionPushNotifier(tracking, storage, {
      isDevicePresent: () => false,
    });
    const current = storage.getSession(canaries.sessionId);
    if (!current) fail("session missing");
    notifier.handleProgramStatusChange(current, {
      previous: { state: "working", since: 1 },
      current: { state: "blocked", kind: "permission", message: canaries.sessionName, since: 2 },
      changed: true,
    });
    // The agent's own words travel only inside the envelope.
    const notified = notifier.notify(canaries.sessionId, {
      title: canaries.agentTitle,
      body: canaries.agentMessage,
    });
    if ((await notified).status !== "sent") fail(`${name}: agent notify not sent`);
    const settled = (await Promise.all(results)) as Array<{ status: string } | null>;
    if (settled.length !== 2 || settled.some((result) => result?.status !== "delivered")) {
      fail(`${name}: expected 2 delivered pushes, got ${JSON.stringify(settled)}`);
    }

    // The server forgets the registration (a relay 410 prune, revoke, or token rotation) and
    // the phone registers the same push key again. The next push must still open on a phone
    // that already accepted the first two (Apple PushCanaryCaptureTests).
    storage.removePushRegistration(enrolled.deviceId);
    const phoneNow = await register();
    const [reregistered] = storage.getPushRegistrations();
    if (!reregistered) fail(`${name}: re-registration missing`);
    const afterReregistration = await sender.send(reregistered, {
      event: "blocked",
      kind: "question",
      sessionId: canaries.sessionId,
      workspaceId: canaries.workspaceId,
      title: "Question",
      subtitle: canaries.sessionName,
      body: "Waiting for your answer.",
    });
    if (afterReregistration?.status !== "delivered") {
      fail(
        `${name}: push after re-registration not delivered: ${JSON.stringify(afterReregistration)}`,
      );
    }

    // Live Activity: a canary-named session waits on a canary question while another has
    // worked for over a minute, with the phone away. The card's top line names both, sealed.
    storage.setPushRegistration({ ...reregistered, liveActivity: true });
    const since = Date.now() - 120_000;
    const working = {
      ...current,
      id: `${canaries.sessionId}-worker`,
      programStatus: { state: "working" as const, since },
    };
    const waiting = {
      ...current,
      programStatus: {
        state: "blocked" as const,
        kind: "question" as const,
        message: canaries.agentTitle,
        since,
      },
    };
    const liveSends: Array<Promise<unknown>> = [];
    const liveSessions: Session[] = [];
    const liveActivity = new LiveActivityNotifier(
      {
        registrations: () => sender.registrations(),
        sendLiveActivity: (...sendArgs: Parameters<PushSender["sendLiveActivity"]>) => {
          const result = sender.sendLiveActivity(...sendArgs);
          liveSends.push(result);
          return result;
        },
      },
      {
        isDevicePresent: () => false,
        liveSessions: () => liveSessions,
        needsYouOf: (sessionId) => ({
          event: "blocked",
          kind: "question",
          sessionId,
          workspaceId: canaries.workspaceId,
          title: "Question",
          subtitle: canaries.sessionName,
          body: canaries.agentTitle,
        }),
      },
    );
    // The phone leaves with nothing running, then the sessions start; the card settles 5 s on.
    liveActivity.presenceChanged(enrolled.deviceId);
    liveSessions.push(working, waiting);
    liveActivity.sessionsChanged();
    await new Promise((resolve) => setTimeout(resolve, LIVE_ACTIVITY_SETTLE_MS + 500));
    liveActivity.stop();
    const liveResults = (await Promise.all(liveSends)) as Array<{ status: string } | null>;
    if (liveResults.length !== 1 || liveResults[0]?.status !== "delivered") {
      fail(`${name}: expected 1 delivered Live Activity start, got ${JSON.stringify(liveResults)}`);
    }

    // The card turned off and on, and the phone reconnected twice. Each connection re-sends
    // the send token the server already holds, with the current setting; nothing is minted.
    const reconnect = (liveActivityOn: boolean) =>
      storage.setPushRegistration({ ...reregistered, liveActivity: liveActivityOn });
    const liveCurrent = () => {
      const [entry] = storage.getPushRegistrations();
      if (!entry) fail(`${name}: push registration missing`);
      return entry;
    };
    const update = { event: "update" as const, running: 2, needsYou: 0 };
    await putLiveActivityState(phoneNow, { on: true, token: "e".repeat(160) });
    reconnect(true);
    // Off: the phone lists no card, so the relay refuses the server's send token for it.
    await putLiveActivityState(phoneNow, { on: false });
    reconnect(false);
    if ((await sender.sendLiveActivity(liveCurrent(), update)) !== null) {
      fail(`${name}: server drove a card the phone turned off`);
    }
    const refused = await fetch(`${proxy.url}/v1/live-activity`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${phoneNow.sendToken}`,
        "content-type": "application/json",
      },
      body: JSON.stringify(update),
    });
    if (refused.status !== 409)
      fail(`${name}: relay let a turned-off card update: ${refused.status}`);
    // On again: the server starts a new card and keeps it current after another reconnect.
    await putLiveActivityState(phoneNow, { on: true });
    reconnect(true);
    const restarted = await sender.sendLiveActivity(liveCurrent(), {
      event: "start",
      running: 1,
      needsYou: 0,
    });
    await putLiveActivityState(phoneNow, { on: true, token: "f".repeat(160) });
    reconnect(true);
    const updated = await sender.sendLiveActivity(liveCurrent(), update);
    if (restarted?.status !== "delivered" || updated?.status !== "delivered") {
      fail(`${name}: card did not restart and update: ${JSON.stringify([restarted, updated])}`);
    }
    const mints =
      proxy.input().split(`POST /v1/registrations/${phoneNow.registrationId}/permissions\n`)
        .length - 1;
    if (mints !== 1 || liveCurrent().sendToken !== phoneNow.sendToken) {
      fail(`${name}: expected the relay to hold one permission for the server, saw ${mints} mints`);
    }

    const all = relay.apns();
    const apns = all.filter((request) => request.headers["apns-push-type"] === "alert");
    const liveApns = all.filter((request) => request.headers["apns-push-type"] === "liveactivity");
    if (apns.length !== 3) fail(`${name}: expected 3 alert APNs requests, saw ${apns.length}`);
    const livePaths = liveApns.map((request) => request.path.split("/").pop());
    const expectedLivePaths = ["5".repeat(160), "5".repeat(160), "f".repeat(160)];
    if (JSON.stringify(livePaths) !== JSON.stringify(expectedLivePaths)) {
      fail(
        `${name}: expected start, start, update Live Activity requests, saw ${livePaths.length}`,
      );
    }
    const liveStamps = liveApns.map(
      (request) => (JSON.parse(request.payload) as { aps: { timestamp: number } }).aps.timestamp,
    );
    if (liveStamps.some((stamp, index) => index > 0 && stamp <= (liveStamps[index - 1] ?? 0))) {
      fail(
        `${name}: Live Activity timestamps are not strictly increasing: ${liveStamps.join(", ")}`,
      );
    }
    const liveAps = (JSON.parse(liveApns[0]?.payload ?? "{}") as { aps?: Record<string, unknown> })
      .aps;
    const liveState = liveAps?.["content-state"] as { top?: unknown } | undefined;
    const liveTop = liveState?.top;
    const expectedLiveAps = {
      timestamp: liveAps?.timestamp,
      event: "start",
      "content-state": {
        running: 1,
        needsYou: 1,
        since: Math.floor(since / 1000),
        top: liveTop,
      },
      "stale-date": (liveAps?.timestamp as number) + LIVE_ACTIVITY_STALE_AFTER_SECONDS,
      "relevance-score": 100,
      "attributes-type": "OppiActivityAttributes",
      attributes: { slot: LIVE_ACTIVITY_SLOT },
      "input-push-token": 1,
      alert: { title: "Oppi", body: "Agents are working." },
    };
    if (
      typeof liveAps?.timestamp !== "number" ||
      typeof liveTop !== "string" ||
      JSON.stringify(liveAps) !== JSON.stringify(expectedLiveAps)
    ) {
      fail(`${name}: Live Activity payload is not the fixed template with a sealed top line`);
    }
    const surfaces = {
      "relay input": proxy.input(),
      "relay logs": relay.logs(),
      "relay storage": relay.storage(),
      "APNs output": JSON.stringify(all),
    };
    for (const [surface, text] of Object.entries(surfaces)) {
      for (const [label, canary] of Object.entries(canaries)) {
        for (const encoded of encodings(canary)) {
          if (text.includes(encoded)) fail(`${name}: ${label} canary found in ${surface}`);
        }
      }
    }

    // Not vacuous: each captured payload is the fixed template around an X-Wing envelope that
    // the phone's X-Wing key opens back to the canaries.
    const serverPublicKey = createPublicKey(identity.publicKeyPem);
    const xwingKeys = {
      recipientPrivateKey: Buffer.from(vectors.xwing.recipient.privateKey, "base64url"),
      serverPublicKey,
    };
    const requireXWing = (envelope: string, what: string) => {
      if (envelope.length !== 2306 || Buffer.from(envelope, "base64url")[0] !== 0x03) {
        fail(`${name}: ${what} was not sealed post-quantum (suite 0x03, 2,306 characters)`);
      }
    };
    const opened = [];
    for (const request of apns) {
      const payload = JSON.parse(request.payload) as { aps: unknown; e: string };
      const fixedAps = {
        alert: { title: "Oppi", body: "You have a new notification." },
        "mutable-content": 1,
      };
      if (
        JSON.stringify(payload.aps) !== JSON.stringify(fixedAps) ||
        Object.keys(payload).length !== 2
      ) {
        fail(`${name}: APNs payload is not the fixed template`);
      }
      requireXWing(payload.e, "an alert");
      opened.push(await openPushEnvelopeForTest(payload.e, xwingKeys));
    }
    const decrypted = JSON.stringify(opened);
    for (const [label, canary] of Object.entries(canaries)) {
      if (!decrypted.includes(canary)) fail(`${name}: ${label} canary did not survive encryption`);
    }
    // The card's top line opens to the waiting session's name and question, like an alert.
    requireXWing(liveTop as string, "the card's top line");
    const cardTop = JSON.stringify(await openPushEnvelopeForTest(liveTop as string, xwingKeys));
    for (const canary of [canaries.sessionName, canaries.agentTitle, canaries.sessionId]) {
      if (!cardTop.includes(canary))
        fail(`${name}: the card's top line does not open to ${canary}`);
    }
    console.log(
      `PASS ${name}: 3 pushes (1 after re-registering the same keys) and a Live Activity that started with a sealed top line, turned off and on across two reconnects on one permission, and updated; canaries absent from relay input (${surfaces["relay input"].length} B), logs (${surfaces["relay logs"].length} B), storage (${surfaces["relay storage"].length} B), APNs output (${surfaces["APNs output"].length} B); all 3 envelopes and the top line are X-Wing (0x03, APNs alert payload ${Math.max(...apns.map((request) => Buffer.byteLength(request.payload)))} B) and open to them`,
    );
    return {
      canaries,
      apns,
      serverPublicKey: identity.publicKeyRaw,
      now: Date.now(),
    };
  } finally {
    proxy.server.close();
    await relay.close();
    rmSync(workDir, { recursive: true, force: true });
  }
}

ensureRelayBuilt();
let nodeRun: CanaryRun | undefined;
if (target === "node" || target === "all") nodeRun = await runCanary("node", startNodeRelay);
if (target === "cloudflare" || target === "all")
  await runCanary("cloudflare-local", startCloudflareRelay);

if (writeCapture) {
  if (!nodeRun) fail("--write-capture needs the node target");
  const fixture = {
    _meta: {
      description:
        "APNs payloads captured from the node relay in scripts/push-canary.ts, sealed to the cryptokit-hpke.json recipient keys. Test keys only.",
      generator: "server/scripts/push-canary.ts --write-capture",
    },
    now: nodeRun.now,
    serverPublicKey: nodeRun.serverPublicKey,
    serverFingerprint: `sha256:${createHash("sha256").update(Buffer.from(nodeRun.serverPublicKey, "base64url")).digest("base64url")}`,
    canaries: nodeRun.canaries,
    apnsPayloads: nodeRun.apns.map((request) => request.payload),
  };
  writeFileSync(
    path.join(vectorsDir, "canary-capture.json"),
    `${JSON.stringify(fixture, null, 2)}\n`,
  );
  console.log("wrote protocol/push/vectors/canary-capture.json");
}
