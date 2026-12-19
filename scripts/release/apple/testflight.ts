#!/usr/bin/env bun
//
// testflight.ts — Archive/upload and perform explicit TestFlight distribution steps.
//
// Usage:
//   bun testflight.ts --bump                          # next release build after origin/main's project.yml, archive, upload
//   bun testflight.ts --build-number 25               # explicit build number
//   bun testflight.ts --build-only                    # archive + export IPA only (no upload)
//     [--marketing-version 1.2.2] [--telemetry-mode internal|public]
//   The build number, marketing version and telemetry mode are passed to the archive as build
//   settings and checked in the archived Info.plists; project.yml is never rewritten. Each upload's telemetry
//   mode is recorded (upload-record.ts); add-external-groups and submit-beta-review refuse an internal or
//   unrecorded build.
//   bun testflight.ts list-builds                     # list recent builds from ASC
//   bun testflight.ts build-usage [build]             # exact build aggregate from ASC (not period-scoped)
//   bun testflight.ts build-usage-raw [build]         # raw JSON from /metrics/betaBuildUsages
//   bun testflight.ts sync-internal 28 [notes-file] [locale]      # sync What to Test + Internal Testers only
//   bun testflight.ts add-external-groups 28 "Group" [...]        # explicitly add named external groups
//   bun testflight.ts submit-beta-review 28                       # explicitly submit external beta review
//   bun testflight.ts show-what-to-test 28                           # show current What to Test text
//   bun testflight.ts set-what-to-test 28 [notes-file]               # update What to Test (default: .internal/release-notes/...)
//   bun testflight.ts usage [--save]                                 # exact app-level usage summary by period
//   bun testflight.ts usage-testers [period] [--no-top]              # exact app-level per-tester usage counts
//   bun testflight.ts usage-testers-raw [period] [limit]             # raw JSON from /metrics/betaTesterUsages
//   bun testflight.ts usage-history [limit]                          # show saved snapshot history
//
// Prerequisites:
//   - Xcode 27.1 at /Applications/Xcode-27.1.app, or DEVELOPER_DIR, with automatic signing (team AZAQMY4SPZ)
//   - ASC API key: ~/.appstoreconnect/AuthKey_<KEY_ID>.p8
//   - ASC issuer ID: ~/.appstoreconnect/issuer_id
//   - XcodeGen at the version in clients/apple/scripts/xcodegen-version.txt

import * as crypto from "crypto";
import * as fs from "fs";
import * as path from "path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { $ } from "bun";
import {
  APP_GROUPS,
  APS_ENVIRONMENT,
  TIME_SENSITIVE,
  verifyExportedIpa,
} from "./exported-entitlements.ts";
import { applyXcodeToolchain } from "../../../clients/apple/scripts/xcode-toolchain.ts";
import {
  nextIosReleaseBuild,
  readLastShippedIosBuild,
} from "../next-ios-build.ts";
import {
  appendUploadRecord,
  FIRST_RECORDED_BUILD,
  publicUseRefusalFor,
  TELEMETRY_MODES,
  uploadRecordFile,
  type TelemetryMode,
} from "./upload-record.ts";

// ── Constants ──

const BUNDLE_ID = "dev.chenda.Oppi";
const TEAM_ID = "AZAQMY4SPZ";
const INTERNAL_GROUP = "Internal Testers";
const DEFAULT_WHAT_TO_TEST_LOCALE = "en-US";
export function defaultRepoRoot(moduleUrl = import.meta.url): string {
  return path.resolve(path.dirname(fileURLToPath(moduleUrl)), "../../..");
}
const REPO_ROOT = process.env.OPPI_ROOT || defaultRepoRoot();
const APPLE_DIR = path.join(REPO_ROOT, "clients", "apple");
const PROJECT_YML = path.join(APPLE_DIR, "project.yml");
const DEFAULT_INTERNAL_RELEASE_NOTES_DIR = path.join(
  REPO_ROOT,
  ".internal",
  "release-notes",
);
const USAGE_TRACKING_FILE = path.join(
  REPO_ROOT,
  ".pi",
  "testflight-usage.jsonl",
);

// ── ASC credentials ──

function loadCredentials(): {
  keyId: string;
  issuerId: string;
  privateKey: string;
  keyPath: string;
} {
  const home = process.env.HOME!;
  const keyId = (
    process.env.ASC_KEY_ID || readFileOr(`${home}/.appstoreconnect/key_id`)
  ).trim();
  const issuerId = (
    process.env.ASC_ISSUER_ID ||
    readFileOr(`${home}/.appstoreconnect/issuer_id`)
  ).trim();
  const keyPath =
    process.env.ASC_KEY_PATH || `${home}/.appstoreconnect/AuthKey_${keyId}.p8`;
  const privateKey = fs.readFileSync(keyPath, "utf-8");
  return { keyId, issuerId, privateKey, keyPath };
}

function readFileOr(filePath: string, fallback = ""): string {
  try {
    return fs.readFileSync(filePath, "utf-8");
  } catch {
    return fallback;
  }
}

// ── ASC API ──

let _creds: ReturnType<typeof loadCredentials> | null = null;
function creds() {
  if (!_creds) _creds = loadCredentials();
  return _creds;
}

function makeJWT(): string {
  const { keyId, issuerId, privateKey } = creds();
  const header = Buffer.from(
    JSON.stringify({ alg: "ES256", kid: keyId, typ: "JWT" }),
  ).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const payload = Buffer.from(
    JSON.stringify({
      iss: issuerId,
      iat: now,
      exp: now + 1200,
      aud: "appstoreconnect-v1",
    }),
  ).toString("base64url");
  const sig = crypto.sign("sha256", Buffer.from(`${header}.${payload}`), {
    key: privateKey,
    dsaEncoding: "ieee-p1363",
  });
  return `${header}.${payload}.${sig.toString("base64url")}`;
}

async function ascApi(
  urlPath: string,
  method = "GET",
  body?: object,
): Promise<any> {
  const jwt = makeJWT();
  const opts: RequestInit = {
    method,
    headers: {
      Authorization: `Bearer ${jwt}`,
      "Content-Type": "application/json",
    },
  };
  if (body) opts.body = JSON.stringify(body);
  const res = await fetch(
    `https://api.appstoreconnect.apple.com${urlPath}`,
    opts,
  );
  // Relationship writes (adding a build to a beta group) and deletes answer 204 with no body.
  if (res.status === 204) return null;
  const json = await res.json();
  if (!res.ok)
    throw new Error(`ASC API ${res.status}: ${JSON.stringify(json)}`);
  return json;
}

// ── ASC helpers ──

async function findApp(): Promise<string> {
  const resp = await ascApi(`/v1/apps?filter[bundleId]=${BUNDLE_ID}`);
  const app = resp.data?.[0];
  if (!app) throw new Error(`App not found for bundle ID: ${BUNDLE_ID}`);
  return app.id;
}

async function listBuilds(appId: string, limit = 10): Promise<any[]> {
  const resp = await ascApi(
    `/v1/builds?filter[app]=${appId}&sort=-version&limit=${limit}&fields[builds]=version,processingState,uploadedDate,minOsVersion`,
  );
  return resp.data || [];
}

type BuildUsagePoint = {
  start?: string;
  end?: string;
  values?: {
    installCount?: number;
    inviteCount?: number;
    sessionCount?: number;
    crashCount?: number;
    feedbackCount?: number;
  };
};

async function findBuild(
  appId: string,
  buildNumber: string,
): Promise<any | null> {
  const resp = await ascApi(
    `/v1/builds?filter[app]=${appId}&filter[version]=${buildNumber}`,
  );
  return resp.data?.[0] || null;
}

function extractLatestBuildUsagePoint(
  metricData: any[],
): BuildUsagePoint | null {
  const points: BuildUsagePoint[] = [];
  for (const metric of metricData || []) {
    for (const point of metric.dataPoints || []) {
      points.push(point);
    }
  }
  if (points.length === 0) return null;
  points.sort((a, b) => {
    const aKey = a.end || a.start || "";
    const bKey = b.end || b.start || "";
    return aKey.localeCompare(bKey);
  });
  return points[points.length - 1];
}

async function getBuildUsageRaw(buildId: string): Promise<any> {
  return await ascApi(`/v1/builds/${buildId}/metrics/betaBuildUsages`);
}

async function getBuildUsagePoint(
  buildId: string,
): Promise<BuildUsagePoint | null> {
  const raw = await getBuildUsageRaw(buildId);
  return extractLatestBuildUsagePoint(raw.data || []);
}

async function waitForBuild(
  appId: string,
  buildNumber: string,
  maxWait = 900,
): Promise<any> {
  const start = Date.now();
  const interval = 30_000;
  console.log(
    `Waiting for build ${buildNumber} to finish processing (up to ${maxWait / 60} min)...`,
  );

  while (Date.now() - start < maxWait * 1000) {
    const build = await findBuild(appId, buildNumber);
    if (!build) {
      console.log(`  Build ${buildNumber} not yet visible in ASC, retrying...`);
      await sleep(interval);
      continue;
    }
    const state = build.attributes.processingState;
    console.log(`  Build ${buildNumber}: ${state}`);
    if (state === "VALID") return build;
    if (state === "FAILED" || state === "INVALID") {
      throw new Error(`Build ${buildNumber} processing failed: ${state}`);
    }
    await sleep(interval);
  }
  throw new Error(`Timed out waiting for build ${buildNumber} to process`);
}

async function findBetaGroup(
  appId: string,
  groupName: string,
): Promise<string> {
  const resp = await ascApi(`/v1/apps/${appId}/betaGroups`);
  const group = (resp.data || []).find(
    (g: any) => g.attributes.name === groupName,
  );
  if (!group) {
    const available = (resp.data || [])
      .map((g: any) => g.attributes.name)
      .join(", ");
    throw new Error(
      `Beta group "${groupName}" not found. Available: ${available}`,
    );
  }
  return group.id;
}

async function addBuildToGroup(
  groupId: string,
  buildId: string,
): Promise<void> {
  await ascApi(`/v1/betaGroups/${groupId}/relationships/builds`, "POST", {
    data: [{ type: "builds", id: buildId }],
  });
  console.log(`Build added to beta group.`);
}

async function betaGroupHasBuild(
  groupId: string,
  buildId: string,
): Promise<boolean> {
  const resp = await ascApi(
    `/v1/betaGroups/${groupId}/relationships/builds?limit=200`,
  );
  return (resp.data || []).some((build: any) => build.id === buildId);
}

async function buildBetaDetail(buildId: string): Promise<any | null> {
  const resp = await ascApi(`/v1/builds/${buildId}/buildBetaDetail`);
  return resp.data || null;
}

const BETA_REVIEW_ALREADY_SUBMITTED_STATES = new Set([
  "WAITING_FOR_BETA_REVIEW",
  "IN_BETA_REVIEW",
  "READY_FOR_BETA_TESTING",
  "IN_BETA_TESTING",
]);

export function isBetaReviewAlreadySubmittedState(state: string): boolean {
  return BETA_REVIEW_ALREADY_SUBMITTED_STATES.has(state);
}

async function submitForBetaReview(buildId: string): Promise<void> {
  try {
    await ascApi(`/v1/betaAppReviewSubmissions`, "POST", {
      data: {
        type: "betaAppReviewSubmissions",
        relationships: { build: { data: { type: "builds", id: buildId } } },
      },
    });
    console.log(`Build submitted for beta app review.`);
    return;
  } catch (error: unknown) {
    const message = error instanceof Error ? error.message : String(error);
    if (!message.includes("INVALID_QC_STATE")) throw error;

    let externalState: string;
    try {
      const detail = await buildBetaDetail(buildId);
      externalState = detail?.attributes?.externalBuildState || "UNKNOWN";
    } catch {
      throw error;
    }
    if (!isBetaReviewAlreadySubmittedState(externalState)) throw error;

    console.log(
      `Build is already in an external beta state (${externalState}); skipping beta review submission.`,
    );
  }
}

async function listBetaBuildLocalizations(buildId: string): Promise<any[]> {
  const resp = await ascApi(
    `/v1/builds/${buildId}/betaBuildLocalizations?limit=200`,
  );
  return resp.data || [];
}

async function upsertWhatToTest(
  buildId: string,
  whatsNew: string,
  locale: string,
): Promise<void> {
  const localizations = await listBetaBuildLocalizations(buildId);
  const existing = localizations.find(
    (loc: any) => loc.attributes?.locale === locale,
  );

  if (existing) {
    await ascApi(`/v1/betaBuildLocalizations/${existing.id}`, "PATCH", {
      data: {
        type: "betaBuildLocalizations",
        id: existing.id,
        attributes: { whatsNew },
      },
    });
    console.log(`Updated What to Test (${locale}).`);
    return;
  }

  await ascApi(`/v1/betaBuildLocalizations`, "POST", {
    data: {
      type: "betaBuildLocalizations",
      attributes: { locale, whatsNew },
      relationships: {
        build: {
          data: { type: "builds", id: buildId },
        },
      },
    },
  });

  console.log(`Created What to Test (${locale}).`);
}

function defaultWhatToTestPath(buildNumber: string): string {
  return path.join(
    DEFAULT_INTERNAL_RELEASE_NOTES_DIR,
    `testflight-build-${buildNumber}-what-to-test.md`,
  );
}

function resolveWhatToTestPath(buildNumber: string, filePath?: string): string {
  if (filePath) return path.resolve(process.cwd(), filePath);
  return defaultWhatToTestPath(buildNumber);
}

function loadWhatToTestText(
  buildNumber: string,
  filePath?: string,
): { absPath: string; whatsNew: string } {
  const absPath = resolveWhatToTestPath(buildNumber, filePath);
  if (!fs.existsSync(absPath)) {
    die(
      `What to Test file not found: ${absPath}\nCreate it (default path: ${defaultWhatToTestPath(buildNumber)}) and re-run.`,
    );
  }

  const whatsNew = fs.readFileSync(absPath, "utf-8").trim();
  if (!whatsNew) {
    die(`What to Test content is empty: ${absPath}`);
  }

  return { absPath, whatsNew };
}

// ── Build coordinates ──

function readProjectSetting(key: string): string {
  const content = fs.readFileSync(PROJECT_YML, "utf-8");
  const match = content.match(new RegExp(`${key}:\\s*"?([^"\\s]+)"?`));
  if (!match) throw new Error(`${key} not found in project.yml`);
  return match[1];
}

/** What every bundle in the archive must carry; passed to xcodebuild as build settings. */
export type ArchiveCoordinates = { build: number; version: string; telemetry: TelemetryMode };

export function archiveBuildSettings(want: ArchiveCoordinates): string[] {
  return [
    `CURRENT_PROJECT_VERSION=${want.build}`,
    `MARKETING_VERSION=${want.version}`,
    `OPPI_TELEMETRY_MODE=${want.telemetry}`,
  ];
}

/**
 * Mismatches between the archived bundles' Info.plists and `want`: the app's telemetry mode,
 * and every bundle's build number and marketing version (an extension that differs from its app
 * is refused by App Store Connect).
 */
export function archivedInfoProblems(
  bundles: { name: string; info: Record<string, unknown> }[],
  want: ArchiveCoordinates,
): string[] {
  const problems: string[] = [];
  const app = bundles.find((b) => b.name === "Oppi.app");
  if (!app) return ["Oppi.app Info.plist missing from the archive"];
  if (app.info.OPPITelemetryMode !== want.telemetry) {
    problems.push(`Oppi.app OPPITelemetryMode = ${JSON.stringify(app.info.OPPITelemetryMode)}, expected "${want.telemetry}"`);
  }
  for (const { name, info } of bundles) {
    if (info.CFBundleVersion !== String(want.build)) {
      problems.push(`${name} CFBundleVersion = ${JSON.stringify(info.CFBundleVersion)}, expected "${want.build}"`);
    }
    if (info.CFBundleShortVersionString !== want.version) {
      problems.push(
        `${name} CFBundleShortVersionString = ${JSON.stringify(info.CFBundleShortVersionString)}, expected "${want.version}"`,
      );
    }
  }
  return problems;
}

function readPlist(file: string): Record<string, unknown> {
  const r = spawnSync("plutil", ["-convert", "json", "-o", "-", file], { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`plutil ${file}: ${(r.stderr || r.stdout).trim()}`);
  return JSON.parse(r.stdout);
}

/** Oppi.app and every app extension inside it, with their Info.plists. */
export function archivedBundles(archivePath: string): { name: string; info: Record<string, unknown> }[] {
  const app = path.join(archivePath, "Products", "Applications", "Oppi.app");
  const bundles = [{ name: "Oppi.app", info: readPlist(path.join(app, "Info.plist")) }];
  for (const dir of ["PlugIns", "Extensions"]) {
    const parent = path.join(app, dir);
    if (!fs.existsSync(parent)) continue;
    for (const name of fs.readdirSync(parent).filter((n) => n.endsWith(".appex"))) {
      bundles.push({ name, info: readPlist(path.join(parent, name, "Info.plist")) });
    }
  }
  return bundles;
}

// ── Utilities ──

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function timestamp(): string {
  const now = new Date();
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
}

function die(msg: string): never {
  console.error(`Error: ${msg}`);
  process.exit(1);
}

export function useReleaseXcodeToolchain(env: NodeJS.ProcessEnv): string {
  return applyXcodeToolchain(env);
}

export function readXcodeVersion(env: NodeJS.ProcessEnv): string {
  const result = spawnSync("xcodebuild", ["-version"], {
    env,
    encoding: "utf8",
  });
  if (result.error) {
    throw new Error(`xcodebuild -version failed: ${result.error.message}`);
  }
  if (result.status !== 0) {
    const detail = (result.stderr || result.stdout || "").trim();
    throw new Error(
      `xcodebuild -version failed with exit code ${result.status}: ${detail}`,
    );
  }
  return (result.stdout ?? "").trim();
}

export async function runXcodebuild(
  args: string[],
  logPath: string,
  tailLineCount: number,
  executable = "xcodebuild",
): Promise<void> {
  fs.mkdirSync(path.dirname(logPath), { recursive: true });
  const log = fs.createWriteStream(logPath, { flags: "w" });
  const tail: string[] = [];

  const append = (chunk: Buffer | string) => {
    const text = chunk.toString();
    log.write(text);
    for (const line of text.split(/\r?\n/)) {
      if (!line) continue;
      tail.push(line);
      if (tail.length > tailLineCount) tail.shift();
    }
  };

  const env = { ...process.env };
  useReleaseXcodeToolchain(env);
  const child = spawn(executable, args, {
    cwd: APPLE_DIR,
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stdout.on("data", append);
  child.stderr.on("data", append);

  const exitCode = await new Promise<number>((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code) => resolve(code ?? 1));
  });
  await new Promise<void>((resolve) => log.end(resolve));

  if (tail.length > 0) console.log(tail.join("\n"));
  console.log(`xcodebuild log: ${logPath}`);
  if (exitCode !== 0) {
    throw new Error(`xcodebuild failed with exit code ${exitCode}`);
  }
}

// ── Commands ──

async function cmdListBuilds(): Promise<void> {
  const appId = await findApp();
  const builds = await listBuilds(appId);

  if (builds.length === 0) {
    console.log("No builds found.");
    return;
  }

  console.log("Recent builds:");
  console.log("  BUILD    STATE              UPLOADED");
  console.log("  -----    -----              --------");
  for (const b of builds) {
    const ver = b.attributes.version.padEnd(8);
    const state = b.attributes.processingState.padEnd(18);
    const date = b.attributes.uploadedDate?.slice(0, 19) || "—";
    console.log(`  ${ver} ${state} ${date}`);
  }
}

async function resolveBuildOrLatest(
  appId: string,
  buildNumber?: string,
): Promise<any> {
  if (buildNumber) {
    const build = await findBuild(appId, buildNumber);
    if (!build) die(`Build ${buildNumber} not found in App Store Connect.`);
    return build;
  }

  const builds = await listBuilds(appId, 1);
  if (builds.length === 0) die("No builds found in App Store Connect.");
  return builds[0];
}

async function cmdBuildUsage(buildNumber?: string): Promise<void> {
  const appId = await findApp();
  const build = await resolveBuildOrLatest(appId, buildNumber);
  const point = await getBuildUsagePoint(build.id);

  console.log(`Build ${build.attributes.version} usage`);
  console.log(`  Source:   /v1/builds/${build.id}/metrics/betaBuildUsages`);
  console.log(`  State:    ${build.attributes.processingState || "—"}`);
  console.log(
    `  Uploaded: ${build.attributes.uploadedDate?.slice(0, 19) || "—"}`,
  );
  console.log(
    `  ASC range:${point?.start ? ` ${point.start} → ${point.end || point.start}` : " —"}`,
  );
  console.log(
    "  Note:     exact build aggregate from Apple; this endpoint has no period filter and no per-tester breakdown.",
  );
  console.log(`  Installs: ${point?.values?.installCount ?? 0}`);
  console.log(`  Invites:  ${point?.values?.inviteCount ?? 0}`);
  console.log(`  Sessions: ${point?.values?.sessionCount ?? 0}`);
  console.log(`  Crashes:  ${point?.values?.crashCount ?? 0}`);
  console.log(`  Feedback: ${point?.values?.feedbackCount ?? 0}`);
}

async function cmdBuildUsageRaw(buildNumber?: string): Promise<void> {
  const appId = await findApp();
  const build = await resolveBuildOrLatest(appId, buildNumber);
  const raw = await getBuildUsageRaw(build.id);

  console.log(
    JSON.stringify(
      {
        appId,
        buildId: build.id,
        buildVersion: build.attributes.version,
        processingState: build.attributes.processingState,
        uploadedDate: build.attributes.uploadedDate,
        endpoint: `/v1/builds/${build.id}/metrics/betaBuildUsages`,
        raw,
      },
      null,
      2,
    ),
  );
}

async function cmdShowWhatToTest(
  buildNumber?: string,
  locale = DEFAULT_WHAT_TO_TEST_LOCALE,
): Promise<void> {
  const appId = await findApp();

  let build: any;
  if (buildNumber) {
    build = await findBuild(appId, buildNumber);
    if (!build) die(`Build ${buildNumber} not found in App Store Connect.`);
  } else {
    const builds = await listBuilds(appId, 1);
    if (builds.length === 0) die("No builds found in App Store Connect.");
    build = builds[0];
  }

  const localizations = await listBetaBuildLocalizations(build.id);
  if (localizations.length === 0) {
    console.log(
      `Build ${build.attributes.version} has no What to Test localizations yet.`,
    );
    return;
  }

  const match =
    localizations.find((loc: any) => loc.attributes?.locale === locale) ||
    localizations[0];
  const whatsNew = match.attributes?.whatsNew || "";

  console.log(
    `Build ${build.attributes.version} What to Test (${match.attributes?.locale || "unknown-locale"})`,
  );
  console.log("---");
  console.log(whatsNew || "(empty)");
}

async function cmdSetWhatToTest(
  buildNumber: string,
  filePath?: string,
  locale = DEFAULT_WHAT_TO_TEST_LOCALE,
): Promise<void> {
  if (!buildNumber)
    die(
      "set-what-to-test requires a build number, e.g. set-what-to-test 28 [file]",
    );

  const { absPath, whatsNew } = loadWhatToTestText(buildNumber, filePath);
  const appId = await findApp();
  const build = await findBuild(appId, buildNumber);
  if (!build) {
    die(`Build ${buildNumber} not found in App Store Connect.`);
  }

  console.log(
    `Updating build ${build.attributes.version} What to Test (${locale}) from ${absPath}...`,
  );
  await upsertWhatToTest(build.id, whatsNew, locale);
  console.log("Done.");
}

async function resolveValidBuild(
  appId: string,
  buildNumber: string,
): Promise<any> {
  if (!buildNumber) die("A build number is required.");
  let build = await findBuild(appId, buildNumber);
  if (!build) {
    console.log(
      `Build ${buildNumber} is not visible in App Store Connect yet, waiting...`,
    );
    return await waitForBuild(appId, buildNumber);
  }
  if (build.attributes.processingState !== "VALID") {
    console.log(
      `Build ${buildNumber} is ${build.attributes.processingState}, waiting...`,
    );
    build = await waitForBuild(appId, buildNumber);
  }
  return build;
}

async function cmdSyncInternal(
  buildNumber: string,
  whatToTestFile?: string,
  locale = DEFAULT_WHAT_TO_TEST_LOCALE,
): Promise<void> {
  if (!buildNumber)
    die(
      "sync-internal requires a build number, e.g. sync-internal 44 [file] [locale]",
    );

  const appId = await findApp();
  const build = await resolveValidBuild(appId, buildNumber);
  const { absPath, whatsNew } = loadWhatToTestText(buildNumber, whatToTestFile);
  console.log(
    `Syncing build ${buildNumber} What to Test (${locale}) from ${absPath}...`,
  );
  await upsertWhatToTest(build.id, whatsNew, locale);

  const groupId = await findBetaGroup(appId, INTERNAL_GROUP);
  if (await betaGroupHasBuild(groupId, build.id)) {
    console.log(`Build ${buildNumber} is already in "${INTERNAL_GROUP}".`);
  } else {
    console.log(`Adding build ${buildNumber} to "${INTERNAL_GROUP}"...`);
    await addBuildToGroup(groupId, build.id);
  }
  console.log(
    `Build ${buildNumber} internal sync complete. No external groups or beta review were changed.`,
  );
}

async function cmdAddExternalGroups(
  buildNumber: string,
  groups: string[],
): Promise<void> {
  if (!buildNumber)
    die(
      "add-external-groups requires a build number and at least one explicit group.",
    );
  if (groups.length === 0)
    die("add-external-groups requires at least one explicit group name.");
  if (groups.includes(INTERNAL_GROUP))
    die(`Use sync-internal for "${INTERNAL_GROUP}".`);
  refuseNonPublicBuild(buildNumber);

  const appId = await findApp();
  const build = await resolveValidBuild(appId, buildNumber);
  for (const group of groups) {
    const groupId = await findBetaGroup(appId, group);
    if (await betaGroupHasBuild(groupId, build.id)) {
      console.log(`Build ${buildNumber} is already in "${group}".`);
      continue;
    }
    console.log(`Adding build ${buildNumber} to external group "${group}"...`);
    await addBuildToGroup(groupId, build.id);
  }
  console.log(
    `External group assignment complete. Beta review was not submitted.`,
  );
}

async function cmdSubmitBetaReview(buildNumber: string): Promise<void> {
  if (!buildNumber) die("submit-beta-review requires a build number.");
  refuseNonPublicBuild(buildNumber);
  const appId = await findApp();
  const build = await resolveValidBuild(appId, buildNumber);
  await submitForBetaReview(build.id);
}

/**
 * What a verified archive was built from. Written next to the archive once the IPA export
 * and entitlement checks pass, only when the checkout was clean and unchanged from before the
 * archive started to after verification, so the commit names the exact source (and matches
 * the commit stamp-git-commit.sh bakes into Info.plist).
 * `localConfig` covers the one ignored build input, the optional Local.xcconfig.
 */
export type ArchiveIdentity = {
  build: number;
  version: string;
  telemetry: TelemetryMode;
  commit: string;
  xcode: string;
  localConfig: string;
};

const ARCHIVE_IDENTITY = "archive-identity.json";

/**
 * The newest `testflight-*` build directory whose verified archive matches `want` exactly
 * (build number, marketing version, telemetry mode, source commit, Xcode, Local.xcconfig), or null. A retry after a failed upload, or an upload
 * after `--build-only`, then skips the 4-5 minute archive and export.
 */
export function findReusableArchive(buildRoot: string, want: ArchiveIdentity): string | null {
  if (!fs.existsSync(buildRoot)) return null;
  const candidates = fs
    .readdirSync(buildRoot)
    .filter((name) => name.startsWith("testflight-"))
    .sort()
    .reverse();
  for (const name of candidates) {
    const dir = path.join(buildRoot, name);
    try {
      const have = JSON.parse(fs.readFileSync(path.join(dir, ARCHIVE_IDENTITY), "utf8")) as ArchiveIdentity;
      if (
        have.build === want.build &&
        have.version === want.version &&
        have.telemetry === want.telemetry &&
        have.commit === want.commit &&
        have.xcode === want.xcode &&
        have.localConfig === want.localConfig &&
        fs.existsSync(path.join(dir, "Oppi.xcarchive"))
      ) {
        return dir;
      }
    } catch {
      // No identity: archived before this existed, or from a dirty tree.
    }
  }
  return null;
}

/** sha256 of clients/apple/Local.xcconfig (gitignored, included by Base.xcconfig), or "absent". */
function localConfigDigest(): string {
  const file = path.join(APPLE_DIR, "Local.xcconfig");
  return fs.existsSync(file) ? crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex") : "absent";
}

/**
 * Puts the prebuilt XCFrameworks the archive links into Vendor/, under the lock that sim-pool
 * builds in this checkout take too.
 */
function ensurePrebuiltFrameworks(): void {
  const install = spawnSync(path.join(APPLE_DIR, "scripts", "ensure-prebuilt-frameworks.sh"), {
    encoding: "utf8",
  });
  if (install.status !== 0) die(`ensure-prebuilt-frameworks.sh failed:\n${install.stderr || install.stdout}`);
}

/**
 * Makes server/node_modules match the lockfile (a no-op when it does): the archive's
 * ArchitectureBoundaries build phase imports them and fails in a worktree that has none.
 */
function ensureServerDeps(): void {
  const script = path.join(REPO_ROOT, "server", "scripts", "ensure-installed-deps.mjs");
  const install = spawnSync("node", [script], { stdio: ["ignore", "inherit", "inherit"] });
  if (install.status !== 0) die("ensure-installed-deps.mjs failed; see its output above");
}

/** HEAD's commit when the checkout has no changes at all (untracked files included), else null. */
function cleanSourceCommit(): string | null {
  const status = spawnSync("git", ["-C", REPO_ROOT, "status", "--porcelain"], { encoding: "utf8" });
  if (status.status !== 0 || status.stdout.trim() !== "") return null;
  const head = spawnSync("git", ["-C", REPO_ROOT, "rev-parse", "HEAD"], { encoding: "utf8" });
  return head.status === 0 ? head.stdout.trim() : null;
}

/**
 * Marks the commit an uploaded build was archived from with the local tag `testflight/<build>`,
 * the baseline the next build's changes are counted from. Never pushed.
 */
function tagUploadedSource(build: number, commit: string | null): void {
  if (!commit) return;
  const tag = spawnSync("git", ["-C", REPO_ROOT, "tag", "-f", `testflight/${build}`, commit], { encoding: "utf8" });
  if (tag.status === 0) console.log(`Tagged testflight/${build} at ${commit}.`);
  else console.warn(`warning: could not tag testflight/${build}: ${tag.stderr.trim()}`);
}

/** External testers and Beta App Review get only a build recorded as archived in public telemetry mode. */
function refuseNonPublicBuild(buildNumber: string): void {
  const refusal = publicUseRefusalFor(REPO_ROOT, buildNumber);
  if (refusal) die(`Refusing: ${refusal}.`);
}

/** Records an uploaded build's telemetry mode, which the external and App Store steps check. */
function recordUpload(coordinates: ArchiveCoordinates, commit: string | null): void {
  const file = uploadRecordFile(REPO_ROOT);
  appendUploadRecord(file, { ...coordinates, commit, at: new Date().toISOString() });
  console.log(`Recorded build ${coordinates.build} as telemetry ${coordinates.telemetry} in ${file}.`);
}

async function cmdBuild(opts: {
  bump: boolean;
  buildOnly: boolean;
  explicitBuild: string;
  marketingVersion: string;
  telemetry: TelemetryMode;
}): Promise<void> {
  const { bump, buildOnly, explicitBuild, telemetry } = opts;

  // generate-project.sh would put that checkout in the archive, and -onlyUsePackageVersionsFromResolvedFile
  // does not check path packages.
  if (process.env.YUWPKIT_PATH)
    die("YUWPKIT_PATH is set: unset YUWPKIT_PATH; releases build the tagged kit.");

  // Validate credentials for App Store Connect upload/export signing.
  const { issuerId: credentialIssuerId, keyPath: credentialKeyPath } = creds();
  if (!credentialIssuerId)
    die("ASC_ISSUER_ID not set and ~/.appstoreconnect/issuer_id not found");
  if (!fs.existsSync(credentialKeyPath))
    die(`API key not found at ${credentialKeyPath}`);

  const developerDir = useReleaseXcodeToolchain(process.env);
  const xcodeVersion = readXcodeVersion(process.env);

  // Step 1: Build coordinates, passed to the archive as build settings; project.yml stays as committed.
  const projectBuild = Number(readProjectSetting("CURRENT_PROJECT_VERSION"));
  let newBuild: number;
  if (explicitBuild) {
    newBuild = parseInt(explicitBuild, 10);
    if (isNaN(newBuild)) die(`Invalid build number: ${explicitBuild}`);
  } else if (bump) {
    newBuild = nextIosReleaseBuild(projectBuild, readLastShippedIosBuild(REPO_ROOT));
  } else {
    die("Specify --bump or --build-number <N>");
    return; // unreachable but satisfies TS
  }
  const coordinates: ArchiveCoordinates = {
    build: newBuild,
    version: opts.marketingVersion || readProjectSetting("MARKETING_VERSION"),
    telemetry,
  };

  const { keyPath, keyId, issuerId } = creds();
  ensurePrebuiltFrameworks();
  const sourceCommit = cleanSourceCommit();
  const reusable =
    !buildOnly && sourceCommit
      ? findReusableArchive(path.join(APPLE_DIR, "build"), {
          ...coordinates,
          commit: sourceCommit,
          xcode: xcodeVersion,
          localConfig: localConfigDigest(),
        })
      : null;
  if (reusable) {
    console.log("=== Oppi TestFlight Upload (verified archive reused) ===");
    console.log(`Archive of build ${newBuild} at ${sourceCommit} with this Xcode: ${reusable}`);
    await uploadArchive(reusable, path.join(reusable, "Oppi.xcarchive"), { keyPath, keyId, issuerId });
    recordUpload(coordinates, sourceCommit);
    tagUploadedSource(newBuild, sourceCommit);
    console.log(`=== TestFlight build ${newBuild} uploaded ===`);
    return;
  }

  // Only an archive build needs them.
  ensureServerDeps();

  const buildDir = path.join(APPLE_DIR, "build", `testflight-${timestamp()}`);
  const archivePath = path.join(buildDir, "Oppi.xcarchive");
  const exportPath = path.join(buildDir, "export");

  console.log("=== Oppi TestFlight Build ===");
  console.log(xcodeVersion);
  console.log(`DEVELOPER_DIR: ${developerDir}`);
  console.log(`Build:        ${coordinates.version} (${newBuild}), project.yml has ${projectBuild}`);
  console.log(`Telemetry:    ${telemetry}`);
  console.log(`Build dir:    ${buildDir}`);
  console.log();

  // Step 3: Generate Xcode project. DEVELOPER_DIR was set above; xcodegen inherits it.
  console.log("--- Step 3: Generating Xcode project ---");
  $.cwd(APPLE_DIR);
  await $`/bin/bash ${path.join(APPLE_DIR, "scripts", "generate-project.sh")}`;
  console.log("Done.");
  // The source this archive is built from; it must still be the checkout after verification.
  const archiveSourceCommit = cleanSourceCommit();
  const archiveLocalConfig = localConfigDigest();

  // Step 4: Archive
  console.log("--- Step 4: Archiving Oppi (Release, iOS device) ---");
  fs.mkdirSync(buildDir, { recursive: true });

  await runXcodebuild(
    [
      "archive",
      "-project",
      "Oppi.xcodeproj",
      "-scheme",
      "Oppi",
      "-archivePath",
      archivePath,
      "-configuration",
      "Release",
      "-destination",
      "generic/platform=iOS",
      // Ship exactly the tracked pins (clients/apple/Package.resolved): a project.yml change
      // they do not satisfy fails here instead of resolving new versions into the archive.
      "-onlyUsePackageVersionsFromResolvedFile",
      // The archive signs too: a new capability (Time Sensitive) needs the App Store Connect key
      // to update the App ID and profile, since this Mac has no Xcode account.
      "-allowProvisioningUpdates",
      "-authenticationKeyPath",
      credentialKeyPath,
      "-authenticationKeyID",
      creds().keyId,
      "-authenticationKeyIssuerID",
      credentialIssuerId,
      ...archiveBuildSettings(coordinates),
    ],
    path.join(buildDir, "archive.log"),
    20,
  );

  if (!fs.existsSync(archivePath)) {
    die(`Archive failed — ${archivePath} not found.`);
  }
  console.log("Archive created.");

  // The build settings reached every bundle: no telemetry mode, build or version by accident.
  const infoProblems = archivedInfoProblems(archivedBundles(archivePath), coordinates);
  if (infoProblems.length > 0) die(`Archived Info.plist check failed:\n${infoProblems.join("\n")}`);
  console.log(
    `OK archived bundles carry ${coordinates.version} (${newBuild}); Oppi.app OPPITelemetryMode = ${telemetry}`,
  );

  // Step 5: Export the IPA locally and assert its signed entitlements. The upload
  // path exports with destination=upload, which has no local IPA to inspect, so it
  // must pass this check first.
  console.log("--- Step 5: Exporting IPA (local, no upload) ---");
  const localPlist = path.join(buildDir, "ExportOptions-local.plist");
  fs.writeFileSync(
    localPlist,
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>uploadSymbols</key>
    <true/>
</dict>
</plist>`,
  );

  await runXcodebuild(
    [
      "-exportArchive",
      "-archivePath",
      archivePath,
      "-exportPath",
      exportPath,
      "-exportOptionsPlist",
      localPlist,
      "-allowProvisioningUpdates",
      "-authenticationKeyPath",
      keyPath,
      "-authenticationKeyID",
      keyId,
      "-authenticationKeyIssuerID",
      issuerId,
    ],
    path.join(buildDir, "export.log"),
    10,
  );
  console.log(`IPA exported to: ${exportPath}/`);

  console.log("--- Step 6: Verifying exported entitlements ---");
  try {
    const { app, notificationService, expected } = verifyExportedIpa(
      exportPath,
      APPLE_DIR,
    );
    console.log(
      `OK Oppi.app ${APS_ENVIRONMENT} = ${app[APS_ENVIRONMENT]}\n` +
        `OK Oppi.app ${APP_GROUPS} = ${JSON.stringify(app[APP_GROUPS])} (expected ${expected.appGroup})\n` +
        `OK OppiNotificationService ${APP_GROUPS} = ${JSON.stringify(notificationService[APP_GROUPS])}\n` +
        `OK Oppi.app ${TIME_SENSITIVE} = ${app[TIME_SENSITIVE]}`,
    );
  } catch (error) {
    die(error instanceof Error ? error.message : String(error));
  }

  // Record what this verified archive is, if the source was clean after the bump and
  // xcodegen and did not move while archiving (a landing can fast-forward the checkout), so a
  // later upload of the same build from the same commit can reuse it.
  const verifiedSource =
    archiveSourceCommit &&
    cleanSourceCommit() === archiveSourceCommit &&
    localConfigDigest() === archiveLocalConfig
      ? archiveSourceCommit
      : null;
  if (verifiedSource) {
    const identity: ArchiveIdentity = {
      ...coordinates,
      commit: archiveSourceCommit,
      xcode: xcodeVersion,
      localConfig: archiveLocalConfig,
    };
    fs.writeFileSync(path.join(buildDir, ARCHIVE_IDENTITY), `${JSON.stringify(identity, null, 2)}\n`);
  }

  if (!buildOnly) {
    await uploadArchive(buildDir, archivePath, { keyPath, keyId, issuerId });
    recordUpload(coordinates, verifiedSource);
    tagUploadedSource(newBuild, verifiedSource);
  }

  // Summary
  console.log();
  console.log(`=== TestFlight build ${newBuild} complete ===`);
  console.log(`Archive:  ${archivePath}`);
  if (fs.existsSync(exportPath)) {
    console.log(`Export:   ${exportPath}/`);
  }
  if (!buildOnly) {
    console.log("Status:   Uploaded to App Store Connect");
    console.log();
    console.log(
      `Next: check TestFlight in App Store Connect for build ${newBuild}`,
    );
  }
}

async function uploadArchive(
  buildDir: string,
  archivePath: string,
  key: { keyPath: string; keyId: string; issuerId: string },
): Promise<void> {
  console.log("--- Step 7: Exporting + uploading to App Store Connect ---");
  // A reused archive's directory may hold an earlier attempt's upload output.
  const attempt = fs.existsSync(path.join(buildDir, "upload")) ? `upload-${timestamp()}` : "upload";
  const uploadPath = path.join(buildDir, attempt);
  const exportPlist = path.join(APPLE_DIR, "ExportOptions-AppStore.plist");
  await runXcodebuild(
    [
      "-exportArchive",
      "-archivePath",
      archivePath,
      "-exportPath",
      uploadPath,
      "-exportOptionsPlist",
      exportPlist,
      "-allowProvisioningUpdates",
      "-authenticationKeyPath",
      key.keyPath,
      "-authenticationKeyID",
      key.keyId,
      "-authenticationKeyIssuerID",
      key.issuerId,
    ],
    path.join(buildDir, `${attempt}.log`),
    20,
  );
  console.log("Upload complete.");
}

// ── Usage tracking commands ──

type UsagePeriod = "P7D" | "P30D" | "P90D" | "P365D";

type UsagePeriodSummary = {
  sessions: number;
  active: number;
  totalTesters: number;
  crashes: number;
  feedback: number;
  sessionsFloor?: number;
  activeFloor?: number;
  note?: string;
};

type UsageEntry = {
  id: string;
  sessions: number;
  crashes: number;
  feedback: number;
  periodSessions?: Partial<Record<UsagePeriod, number>>;
};

type TesterDetails = {
  id: string;
  inviteType: string;
  email: string | null;
  firstName: string | null;
  lastName: string | null;
};

type UsageConcentration = {
  top1Sessions: number;
  top1Share: number;
  top2Sessions: number;
  top2Share: number;
  withoutTopSessions: number;
  withoutTopActive: number;
};

type UsageSnapshot = {
  date?: string;
  capturedAt?: string;
  scope?: "app";
  source?: string;
  note?: string;
  periods?: Partial<Record<UsagePeriod, UsagePeriodSummary>>;
  topTesters?: UsageEntry[];
  concentration?: Partial<Record<UsagePeriod, UsageConcentration>>;
};

const USAGE_PERIODS: UsagePeriod[] = ["P7D", "P30D", "P90D", "P365D"];

const testerDetailsCache = new Map<string, Promise<TesterDetails>>();

function usageNumber(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) ? value : 0;
}

function usageShare(part: number, total: number): number {
  return total > 0 ? (part / total) * 100 : 0;
}

function formatShare(value: number): string {
  return `${value.toFixed(1)}%`;
}

function concentrationFor(
  entries: UsageEntry[],
  totalSessions: number,
): UsageConcentration {
  const activeEntries = entries.filter((entry) => entry.sessions > 0);
  const top1Sessions = activeEntries[0]?.sessions ?? 0;
  const top2Sessions = activeEntries
    .slice(0, 2)
    .reduce((sum, entry) => sum + entry.sessions, 0);
  return {
    top1Sessions,
    top1Share: usageShare(top1Sessions, totalSessions),
    top2Sessions,
    top2Share: usageShare(top2Sessions, totalSessions),
    withoutTopSessions: Math.max(0, totalSessions - top1Sessions),
    withoutTopActive: activeEntries.length > 0 ? activeEntries.length - 1 : 0,
  };
}

function readUsageSnapshots(): UsageSnapshot[] {
  if (!fs.existsSync(USAGE_TRACKING_FILE)) return [];
  const raw = fs.readFileSync(USAGE_TRACKING_FILE, "utf-8").trim();
  if (!raw) return [];

  const snapshots: UsageSnapshot[] = [];
  for (const line of raw.split("\n")) {
    try {
      snapshots.push(JSON.parse(line));
    } catch {
      // Keep history best-effort; one bad manual edit should not hide all snapshots.
    }
  }
  return snapshots;
}

function snapshotLabel(snapshot: UsageSnapshot): string {
  if (snapshot.capturedAt) {
    return snapshot.capturedAt.slice(0, 16).replace("T", " ");
  }
  return snapshot.date || "unknown";
}

function snapshotConcentration(
  snapshot: UsageSnapshot,
  period: UsagePeriod,
): UsageConcentration {
  const stored = snapshot.concentration?.[period];
  if (stored) return stored;

  const summary = snapshot.periods?.[period];
  const topTesters = snapshot.topTesters ?? [];
  const top1Sessions = topTesters[0]?.sessions ?? 0;
  const top2Sessions = topTesters
    .slice(0, 2)
    .reduce((sum, entry) => sum + (entry.sessions ?? 0), 0);
  const totalSessions = summary?.sessions ?? 0;
  return {
    top1Sessions,
    top1Share: usageShare(top1Sessions, totalSessions),
    top2Sessions,
    top2Share: usageShare(top2Sessions, totalSessions),
    withoutTopSessions: Math.max(0, totalSessions - top1Sessions),
    withoutTopActive: Math.max(
      0,
      (summary?.active ?? 0) - (top1Sessions > 0 ? 1 : 0),
    ),
  };
}

async function getTesterDetails(testerId: string): Promise<TesterDetails> {
  let pending = testerDetailsCache.get(testerId);
  if (!pending) {
    pending = (async () => {
      const resp = await ascApi(`/v1/betaTesters/${testerId}`);
      const attr = resp.data?.attributes || {};
      return {
        id: testerId,
        inviteType: attr.inviteType || "UNKNOWN",
        email: attr.email || null,
        firstName: attr.firstName || null,
        lastName: attr.lastName || null,
      } as TesterDetails;
    })();
    testerDetailsCache.set(testerId, pending);
  }
  return pending;
}

async function getTesterDetailsSafe(testerId: string): Promise<TesterDetails> {
  try {
    return await getTesterDetails(testerId);
  } catch {
    return {
      id: testerId,
      inviteType: "UNKNOWN",
      email: null,
      firstName: null,
      lastName: null,
    };
  }
}

function formatTesterLabel(details: TesterDetails): string {
  const fullName = [details.firstName, details.lastName]
    .filter(Boolean)
    .join(" ")
    .trim();
  if (details.email) {
    return fullName ? `${fullName} <${details.email}>` : details.email;
  }
  return `${details.id.substring(0, 16)}...`;
}

async function getAppTesterUsageRaw(
  appId: string,
  period: UsagePeriod,
  limit = 200,
): Promise<any> {
  return await ascApi(
    `/v1/apps/${appId}/metrics/betaTesterUsages?groupBy=betaTesters&period=${period}&limit=${limit}`,
  );
}

function usageEntryFromMetric(entry: any): UsageEntry {
  let sessions = 0,
    crashes = 0,
    feedback = 0;
  for (const point of entry.dataPoints || []) {
    const values = point.values || {};
    sessions += usageNumber(values.sessionCount);
    crashes += usageNumber(values.crashCount);
    feedback += usageNumber(values.feedbackCount);
  }

  return {
    id: entry.dimensions?.betaTesters?.data?.id || "",
    sessions,
    crashes,
    feedback,
  };
}

function markP30DLowerBound(
  periods: Record<UsagePeriod, UsagePeriodSummary>,
): void {
  const p7 = periods.P7D;
  const p30 = periods.P30D;
  if (!p7 || !p30) return;

  if (p30.sessions === 0 && p7.sessions > 0) {
    p30.sessionsFloor = p7.sessions;
    p30.activeFloor = p7.active;
    p30.note = `Apple returned zero P30D sessions while P7D has ${p7.sessions}; showing P7D as the lower bound.`;
  }
}

async function fetchUsageEntries(
  appId: string,
  period: UsagePeriod,
): Promise<UsageEntry[]> {
  const resp = await getAppTesterUsageRaw(appId, period, 200);
  const entries = (resp.data || []).map(usageEntryFromMetric);
  entries.sort((a: UsageEntry, b: UsageEntry) => b.sessions - a.sessions);
  return entries;
}

async function fetchUsageSummary(appId: string): Promise<{
  periods: Record<UsagePeriod, UsagePeriodSummary>;
  entriesByPeriod: Record<UsagePeriod, UsageEntry[]>;
  concentration: Record<UsagePeriod, UsageConcentration>;
  topTesters: UsageEntry[];
}> {
  const periods = {} as Record<UsagePeriod, UsagePeriodSummary>;
  const entriesByPeriod = {} as Record<UsagePeriod, UsageEntry[]>;
  const concentration = {} as Record<UsagePeriod, UsageConcentration>;

  for (const period of USAGE_PERIODS) {
    const entries = await fetchUsageEntries(appId, period);
    const sessions = entries.reduce((sum, entry) => sum + entry.sessions, 0);
    const crashes = entries.reduce((sum, entry) => sum + entry.crashes, 0);
    const feedback = entries.reduce((sum, entry) => sum + entry.feedback, 0);
    const active = entries.filter((entry) => entry.sessions > 0).length;

    periods[period] = {
      sessions,
      active,
      totalTesters: entries.length,
      crashes,
      feedback,
    };
    entriesByPeriod[period] = entries;
    concentration[period] = concentrationFor(entries, sessions);
  }
  markP30DLowerBound(periods);

  const p30TopTesters = entriesByPeriod.P30D.filter(
    (entry) => entry.sessions > 0,
  );
  const fallbackTopTesters =
    p30TopTesters.length > 0
      ? p30TopTesters
      : entriesByPeriod.P7D.filter((entry) => entry.sessions > 0);

  return {
    periods,
    entriesByPeriod,
    concentration,
    topTesters: fallbackTopTesters.slice(0, 15),
  };
}

function formatPeriodRow(label: UsagePeriod, data: UsagePeriodSummary): string {
  const sessions =
    data.sessionsFloor !== undefined
      ? `>=${data.sessionsFloor}`
      : String(data.sessions);
  const active =
    data.activeFloor !== undefined
      ? `>=${data.activeFloor}/${data.totalTesters}`
      : `${data.active}/${data.totalTesters}`;
  const parts = [label.padEnd(6), sessions.padStart(8), active.padStart(10)];
  if (data.crashes) parts.push(String(data.crashes).padStart(4) + " crash");
  if (data.feedback) parts.push(String(data.feedback).padStart(4) + " fb");
  if (data.note) parts.push("*");
  return parts.join("  ");
}

async function cmdUsage(save: boolean): Promise<void> {
  const appId = await findApp();
  const now = new Date();
  const today = now.toISOString().slice(0, 10);
  const { periods, entriesByPeriod, concentration, topTesters } =
    await fetchUsageSummary(appId);

  console.log(`TestFlight App Usage — ${today}`);
  console.log(
    "Source: /v1/apps/{appId}/metrics/betaTesterUsages grouped by beta tester.",
  );
  console.log(
    "Scope: exact app-level TestFlight activity by period; not build-specific; excludes local dev/Xcode installs.",
  );
  console.log();
  console.log("Period  Sessions  Active     Extras");
  console.log("------  --------  --------   ------");
  for (const p of USAGE_PERIODS) {
    console.log(formatPeriodRow(p, periods[p]));
  }

  const notedPeriods = USAGE_PERIODS.filter((period) => periods[period].note);
  if (notedPeriods.length > 0) {
    console.log();
    for (const period of notedPeriods) {
      console.log(`* ${period}: ${periods[period].note}`);
    }
  }

  console.log();
  console.log(
    "Next: run `bun scripts/release/apple/testflight.ts usage-testers P7D` for exact per-tester counts.",
  );

  if (save) {
    const existingSnapshots = readUsageSnapshots();
    const sameDayCount = existingSnapshots.filter(
      (snapshot) => snapshot.date === today,
    ).length;
    const snapshot: UsageSnapshot = {
      date: today,
      capturedAt: now.toISOString(),
      scope: "app",
      source:
        "/v1/apps/{appId}/metrics/betaTesterUsages?groupBy=betaTesters&period=...",
      note: "App-level TestFlight usage. Not build-specific. Excludes local dev/Xcode installs.",
      periods,
      concentration,
      topTesters: topTesters.slice(0, 5),
    };
    const dir = path.dirname(USAGE_TRACKING_FILE);
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
    fs.appendFileSync(
      USAGE_TRACKING_FILE,
      JSON.stringify(snapshot) + "\n",
      "utf-8",
    );
    console.log(`\nSaved snapshot to ${USAGE_TRACKING_FILE}`);
    if (sameDayCount > 0) {
      console.log(
        `Note: ${sameDayCount + 1} snapshots now recorded for ${today}.`,
      );
    }
  }
}

async function cmdUsageTesters(
  period: UsagePeriod,
  excludeTop: boolean,
): Promise<void> {
  const appId = await findApp();
  let entries = await fetchUsageEntries(appId, period);
  let displayPeriod = period;
  let lowerBoundNote = "";

  if (period === "P30D" && entries.every((entry) => entry.sessions === 0)) {
    const p7Entries = await fetchUsageEntries(appId, "P7D");
    const p7Total = p7Entries.reduce((sum, entry) => sum + entry.sessions, 0);
    if (p7Total > 0) {
      entries = p7Entries;
      displayPeriod = "P7D";
      lowerBoundNote = `Apple returned zero P30D sessions; showing P7D as a lower bound for the requested P30D window.`;
    }
  }

  let display = entries;
  if (excludeTop && entries.length > 0) {
    display = entries.slice(1);
  }

  const total = display.reduce((s, e) => s + e.sessions, 0);
  const active = display.filter((e) => e.sessions > 0).length;
  const activeWithDetails = await Promise.all(
    display
      .filter((e) => e.sessions > 0)
      .map(async (entry) => {
        const details = await getTesterDetailsSafe(entry.id);
        return {
          ...entry,
          inviteType: details.inviteType,
          email: details.email,
          firstName: details.firstName,
          lastName: details.lastName,
          anonymous: !details.email,
          displayName: formatTesterLabel(details),
        };
      }),
  );

  console.log(`TestFlight app testers — ${period}`);
  console.log(
    "Source: /v1/apps/{appId}/metrics/betaTesterUsages grouped by beta tester.",
  );
  console.log(
    "Scope: exact app-level per-tester counts for this period; not build-specific.",
  );
  if (lowerBoundNote) {
    console.log(`Note: ${lowerBoundNote}`);
  }
  const totalLabel = lowerBoundNote ? `>=${total}` : String(total);
  const activeLabel = lowerBoundNote
    ? `>=${active}/${display.length}`
    : `${active}/${display.length}`;
  console.log(
    `Total: ${totalLabel} sessions, ${activeLabel} active${displayPeriod !== period ? ` (${displayPeriod} data)` : ""}`,
  );
  if (excludeTop && entries.length > 0) {
    console.log(`(excluding top tester: ${entries[0].sessions} sessions)`);
  } else if (excludeTop) {
    console.log("(no testers to exclude)");
  }
  console.log();
  for (const e of activeWithDetails) {
    let extra = "";
    if (e.crashes) extra += `  crash:${e.crashes}`;
    if (e.feedback) extra += `  fb:${e.feedback}`;
    const invite = String(e.inviteType || "UNKNOWN").padEnd(12);
    console.log(
      `  ${String(e.sessions).padStart(5)}  ${invite} ${e.displayName}${extra}`,
    );
  }
  const inactive = display.filter((e) => e.sessions === 0).length;
  if (inactive > 0) {
    console.log(`  ... and ${inactive} testers with 0 sessions`);
  }
}

async function cmdUsageTestersRaw(
  periodArg?: string,
  limitArg?: string,
): Promise<void> {
  const requestedPeriod = periodArg as UsagePeriod | undefined;
  const period =
    requestedPeriod && USAGE_PERIODS.includes(requestedPeriod)
      ? requestedPeriod
      : "P7D";
  const limit = limitArg ? parseInt(limitArg, 10) : 20;
  if (isNaN(limit) || limit < 1 || limit > 200) {
    die("usage-testers-raw limit must be between 1 and 200");
  }

  const appId = await findApp();
  const raw = await getAppTesterUsageRaw(appId, period, limit);
  console.log(
    JSON.stringify(
      {
        appId,
        period,
        endpoint: `/v1/apps/${appId}/metrics/betaTesterUsages?period=${period}&groupBy=betaTesters&limit=${limit}`,
        raw,
      },
      null,
      2,
    ),
  );
}

async function cmdUsageHistory(limit: number): Promise<void> {
  const snapshots = readUsageSnapshots();
  if (snapshots.length === 0) {
    console.log(
      `No tracking data yet. Run \`bun testflight.ts usage --save\` to start.`,
    );
    return;
  }

  if (limit > 0) {
    snapshots.splice(0, Math.max(0, snapshots.length - limit));
  }

  console.log(
    "Captured          P7D       P30D      P90D      P365D     Active30   Top1",
  );
  console.log(
    "----------------  --------  --------  --------  --------  --------   ------",
  );

  let prev: UsageSnapshot | null = null;
  for (const s of snapshots) {
    const p7 = s.periods?.P7D;
    const p30 = s.periods?.P30D;
    const p90 = s.periods?.P90D;
    const p365 = s.periods?.P365D;
    const c30 = snapshotConcentration(s, "P30D");

    let line = [
      snapshotLabel(s).padEnd(16),
      String(p7?.sessions || 0).padStart(8),
      String(p30?.sessions || 0).padStart(8),
      String(p90?.sessions || 0).padStart(8),
      String(p365?.sessions || 0).padStart(8),
      `${p30?.active ?? 0}/${p30?.totalTesters ?? 0}`.padStart(8),
      formatShare(c30.top1Share).padStart(6),
    ].join("  ");

    if (prev) {
      const prevP30 = prev.periods?.P30D?.sessions || 0;
      const delta30 = (p30?.sessions || 0) - prevP30;
      line += `  (P30D Δ ${delta30 >= 0 ? "+" : ""}${delta30})`;
    }
    console.log(line);
    prev = s;
  }
}

// ── Help ──

function printHelp(): void {
  console.log(`testflight.ts — Archive and upload Oppi builds with explicit TestFlight distribution steps.
Archives use Xcode 27.1 (/Applications/Xcode-27.1.app, or DEVELOPER_DIR) and log \`xcodebuild -version\`.

Build commands:
  bun testflight.ts --bump                            Next release build after origin/main's project.yml, archive, upload
  bun testflight.ts --build-number 44                 Explicit build number, archive, upload
  bun testflight.ts --build-number 44 --build-only    Archive + export IPA only (no upload)
    --marketing-version 1.2.2                         Version to archive (default: project.yml's)
    --telemetry-mode internal|public                  OPPITelemetryMode to archive (default: public)
  Build number, version and telemetry mode are archive build settings, checked in every archived
  Info.plist; project.yml is not rewritten, so a clean checkout stays clean and is tagged testflight/<N>.
  Each upload's telemetry mode is recorded in the main checkout's .internal/; add-external-groups and
  submit-beta-review refuse a build recorded internal, or a build from ${FIRST_RECORDED_BUILD} on with no record.

Distribution commands:
  bun testflight.ts sync-internal <build> [file] [locale]        Sync brief What to Test + Internal Testers only
  bun testflight.ts add-external-groups <build> "Group" [...]    Add explicit external groups; does not submit review
  bun testflight.ts submit-beta-review <build>                   Submit external beta review explicitly

Read/update commands:
  bun testflight.ts list-builds                                             List recent builds from ASC
  bun testflight.ts build-usage [build]                                     Exact build aggregate from ASC (latest if omitted)
  bun testflight.ts build-usage-raw [build]                                 Raw JSON from /v1/builds/{id}/metrics/betaBuildUsages
  bun testflight.ts show-what-to-test [build] [locale]                      Show current What to Test text
  bun testflight.ts set-what-to-test <build> [file] [locale]                Update What to Test from a file

Usage tracking:
  bun testflight.ts usage [--save]                    Exact app-level TestFlight usage summary across all periods
  bun testflight.ts usage-testers [period] [--no-top] Exact app-level per-tester counts (default P7D, --no-top excludes top)
  bun testflight.ts usage-testers-raw [period] [limit] Raw JSON from /v1/apps/{id}/metrics/betaTesterUsages
  bun testflight.ts usage-history [limit]             Show saved app-wide snapshots with session deltas

Options:
  --help, -h                                                    Show this help`);
}

// ── Main ──

async function main(): Promise<void> {
  const args = process.argv.slice(2);

  if (args.length === 0 || args.includes("--help") || args.includes("-h")) {
    printHelp();
    process.exit(args.length === 0 ? 1 : 0);
  }

  // Standalone commands
  if (args[0] === "list-builds") {
    await cmdListBuilds();
    return;
  }

  if (args[0] === "build-usage") {
    await cmdBuildUsage(args[1]);
    return;
  }

  if (args[0] === "build-usage-raw") {
    await cmdBuildUsageRaw(args[1]);
    return;
  }

  if (args[0] === "sync-internal") {
    await cmdSyncInternal(
      args[1],
      args[2],
      args[3] || DEFAULT_WHAT_TO_TEST_LOCALE,
    );
    return;
  }

  if (args[0] === "add-external-groups") {
    await cmdAddExternalGroups(args[1], args.slice(2));
    return;
  }

  if (args[0] === "submit-beta-review") {
    await cmdSubmitBetaReview(args[1]);
    return;
  }

  if (["sync-followup", "submit-external"].includes(args[0])) {
    die(
      `${args[0]} was removed. Use sync-internal, add-external-groups, and submit-beta-review as separate actions.`,
    );
  }

  if (args[0] === "show-what-to-test") {
    await cmdShowWhatToTest(args[1], args[2] || DEFAULT_WHAT_TO_TEST_LOCALE);
    return;
  }

  if (args[0] === "set-what-to-test") {
    await cmdSetWhatToTest(
      args[1],
      args[2],
      args[3] || DEFAULT_WHAT_TO_TEST_LOCALE,
    );
    return;
  }

  if (args[0] === "usage") {
    const save = args.includes("--save");
    await cmdUsage(save);
    return;
  }

  if (args[0] === "usage-testers") {
    const requestedPeriod = args[1] as UsagePeriod | undefined;
    const period =
      requestedPeriod && USAGE_PERIODS.includes(requestedPeriod)
        ? requestedPeriod
        : "P7D";
    const excludeTop = args.includes("--no-top");
    await cmdUsageTesters(period, excludeTop);
    return;
  }

  if (args[0] === "usage-testers-raw") {
    await cmdUsageTestersRaw(args[1], args[2]);
    return;
  }

  if (args[0] === "usage-history") {
    const limit = parseInt(args[1], 10) || 0;
    await cmdUsageHistory(limit);
    return;
  }

  // Build flow: parse flags
  let bump = false;
  let buildOnly = false;
  let explicitBuild = "";
  let marketingVersion = "";
  // Release's default, made explicit so every archive states and checks its mode.
  let telemetry: TelemetryMode = "public";

  let i = 0;
  while (i < args.length) {
    switch (args[i]) {
      case "--bump":
        bump = true;
        i++;
        break;
      case "--build-only":
        buildOnly = true;
        i++;
        break;
      case "--build-number":
        explicitBuild = args[i + 1] || die("--build-number requires a value");
        i += 2;
        break;
      case "--marketing-version":
        marketingVersion = args[i + 1] || die("--marketing-version requires a value");
        if (!/^\d+(\.\d+){0,2}$/.test(marketingVersion)) die(`Invalid marketing version: ${marketingVersion}`);
        i += 2;
        break;
      case "--telemetry-mode": {
        const mode = args[i + 1];
        if (!TELEMETRY_MODES.includes(mode as TelemetryMode)) {
          die(`--telemetry-mode takes ${TELEMETRY_MODES.join(" or ")}`);
        }
        telemetry = mode as TelemetryMode;
        i += 2;
        break;
      }
      case "--submit-external":
        die(
          "--submit-external was removed. Upload first, then use explicit distribution commands.",
        );
        break;
      default:
        die(`Unknown option: ${args[i]}`);
    }
  }

  if (!bump && !explicitBuild) {
    die("Specify --bump or --build-number <N>");
  }

  await cmdBuild({
    bump,
    buildOnly,
    explicitBuild,
    marketingVersion,
    telemetry,
  });
}

if (import.meta.main) {
  main().catch((err) => {
    console.error(err.message || err);
    process.exit(1);
  });
}
