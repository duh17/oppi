#!/usr/bin/env bun
/**
 * app-store-candidate.ts — Read-only check of the week's TestFlight build for the App Store.
 *
 *   bun scripts/release/apple/app-store-candidate.ts [--min-days 2] [--json]
 *
 * The week's build is the newest TestFlight upload the upload record (upload-record.ts) shows
 * archived in public telemetry mode, or the newest upload when that is build 65 or older (all
 * public); internal nightlies uploaded after it are passed over. When its marketing
 * version is not newer than the live App Store version, the week is quiet. Otherwise
 * it is ready when it is VALID, not expired, externally IN_BETA_TESTING, uploaded at
 * least `--min-days` days ago (default 2: Friday morning to Monday morning), has no
 * TestFlight crashes and no TestFlight feedback, and the app telemetry testers sent
 * from that exact build (`server/scripts/telemetry-review.ts --commit` on its
 * `testflight/<build>` source tag) has data from at least one device and no app SLO
 * over. No data is never a pass. Any miss holds the build, with the reasons.
 * It also prints the live and editable/in-review App Store versions, and how many internal-mode
 * uploads landed since the week's build, each with its What to Test summary when the main checkout
 * has one (`.internal/release-notes/testflight-build-<N>-what-to-test.md`): each waits for an explicit
 * per-build OK before a public rebuild of it.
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
import { publicUseRefusal, recordedTelemetries, uploadRecordFile, type TelemetryMode } from "./upload-record.ts";

const ASC_BASE_URL = "https://api.appstoreconnect.apple.com";
const DEFAULT_BUNDLE_ID = process.env.ASC_BUNDLE_ID || "dev.chenda.Oppi";
const DEFAULT_PLATFORM = "IOS";
const DEFAULT_MIN_DAYS = 2;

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
  /** TestFlight feedback submitted on this build. */
  feedback: Feedback;
  /** App SLO verdicts from devices that ran exactly this build. */
  appTelemetry: AppTelemetry;
  /** The telemetry mode testflight.ts recorded at upload, or null without a record. */
  uploadTelemetry: TelemetryMode | null;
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

export type CandidateOptions = {
  minDays: number;
  now: Date;
};

/** Quiet: nothing newer than the live version reached TestFlight. Otherwise ready when `holds` is empty. */
export type Verdict = { quiet: true } | { quiet: false; holds: string[] };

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

/**
 * The week's build among `builds` (newest upload first): the first the upload record allows to go public,
 * that is recorded `public` or exempt as build 65 or older; null when none is. `internal` lists the
 * builds before it recorded in internal mode, newest first.
 */
export function scanUploads<T extends { attributes?: { version?: string } }>(
  builds: T[],
  telemetry: Map<number, TelemetryMode>,
): { week: T | null; internal: number[] } {
  const internal: number[] = [];
  for (const build of builds) {
    const number = Number(build.attributes?.version);
    if (!Number.isInteger(number)) continue;
    const mode = telemetry.get(number) ?? null;
    if (publicUseRefusal(number, mode) === null) return { week: build, internal };
    if (mode === "internal") internal.push(number);
  }
  return { week: null, internal };
}

/** Internal-mode uploads since the week's build, oldest first, with each one's What to Test text (null when absent). */
export type InternalSincePublic = { count: number; summaries: { build: number; whatToTest: string | null }[] };

/** Reads `testflight-build-<N>-what-to-test.md` from `notesDir` for each build of `internalNewestFirst`. */
export function internalSincePublic(internalNewestFirst: number[], notesDir: string): InternalSincePublic {
  const summaries = internalNewestFirst
    .toReversed()
    .map((build) => {
      const text = readFileOr(path.join(notesDir, `testflight-build-${build}-what-to-test.md`)).trim();
      return { build, whatToTest: text || null };
    });
  return { count: summaries.length, summaries };
}

/** The human lines for `internalSincePublic`: the count, the per-build OK each waits for, and each summary. */
export function internalSincePublicLines(pending: InternalSincePublic): string[] {
  if (pending.count === 0) return [];
  const lines = [
    pending.count === 1
      ? "1 internal build landed since the last public build; it waits for an explicit per-build OK before it goes public."
      : `${pending.count} internal builds landed since the last public build; each waits for an explicit per-build OK before it goes public.`,
    "What to Test, oldest first:",
  ];
  for (const { whatToTest } of pending.summaries) {
    const [first, ...rest] = (whatToTest ?? "(no What to Test summary on file)").split("\n");
    lines.push(`- ${first}`, ...rest.map((line) => (line ? `  ${line}` : "")));
  }
  return lines;
}

/** Marketing version of the week's build, against the live App Store version: is there anything to promote? */
export function isQuietWeek(marketingVersion: string | null, liveVersion: string | null): boolean {
  return !marketingVersion || (liveVersion !== null && compareVersions(marketingVersion, liveVersion) <= 0);
}

/** Why the week's build cannot go to the App Store yet; empty when it can. */
export function holdReasons(build: CandidateBuild, options: CandidateOptions): string[] {
  const reasons: string[] = [];
  const refusal = publicUseRefusal(Number(build.buildNumber), build.uploadTelemetry);
  if (refusal) reasons.push(refusal);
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
  if (build.crashCount > 0) reasons.push(`${build.crashCount} TestFlight crash(es)`);
  if ("unavailable" in build.feedback) reasons.push(`TestFlight feedback unreadable: ${build.feedback.unavailable}`);
  else if (build.feedback.total > 0) reasons.push(`${build.feedback.total} TestFlight feedback submission(s)`);
  const telemetry = build.appTelemetry;
  if ("unavailable" in telemetry) reasons.push(`no app telemetry: ${telemetry.unavailable}`);
  else if (telemetry.clientEvents === 0) {
    reasons.push(`no app telemetry from any device on this build (${telemetry.commit}); no data is not a pass`);
  } else if (telemetry.over.length > 0) {
    reasons.push(`app SLO over on this build: ${telemetry.over.join(", ")}`);
  }
  return reasons;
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

/**
 * The TestFlight upload `scanUploads` picks and the internal-mode uploads after it (newest first),
 * reading pages of uploads only until it finds one.
 */
async function weekUploads(
  appId: string,
  telemetry: Map<number, TelemetryMode>,
): Promise<{ weekId: string | null; internal: number[] }> {
  const internal: number[] = [];
  let next: string | null = `/v1/builds?filter[app]=${appId}&sort=-uploadedDate&limit=50&fields[builds]=version`;
  while (next) {
    const page = await ascGet(next);
    const scan = scanUploads(page.data ?? [], telemetry);
    internal.push(...scan.internal);
    if (scan.week) return { weekId: scan.week.id, internal };
    next = page.links?.next ?? null;
  }
  return { weekId: null, internal };
}

/** One TestFlight build, with its pre-release version and beta detail. */
async function buildWithDetail(buildId: string): Promise<{ data: Json; included: Json[] }> {
  return ascGet(
    `/v1/builds/${buildId}?include=preReleaseVersion,buildBetaDetail` +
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
    feedback: build.feedback,
    appTelemetry: build.appTelemetry,
    uploadTelemetry: build.uploadTelemetry,
  };
}

const REPO_ROOT = path.resolve(import.meta.dir, "../../..");

/** Telemetry from devices that ran the build's source (`testflight/<build>`), over the days it has been out. */
function readAppTelemetry(build: { buildNumber: string; uploadedDate: string }, now: Date): AppTelemetry {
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
  console.log(`app-store-candidate.ts — Read-only check of the week's TestFlight build for the App Store.

Usage:
  bun scripts/release/apple/app-store-candidate.ts [options]

Options:
  --min-days <n>     Minimum days since upload (default: ${DEFAULT_MIN_DAYS})
  --bundle-id <id>   App bundle id (default: ${DEFAULT_BUNDLE_ID})
  --json             Print JSON output
  --help, -h         Show this help

The week's build is the newest upload recorded at upload in public telemetry
mode (or build 65 or older, all public); newer internal uploads are passed
over. Quiet: there is none, or its version is not newer than the live App Store
version. Ready: VALID, not expired, external IN_BETA_TESTING,
uploaded at least --min-days ago, no TestFlight crashes or feedback, app
telemetry from devices that ran exactly this build with no app SLO over (no data
is not a pass), and recorded at upload as archived in public telemetry mode.
Anything else holds it. It also counts the internal-mode uploads since the
week's build, with each one's What to Test summary when the main checkout has
it; each waits for an explicit per-build OK before it goes public.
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
  const minDays = Number(typeof options["min-days"] === "string" ? options["min-days"] : DEFAULT_MIN_DAYS);
  if (!Number.isFinite(minDays) || minDays < 0) die("--min-days must be a non-negative number.");

  const now = new Date();
  const app = await findApp(bundleId);
  const versions = await listVersions(app.id, DEFAULT_PLATFORM);
  const live = liveVersion(versions);
  const liveVersionString = live ? String(live.attributes?.versionString ?? "") : null;
  const attention = versions.filter(needsAttention);

  const recordFile = uploadRecordFile(REPO_ROOT);
  const telemetryRecord = recordedTelemetries(recordFile);
  const { weekId, internal } = await weekUploads(app.id, telemetryRecord);
  const pending = internalSincePublic(internal, path.dirname(recordFile));
  const week = weekId ? await buildWithDetail(weekId) : null;
  const raw = week?.data ?? null;
  const pre = (week?.included ?? []).find((r: Json) => r.type === "preReleaseVersions");
  const detail = (week?.included ?? []).find((r: Json) => r.type === "buildBetaDetails");
  const marketingVersion = pre ? String(pre.attributes?.version ?? "") : null;
  const quiet = !raw || isQuietWeek(marketingVersion, liveVersionString);
  const build: CandidateBuild | null =
    raw && !quiet
      ? {
          id: raw.id,
          buildNumber: String(raw.attributes?.version ?? ""),
          marketingVersion: marketingVersion ?? "",
          uploadedDate: String(raw.attributes?.uploadedDate ?? ""),
          processingState: String(raw.attributes?.processingState ?? "UNKNOWN"),
          expired: raw.attributes?.expired === true,
          externalBuildState: String(detail?.attributes?.externalBuildState ?? "UNKNOWN"),
          crashCount: await buildCrashCount(raw.id),
          feedback: await buildFeedback(app.id, raw.id),
          appTelemetry: readAppTelemetry(
            { buildNumber: String(raw.attributes?.version ?? ""), uploadedDate: String(raw.attributes?.uploadedDate ?? "") },
            now,
          ),
          uploadTelemetry: telemetryRecord.get(Number(raw.attributes?.version)) ?? null,
        }
      : null;
  const holds = build ? holdReasons(build, { minDays, now }) : [];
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
          quiet,
          ready: build !== null && holds.length === 0,
          build: build ? buildJson(build) : null,
          holds,
          internalSincePublic: pending,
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
  if (!build) {
    console.log(
      raw
        ? `Quiet week: the newest public-mode TestFlight build (${raw.attributes?.version}, version ${marketingVersion}) is not newer than the live version.`
        : "Quiet week: no TestFlight upload is recorded in public telemetry mode.",
    );
  } else {
    console.log(
      `Week's build: ${build.buildNumber} (version ${build.marketingVersion}), uploaded ${formatDate(build.uploadedDate)}, external ${build.externalBuildState}`,
    );
    console.log(feedbackLine(build.buildNumber, build.feedback));
    console.log(holds.length ? `HOLD: ${holds.join("; ")}` : "READY for the App Store.");
  }
  for (const line of internalSincePublicLines(pending)) console.log(line);
}

if (import.meta.main) {
  main().catch((error) => {
    console.error(error?.message || error);
    process.exit(1);
  });
}
