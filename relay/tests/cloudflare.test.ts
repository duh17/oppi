/**
 * The shared suite against the Cloudflare adapter in the local Workers runtime (workerd via
 * Miniflare), with SQLite-backed Durable Objects persisted to a temp directory and APNs
 * replaced by Miniflare's outbound service. Real Cloudflare and real APNs are not exercised.
 */

import { spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Miniflare, Response } from "miniflare";
import { afterAll, beforeAll } from "vitest";
import {
  APP_ID,
  BUNDLE_ID,
  defineRelaySuite,
  type ApnsAnswer,
  type CapturedApnsRequest,
  type RelayHarness,
} from "./suite/relay-suite.js";

const relayRoot = join(dirname(fileURLToPath(import.meta.url)), "..");
let bundleDir: string;

beforeAll(() => {
  bundleDir = mkdtempSync(join(tmpdir(), "oppi-relay-worker-"));
  // The same bundle `wrangler deploy` would upload, built without contacting Cloudflare.
  const build = spawnSync(
    join(relayRoot, "node_modules/.bin/wrangler"),
    ["deploy", "--dry-run", "--outdir", bundleDir],
    { cwd: relayRoot, encoding: "utf8", env: { ...process.env, WRANGLER_SEND_METRICS: "false" } },
  );
  if (build.status !== 0) throw new Error(`wrangler build failed:\n${build.stdout}\n${build.stderr}`);
}, 120_000);

afterAll(() => rmSync(bundleDir, { recursive: true, force: true }));

function readTree(dir: string): string {
  let text = "";
  for (const entry of readdirSync(dir)) {
    const path = join(dir, entry);
    text += statSync(path).isDirectory() ? readTree(path) : readFileSync(path).toString("latin1");
  }
  return text;
}

const apnsKeyP8 = generateKeyPairSync("ec", { namedCurve: "P-256" })
  .privateKey.export({ type: "pkcs8", format: "pem" })
  .toString();

async function startHarness(): Promise<RelayHarness> {
  const persistDir = mkdtempSync(join(tmpdir(), "oppi-relay-do-"));
  const apnsRequests: CapturedApnsRequest[] = [];
  const logs: string[] = [];
  let handler: (request: CapturedApnsRequest) => ApnsAnswer | Promise<ApnsAnswer> = () => ({ status: 200 });
  const workerName = "oppi-push-relay";
  const mf = new Miniflare({
    // Durable Object storage lands under `<persistDir>/do`, which storageText() reads.
    resourcePersistencePath: persistDir,
    // Keep this instance out of the machine-wide dev registry that Miniflare 5 enables by default.
    enableDevRegistry: false,
    // Every workerd stdout/stderr line, the Worker's console output included.
    handleStructuredLogs: ({ message }) => logs.push(message),
    workers: [
      {
        config: {
          name: workerName,
          // As in wrangler.toml.
          compatibilityDate: "2026-10-01",
          manifest: {
            mainModule: "worker.js",
            modulesRoot: bundleDir,
            modules: { "worker.js": { type: "esm", contents: readFileSync(join(bundleDir, "worker.js"), "utf8") } },
          },
          exports: {
            RegistrationObject: { type: "durable-object", storage: "sqlite" },
            ApnsTokenObject: { type: "durable-object", storage: "sqlite" },
          },
          env: {
            REGISTRATIONS: { type: "durable-object", worker: workerName, exportName: "RegistrationObject" },
            APNS_TOKENS: { type: "durable-object", worker: workerName, exportName: "ApnsTokenObject" },
            APP_ID: { type: "text", value: APP_ID },
            BUNDLE_ID: { type: "text", value: BUNDLE_ID },
            APNS_KEY_P8: { type: "text", value: apnsKeyP8 },
            APNS_KEY_ID: { type: "text", value: "KEYID12345" },
            APNS_TEAM_ID: { type: "text", value: "TESTTEAM01" },
          },
        },
        dev: {
          stripCfConnectingIp: false,
          outboundService: {
            type: "fetcher",
            handler: async (request) => {
              const url = new URL(request.url);
              const headers: Record<string, string> = {};
              request.headers.forEach((value, name) => {
                if (name.startsWith("apns-")) headers[name] = value;
              });
              const captured = { host: url.host, path: url.pathname, headers, payload: await request.text() };
              apnsRequests.push(captured);
              const result = await handler(captured);
              return new Response(result.reason ? JSON.stringify({ reason: result.reason }) : "", {
                status: result.status,
              });
            },
          },
        },
      },
    ],
  });
  const url = (await mf.ready).toString().replace(/\/$/, "");
  return {
    url,
    apnsRequests,
    respondApns: (next) => {
      handler = next;
    },
    storageText: async () => readTree(persistDir),
    logs,
    close: async () => {
      await mf.dispose();
      rmSync(persistDir, { recursive: true, force: true });
    },
  };
}

defineRelaySuite("cloudflare local", startHarness);
