#!/usr/bin/env bun
/**
 * app-store-candidate.ts — Read-only pick of the newest TestFlight build ready for the App Store.
 *
 *   bun scripts/release/apple/app-store-candidate.ts [--min-days 3] [--allow-crashes] [--json]
 *
 * A build is eligible when it is VALID, not expired, externally IN_BETA_TESTING,
 * uploaded at least `--min-days` days ago (default 3), its preReleaseVersion is
 * newer than the newest live App Store version, and its betaBuildUsages crash
 * count is 0 unless `--allow-crashes` is passed, and the app telemetry testers
 * sent from that exact build (`server/scripts/telemetry-review.ts --commit` on
 * the build's `testflight/<build>` source tag) has data from at least one device
 * and no app SLO over. No data is never a pass. It prints the build it would
 * prepare for the App Store, a reason for every rejected build, the live and
 * editable/in-review App Store versions, and the build's TestFlight feedback
 * count (crash and screenshot submissions filtered by build).
 *
 * Read-only guarantee: this script only performs GET requests and reads local telemetry.
 *
 * Auth is the same as asc.ts:
 *   ASC_KEY_ID / ~/.appstoreconnect/key_id
 *   ASC_ISSUER_ID / ~/.appstoreconnect/issuer_id
 *   ASC_KEY_PATH / ~/.appstoreconnect/AuthKey_<KEY_ID>.p8
 */

import * as crypto from "crypto";
import * as fs from "fs";
import * as path from "path";
import { spawnSync } from "node:child_process";

const ASC_BASE_URL = "https://api.appstoreconnect.apple.com";
const DEFAULT_BUNDLE_ID = process.env.ASC_BUNDLE_ID || "dev.chenda.Oppi";
const DEFAULT_PLATFORM = "IOS";
const DEFAULT_MIN_DAYS = 3;

/** App Store version states that mean the version is live. */
const LIVE_STATES = new Set(["READY_FOR_SALE", "READY_FOR_DISTRIBUTION"]);

/** App Store version states whose metadata can still change. */
const EDITABLE_STATES = new Set([
  "PREPARE_FOR_SUBMISSION",
  "DEVELOPER_REJECTED",
  "REJECTED",
  "METADATA_REJECTED",
  "INVALID_BINARY",
]);

/** App Store version states that mean review is under way. */
const REVIEW_STATES = new Set(["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW"]);

type Json = any;

function die(message: string): never {
  console.error(`Error: ${message}`);
  process.exit(1);
}

function readFileOr(path: string, fallback = ""): string {
  try {
    return fs.readFileSync(path, "utf-8");
  } catch {
    return fallback;
  }
}

let jwtCache: { token: string; exp: number } | null = null;

function jwt(): string {
  const now = Math.floor(Date.now() / 1000);
  if (jwtCache && jwtCache.exp - 60 > now) return jwtCache.token;

  const home = process.env.HOME || die("HOME is not set.");
  const keyId = (process.env.ASC_KEY_ID || readFileOr(`${home}/.appstoreconnect/key_id`)).trim();
  const issuerId = (process.env.ASC_ISSUER_ID || readFileOr(`${home}/.appstoreconnect/issuer_id`)).trim();
  if (!keyId) die("Missing ASC key ID (ASC_KEY_ID or ~/.appstoreconnect/key_id).");
  if (!issuerId) die("Missing ASC issuer ID (ASC_ISSUER_ID or ~/.appstoreconnect/issuer_id).");
  const keyPath = process.env.ASC_KEY_PATH || `${home}/.appstoreconnect/AuthKey_${keyId}.p8`;
  if (!fs.existsSync(keyPath)) die("ASC private key not found at the configured path.");

  const exp = now + 1200;
  const header = Buffer.from(JSON.stringify({ alg: "ES256", kid: keyId, typ: "JWT" })).toString("base64url");
  const payload = Buffer.from(
    JSON.stringify({ iss: issuerId, iat: now, exp, aud: "appstoreconnect-v1" }),
  ).toString("base64url");
  const sig = crypto.sign("sha256", Buffer.from(`${header}.${payload}`), {
    key: fs.readFileSync(keyPath, "utf-8"),
    dsaEncoding: "ieee-p1363",
  });
  jwtCache = { token: `${header}.${payload}.${sig.toString("base64url")}`, exp };
  return jwtCache.token;
}

class AscError extends Error {
  constructor(
    readonly status: number,
    readonly body: Json,
    method: string,
    url: string,
  ) {
    super(`ASC ${method} ${url.replace(ASC_BASE_URL, "")} → ${status}: ${JSON.stringify(body?.errors ?? body)}`);
  }
}

async function ascGet(pathOrUrl: string): Promise<Json> {
  const url = pathOrUrl.startsWith("https://") ? pathOrUrl : `${ASC_BASE_URL}${pathOrUrl}`;
  const res = await fetch(url, { method: "GET", headers: { Authorization: `Bearer ${jwt()}` } });
  const text = await res.text();
  const json = text ? JSON.parse(text) : null;
  if (!res.ok) throw new AscError(res.status, json, "GET", url);
  return json;
}

async function getAll(pathOrUrl: string): Promise<{ data: Json[]; included: Json[] }> {
  const data: Json[] = [];
  const included: Json[] = [];
  let next: string | null = pathOrUrl;
  while (next) {
    const page = await ascGet(next);
    data.push(...(page.data ?? []));
    included.push(...(page.included ?? []));
    next = page.links?.next ?? null;
  }
  return { data, included };
}

// MARK: - Selection (pure)

export type CandidateBuild = {
  id: string;
  buildNumber: string;
  marketingVersion: string;
  uploadedDate: string;
  processingState: string;
  expired: boolean;
  externalBuildState: string;
  crashCount: number;
  /** Candidate-only app telemetry; null until read (only for builds that pass every other check). */
  appTelemetry: AppTelemetry | null;
};

/** App SLO verdicts from the devices that ran exactly this build. */
export type AppTelemetry =
  | { commit: string; clientEvents: number; over: string[] }
  | { unavailable: string };

/** Reads a `telemetry-review.ts --commit <sha> --json` result: client events and the app metrics over their SLO. */
export function appTelemetryFromReview(commit: string, review: Json): AppTelemetry {
  const clientEvents = Object.values(review?.summary?.devices ?? {}).reduce(
    (sum: number, count) => sum + Number(count || 0),
    0,
  );
  const over = Object.entries(review?.metrics ?? {})
    .filter(([, metric]: [string, Json]) =>
      (metric?.devices ?? []).some((d: Json) => d.device !== "server" && d.status === "over"),
    )
    .map(([name]) => name)
    .sort();
  return { commit, clientEvents, over };
}

export type CandidateChoice = {
  build: CandidateBuild;
  eligible: boolean;
  reasons: string[];
};

export type CandidateSelection = {
  winner: CandidateBuild | null;
  considered: CandidateChoice[];
};

export type CandidateOptions = {
  minDays: number;
  allowCrashes: boolean;
  now: Date;
  /** Off only for the first pass, which picks the builds whose telemetry is worth reading. */
  requireAppTelemetry?: boolean;
};

/** Numeric dotted-version compare, so 1.10 is newer than 1.9. */
export function compareVersions(a: string, b: string): number {
  const parse = (value: string) =>
    value
      .trim()
      .replace(/^v/i, "")
      .split(/[-+]/)[0]
      .split(".")
      .map((part) => {
        const number = Number.parseInt(part, 10);
        return Number.isFinite(number) ? number : 0;
      });
  const left = parse(a);
  const right = parse(b);
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const difference = (left[i] ?? 0) - (right[i] ?? 0);
    if (difference !== 0) return difference < 0 ? -1 : 1;
  }
  return 0;
}

function ageInDays(uploadedDate: string, now: Date): number | null {
  const uploaded = Date.parse(uploadedDate);
  if (!Number.isFinite(uploaded)) return null;
  return (now.getTime() - uploaded) / 86_400_000;
}

function rejectionReasons(
  build: CandidateBuild,
  liveVersion: string | null,
  options: CandidateOptions,
): string[] {
  const reasons: string[] = [];
  if (build.processingState !== "VALID") reasons.push(`processing state ${build.processingState}`);
  if (build.expired) reasons.push("expired");
  if (build.externalBuildState !== "IN_BETA_TESTING") {
    reasons.push(`external build state ${build.externalBuildState}, not IN_BETA_TESTING`);
  }
  const age = ageInDays(build.uploadedDate, options.now);
  if (age === null) {
    reasons.push("uploaded date is missing or invalid");
  } else if (age < options.minDays) {
    reasons.push(`uploaded ${age.toFixed(1)} days ago; needs at least ${options.minDays}`);
  }
  if (liveVersion && compareVersions(build.marketingVersion, liveVersion) <= 0) {
    reasons.push(`version ${build.marketingVersion} is not newer than live ${liveVersion}`);
  }
  if (!options.allowCrashes && build.crashCount > 0) {
    reasons.push(`${build.crashCount} TestFlight crash(es)`);
  }
  if (options.requireAppTelemetry !== false) {
    const telemetry = build.appTelemetry;
    if (!telemetry) reasons.push("app telemetry not read");
    else if ("unavailable" in telemetry) reasons.push(`no app telemetry: ${telemetry.unavailable}`);
    else if (telemetry.clientEvents === 0) {
      reasons.push(`no app telemetry from any device on this build (${telemetry.commit}); no data is not a pass`);
    } else if (telemetry.over.length > 0) {
      reasons.push(`app SLO over on this build: ${telemetry.over.join(", ")}`);
    }
  }
  return reasons;
}

export function selectAppStoreCandidate(
  builds: CandidateBuild[],
  liveVersion: string | null,
  options: CandidateOptions,
): CandidateSelection {
  const considered = builds.map((build) => {
    const reasons = rejectionReasons(build, liveVersion, options);
    return { build, eligible: reasons.length === 0, reasons };
  });
  const eligible = considered.filter((choice) => choice.eligible).map((choice) => choice.build);
  eligible.sort((a, b) => {
    const version = compareVersions(b.marketingVersion, a.marketingVersion);
    if (version !== 0) return version;
    const buildNumber = Number.parseInt(b.buildNumber, 10) - Number.parseInt(a.buildNumber, 10);
    if (Number.isFinite(buildNumber) && buildNumber !== 0) return buildNumber;
    return b.uploadedDate.localeCompare(a.uploadedDate);
  });
  return { winner: eligible[0] ?? null, considered };
}

// MARK: - App Store Connect reads

async function findApp(bundleId: string): Promise<Json> {
  const apps = await ascGet(
    `/v1/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&fields[apps]=name,bundleId`,
  );
  return apps.data?.[0] ?? die(`No app with bundle ID ${bundleId}.`);
}

async function listVersions(appId: string, platform: string): Promise<Json[]> {
  const versions = await getAll(
    `/v1/apps/${appId}/appStoreVersions?filter[platform]=${platform}&limit=50` +
      `&fields[appStoreVersions]=versionString,appStoreState,appVersionState,createdDate`,
  );
  return versions.data;
}

async function listBuilds(appId: string): Promise<{ data: Json[]; included: Json[] }> {
  return getAll(
    `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=50` +
      `&include=preReleaseVersion,buildBetaDetail` +
      `&fields[builds]=version,processingState,uploadedDate,expirationDate,expired,preReleaseVersion,buildBetaDetail` +
      `&fields[preReleaseVersions]=version,platform` +
      `&fields[buildBetaDetails]=internalBuildState,externalBuildState`,
  );
}

async function versionBuildNumber(versionId: string): Promise<string | null> {
  const linked = await ascGet(`/v1/appStoreVersions/${versionId}/build?fields[builds]=version`);
  return linked.data?.attributes?.version ?? null;
}

async function buildCrashCount(buildId: string): Promise<number> {
  const usage = await ascGet(`/v1/builds/${buildId}/metrics/betaBuildUsages`);
  let latest: Json | null = null;
  for (const metric of usage.data ?? []) {
    for (const point of metric.dataPoints ?? []) {
      const key = String(point.end ?? point.start ?? "");
      const latestKey = String(latest?.end ?? latest?.start ?? "");
      if (!latest || key > latestKey) latest = point;
    }
  }
  return Number(latest?.values?.crashCount ?? 0);
}

type Feedback =
  | { crashes: number; screenshots: number; total: number }
  | { unavailable: string };

async function buildFeedback(appId: string, buildId: string): Promise<Feedback> {
  try {
    const count = (response: Json) => Number(response?.meta?.paging?.total ?? response?.data?.length ?? 0);
    const crashes = await ascGet(
      `/v1/apps/${appId}/betaFeedbackCrashSubmissions?filter[build]=${encodeURIComponent(buildId)}&limit=1`,
    );
    const screenshots = await ascGet(
      `/v1/apps/${appId}/betaFeedbackScreenshotSubmissions?filter[build]=${encodeURIComponent(buildId)}&limit=1`,
    );
    const crashCount = count(crashes);
    const screenshotCount = count(screenshots);
    return { crashes: crashCount, screenshots: screenshotCount, total: crashCount + screenshotCount };
  } catch (error) {
    return { unavailable: error instanceof Error ? error.message : String(error) };
  }
}

// MARK: - Output

function stateOf(version: Json): string {
  return String(version.attributes?.appVersionState ?? version.attributes?.appStoreState ?? "UNKNOWN");
}

function stateLabel(version: Json): string {
  const appVersionState = String(version.attributes?.appVersionState ?? "");
  const appStoreState = String(version.attributes?.appStoreState ?? "");
  if (appVersionState && appStoreState && appVersionState !== appStoreState) {
    return `${appVersionState} / ${appStoreState}`;
  }
  return appVersionState || appStoreState || "UNKNOWN";
}

function isLive(version: Json): boolean {
  return (
    LIVE_STATES.has(String(version.attributes?.appVersionState)) ||
    LIVE_STATES.has(String(version.attributes?.appStoreState))
  );
}

function needsAttention(version: Json): boolean {
  const states = [String(version.attributes?.appVersionState ?? ""), String(version.attributes?.appStoreState ?? "")];
  return states.some((state) => EDITABLE_STATES.has(state) || REVIEW_STATES.has(state));
}

function liveVersion(versions: Json[]): Json | null {
  const live = versions.filter(isLive);
  live.sort((a, b) =>
    compareVersions(String(b.attributes?.versionString ?? ""), String(a.attributes?.versionString ?? "")),
  );
  return live[0] ?? null;
}

function formatDate(value: string): string {
  return value ? value.slice(0, 10) : "unknown";
}

function feedbackLine(buildNumber: string, feedback: Feedback | null): string {
  if (!feedback) return "";
  if ("unavailable" in feedback) {
    return `Feedback for build ${buildNumber}: unavailable (${feedback.unavailable})`;
  }
  return (
    `Feedback for build ${buildNumber}: ${feedback.crashes} crash submission(s), ` +
    `${feedback.screenshots} screenshot submission(s) (${feedback.total} total)`
  );
}

function buildJson(build: CandidateBuild): Json {
  return {
    id: build.id,
    buildNumber: build.buildNumber,
    marketingVersion: build.marketingVersion,
    uploadedDate: build.uploadedDate,
    processingState: build.processingState,
    expired: build.expired,
    externalBuildState: build.externalBuildState,
    crashCount: build.crashCount,
    appTelemetry: build.appTelemetry,
  };
}

const REPO_ROOT = path.resolve(import.meta.dir, "../../..");

/** Telemetry from devices that ran the build's source (`testflight/<build>`), over the days it has been out. */
function readAppTelemetry(build: CandidateBuild, now: Date): AppTelemetry {
  const rev = spawnSync("git", ["-C", REPO_ROOT, "rev-parse", "--short=12", `testflight/${build.buildNumber}^{commit}`], {
    encoding: "utf8",
  });
  if (rev.status !== 0) return { unavailable: `no testflight/${build.buildNumber} tag names its source commit` };
  const commit = rev.stdout.trim();
  const days = Math.min(30, Math.max(3, Math.ceil(ageInDays(build.uploadedDate, now) ?? 3)));
  const review = spawnSync(
    "bun",
    [path.join(REPO_ROOT, "server/scripts/telemetry-review.ts"), "--days", String(days), "--commit", commit, "--json"],
    { encoding: "utf8", maxBuffer: 64 << 20 },
  );
  if (review.status !== 0) return { unavailable: `telemetry-review.ts failed: ${(review.stderr || "").trim().split("\n").pop()}` };
  return appTelemetryFromReview(commit, JSON.parse(review.stdout));
}

// MARK: - Main

function printHelp(): void {
  console.log(`app-store-candidate.ts — Read-only pick of the newest TestFlight build ready for the App Store.

Usage:
  bun scripts/release/apple/app-store-candidate.ts [options]

Options:
  --min-days <n>     Minimum days since upload (default: ${DEFAULT_MIN_DAYS})
  --allow-crashes    Accept a build with TestFlight crashes
  --bundle-id <id>   App bundle id (default: ${DEFAULT_BUNDLE_ID})
  --json             Print JSON output
  --help, -h         Show this help

Eligible: VALID, not expired, external build state IN_BETA_TESTING, uploaded at
least --min-days ago, marketing version newer than the live App Store version,
no betaBuildUsages crashes, and app telemetry from devices that ran exactly this
build with no app SLO over (no data is not a pass).
`);
}

type Options = { positionals: string[]; options: Record<string, string | true> };

function parseArgs(args: string[]): Options {
  const positionals: string[] = [];
  const options: Record<string, string | true> = {};
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (!arg.startsWith("--")) {
      positionals.push(arg);
      continue;
    }
    const raw = arg.slice(2);
    const equals = raw.indexOf("=");
    if (equals !== -1) {
      options[raw.slice(0, equals)] = raw.slice(equals + 1);
      continue;
    }
    const next = args[i + 1];
    if (next && !next.startsWith("--")) {
      options[raw] = next;
      i++;
    } else {
      options[raw] = true;
    }
  }
  return { positionals, options };
}

async function main(): Promise<void> {
  const { positionals, options } = parseArgs(process.argv.slice(2));
  if (options.help === true || options.h === true || positionals[0] === "-h") {
    printHelp();
    return;
  }
  if (positionals.length) die(`Unknown argument: ${positionals[0]}. Run with --help for usage.`);

  const bundleId = typeof options["bundle-id"] === "string" ? options["bundle-id"] : DEFAULT_BUNDLE_ID;
  const jsonOut = options.json === true;
  const allowCrashes = options["allow-crashes"] === true;
  const minDays = Number(typeof options["min-days"] === "string" ? options["min-days"] : DEFAULT_MIN_DAYS);
  if (!Number.isFinite(minDays) || minDays < 0) die("--min-days must be a non-negative number.");

  const now = new Date();
  const app = await findApp(bundleId);
  const versions = await listVersions(app.id, DEFAULT_PLATFORM);
  const live = liveVersion(versions);
  const liveVersionString = live ? String(live.attributes?.versionString ?? "") : null;
  const attention = versions.filter(needsAttention);

  const builds = await listBuilds(app.id);
  const preRelease = new Map(
    builds.included
      .filter((resource: Json) => resource.type === "preReleaseVersions")
      .map((resource: Json) => [resource.id, resource]),
  );
  const details = new Map(
    builds.included
      .filter((resource: Json) => resource.type === "buildBetaDetails")
      .map((resource: Json) => [resource.id, resource]),
  );
  const rows: CandidateBuild[] = builds.data.map((build: Json) => {
    const pre = preRelease.get(build.relationships?.preReleaseVersion?.data?.id);
    const detail = details.get(build.relationships?.buildBetaDetail?.data?.id);
    return {
      id: build.id,
      buildNumber: String(build.attributes?.version ?? ""),
      marketingVersion: String(pre?.attributes?.version ?? ""),
      uploadedDate: String(build.attributes?.uploadedDate ?? ""),
      processingState: String(build.attributes?.processingState ?? "UNKNOWN"),
      expired: build.attributes?.expired === true,
      externalBuildState: String(detail?.attributes?.externalBuildState ?? "UNKNOWN"),
      crashCount: 0,
      appTelemetry: null,
    };
  });

  const optionsForSelection = { minDays, allowCrashes, now };
  // Read crash metrics only for builds that pass every other gate; those metrics
  // are one request per build and most builds fail an earlier gate.
  const preliminary = selectAppStoreCandidate(rows, liveVersionString, {
    ...optionsForSelection,
    allowCrashes: true,
    requireAppTelemetry: false,
  });
  for (const choice of preliminary.considered) {
    if (choice.reasons.length === 0) {
      choice.build.crashCount = await buildCrashCount(choice.build.id);
      choice.build.appTelemetry = readAppTelemetry(choice.build, now);
    }
  }
  const selection = selectAppStoreCandidate(rows, liveVersionString, optionsForSelection);

  const feedbackTarget = selection.winner ?? rows[0] ?? null;
  const feedback = feedbackTarget ? await buildFeedback(app.id, feedbackTarget.id) : null;
  const liveBuild = live ? await versionBuildNumber(live.id) : null;
  const attentionBuilds = await Promise.all(attention.map((version) => versionBuildNumber(version.id)));

  if (jsonOut) {
    console.log(
      JSON.stringify(
        {
          bundleId,
          appId: app.id,
          platform: DEFAULT_PLATFORM,
          readAt: now.toISOString(),
          minDays,
          allowCrashes,
          liveVersion: live
            ? {
                versionString: String(live.attributes?.versionString ?? ""),
                appVersionState: live.attributes?.appVersionState ?? null,
                appStoreState: live.attributes?.appStoreState ?? null,
                buildNumber: liveBuild,
              }
            : null,
          editableOrInReview: attention.map((version, index) => ({
            versionString: String(version.attributes?.versionString ?? ""),
            state: stateOf(version),
            appVersionState: version.attributes?.appVersionState ?? null,
            appStoreState: version.attributes?.appStoreState ?? null,
            buildNumber: attentionBuilds[index],
          })),
          candidate: selection.winner ? buildJson(selection.winner) : null,
          feedback:
            feedbackTarget && feedback
              ? {
                  buildNumber: feedbackTarget.buildNumber,
                  ...("unavailable" in feedback
                    ? { unavailable: feedback.unavailable }
                    : {
                        crashSubmissions: feedback.crashes,
                        screenshotSubmissions: feedback.screenshots,
                        total: feedback.total,
                      }),
                }
              : null,
          considered: selection.considered.map((choice) => ({
            ...buildJson(choice.build),
            eligible: choice.eligible,
            reasons: choice.reasons,
          })),
        },
        null,
        2,
      ),
    );
    return;
  }

  console.log(
    `App Store candidate — ${app.attributes?.name ?? bundleId} (${bundleId}) ${DEFAULT_PLATFORM}, read ${now.toISOString()}`,
  );
  console.log(
    live
      ? `Live App Store version: ${live.attributes?.versionString} (${stateLabel(live)}, build ${liveBuild ?? "none"})`
      : "Live App Store version: none",
  );
  if (!attention.length) {
    console.log("App Store versions in an editable or in-review state: none");
  } else {
    console.log("App Store versions in an editable or in-review state:");
    attention.forEach((version, index) => {
      console.log(`  ${version.attributes?.versionString} (${stateLabel(version)}, build ${attentionBuilds[index] ?? "none"})`);
    });
  }
  console.log("");
  if (feedbackTarget && feedback) console.log(feedbackLine(feedbackTarget.buildNumber, feedback));
  if (selection.winner) {
    console.log(`Candidate: build ${selection.winner.buildNumber} (version ${selection.winner.marketingVersion})`);
  } else {
    console.log("No eligible TestFlight build.");
  }
  if (rows.length) {
    console.log("");
    console.log(`TestFlight builds considered (${rows.length}, newest upload first):`);
    for (const choice of selection.considered) {
      const build = choice.build;
      const head =
        `  build ${build.buildNumber || "?"} (${build.marketingVersion || "?"}), ` +
        `uploaded ${formatDate(build.uploadedDate)}, external ${build.externalBuildState}`;
      console.log(
        choice.eligible ? `${head}: ELIGIBLE` : `${head}: rejected — ${choice.reasons.join("; ")}`,
      );
    }
  }
}

if (import.meta.main) {
  main().catch((error) => {
    console.error(error?.message || error);
    process.exit(1);
  });
}
