#!/usr/bin/env bun
/**
 * app-store-version.ts — Carry the next release's App Store version in App Store Connect.
 *
 *   bun scripts/release/apple/app-store-version.ts show
 *   bun scripts/release/apple/app-store-version.ts create   --version 1.2.1 [--build 64] [--apply]
 *   bun scripts/release/apple/app-store-version.ts rename   --from 1.1.2 --to 1.2 [--build 62] [--apply]
 *   bun scripts/release/apple/app-store-version.ts recreate --from 1.1.2 --to 1.2 [--build 62] [--apply]
 *   bun scripts/release/apple/app-store-version.ts attach   --version 1.2 --build 62 [--apply]
 *   bun scripts/release/apple/app-store-version.ts submit   --version 1.2.1 --build 64 [--release-at <iso> | --release-after-approval | --release-manually] [--apply]
 *   bun scripts/release/apple/app-store-version.ts hold-release --version 1.2.1 [--apply]
 *
 * `show` is read-only: every App Store version of the app, the build attached to
 * each, and what each version holds (localizations and their fields, screenshot
 * sets, review detail). Read it before deciding whether to rename the version
 * that was never submitted or to delete it and create a new one.
 *
 * `create` POSTs a new version when neither it nor another editable version
 * exists, then attaches `--build` when given. `rename` PATCHes the version's
 * versionString, which keeps its localizations, screenshots and review detail.
 * `recreate` DELETEs the version and POSTs a new one, which loses them. Both
 * then attach `--build` when given; `attach` only moves the build relationship.
 *
 * `submit` sends a PREPARE_FOR_SUBMISSION version with its attached build to App
 * Review through the reviewSubmissions API. It runs only via `submit --apply`,
 * which runs only with explicit approval; never run any `--apply` yourself.
 * Before submitting it sets the version's release option to "after approval, no
 * earlier than" (releaseType SCHEDULED) the next Tuesday 09:00 America/Los_Angeles,
 * or `--release-at`; `--release-after-approval` instead releases it as soon as App Review
 * approves it (releaseType AFTER_APPROVAL), and `--release-manually` leaves it waiting until somebody
 * releases it in App Store Connect (releaseType MANUAL). Phased release is never turned on here.
 *
 * `hold-release` is the Wednesday 18:00 guard: a submitted version that App Review
 * has not approved yet is switched to manual release, so it cannot go out late in
 * the week; the owner releases it the next Tuesday. An approved version is left alone.
 *
 * Every command that attaches `--build` first refuses a build the upload record
 * (upload-record.ts) shows archived in internal telemetry mode, or a recent one with
 * no record: only a public-mode build goes to the App Store.
 *
 * Without `--apply` every command prints the requests it would send and writes
 * nothing. Version writes touch only a version in PREPARE_FOR_SUBMISSION, except
 * `hold-release`, which changes only the release option of a version awaiting review;
 * `submit` writes only that version's release option and a review submission for it.
 *
 * Endpoints and writable fields follow Apple's App Store Connect OpenAPI
 * specification (`AppStoreVersionUpdateRequest`, `AppStoreVersionCreateRequest`,
 * `ReviewSubmissionCreateRequest`, `ReviewSubmissionItemCreateRequest` and
 * `ReviewSubmissionUpdateRequest`).
 * Auth is the same as asc.ts: ASC_KEY_ID / ~/.appstoreconnect/key_id,
 * ASC_ISSUER_ID / ~/.appstoreconnect/issuer_id, ASC_KEY_PATH / AuthKey_<KEY_ID>.p8.
 */

import * as crypto from "crypto";
import * as fs from "fs";
import * as path from "path";
import { publicUseRefusalFor } from "./upload-record.ts";

const ASC_BASE_URL = "https://api.appstoreconnect.apple.com";
const DEFAULT_BUNDLE_ID = "dev.chenda.Oppi";
const DEFAULT_PLATFORM = "IOS";
const REPO_ROOT = path.resolve(import.meta.dir, "../../..");

/** The only state these commands write: a version nobody has submitted. */
const EDITABLE_STATE = "PREPARE_FOR_SUBMISSION";

/** Version states in which the metadata can still change; a second one blocks `create`. */
const EDITABLE_STATES = new Set([
  "PREPARE_FOR_SUBMISSION",
  "DEVELOPER_REJECTED",
  "REJECTED",
  "METADATA_REJECTED",
  "INVALID_BINARY",
]);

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

async function asc(method: "GET" | "POST" | "PATCH" | "DELETE", pathOrUrl: string, body?: Json): Promise<Json> {
  const url = pathOrUrl.startsWith("https://") ? pathOrUrl : `${ASC_BASE_URL}${pathOrUrl}`;
  const res = await fetch(url, {
    method,
    headers: { Authorization: `Bearer ${jwt()}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  const json = text ? JSON.parse(text) : null;
  if (!res.ok) throw new AscError(res.status, json, method, url);
  return json;
}

async function getAll(pathOrUrl: string): Promise<{ data: Json[]; included: Json[] }> {
  const data: Json[] = [];
  const included: Json[] = [];
  let next: string | null = pathOrUrl;
  while (next) {
    const page = await asc("GET", next);
    data.push(...(page.data ?? []));
    included.push(...(page.included ?? []));
    next = page.links?.next ?? null;
  }
  return { data, included };
}

async function findApp(bundleId: string): Promise<Json> {
  const apps = await asc("GET", `/v1/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&fields[apps]=name,bundleId`);
  return apps.data?.[0] ?? die(`No app with bundle ID ${bundleId}.`);
}

async function listVersions(appId: string, platform: string): Promise<Json[]> {
  const versions = await getAll(
    `/v1/apps/${appId}/appStoreVersions?filter[platform]=${platform}&limit=50` +
      `&fields[appStoreVersions]=versionString,appVersionState,createdDate,platform`,
  );
  return versions.data;
}

async function findVersion(appId: string, platform: string, versionString: string): Promise<Json | null> {
  const versions = await getAll(
    `/v1/apps/${appId}/appStoreVersions?filter[platform]=${platform}` +
      `&filter[versionString]=${encodeURIComponent(versionString)}` +
      `&fields[appStoreVersions]=versionString,appVersionState,createdDate,platform,releaseType,earliestReleaseDate`,
  );
  return versions.data[0] ?? null;
}

/** Another version that is still editable; `create` refuses to add a second one. */
async function findEditableVersion(appId: string, platform: string): Promise<Json | null> {
  const versions = await listVersions(appId, platform);
  return versions.find((version) => EDITABLE_STATES.has(String(version.attributes?.appVersionState))) ?? null;
}

async function findBuild(appId: string, buildNumber: string): Promise<Json> {
  const builds = await asc(
    "GET",
    `/v1/builds?filter[app]=${appId}&filter[version]=${encodeURIComponent(buildNumber)}` +
      `&fields[builds]=version,processingState,uploadedDate`,
  );
  return builds.data?.[0] ?? die(`No build ${buildNumber} for this app.`);
}

/** The version a build is attached to, if any. */
async function buildAttachedVersion(buildId: string): Promise<Json | null> {
  const linked = await asc(
    "GET",
    `/v1/builds/${buildId}/appStoreVersion?fields[appStoreVersions]=versionString,appVersionState`,
  );
  return linked.data ?? null;
}

/** The build a version has attached, if any. */
async function versionBuild(versionId: string): Promise<Json | null> {
  const linked = await asc("GET", `/v1/appStoreVersions/${versionId}/build?fields[builds]=version`);
  return linked.data ?? null;
}

type VersionSummary = {
  id: string;
  versionString: string;
  state: string;
  createdDate: string;
  buildNumber: string | null;
  localizations: { locale: string; fields: string[]; screenshotSets: string[] }[];
  reviewDetail: boolean;
};

/** What a version holds, which is what a rename keeps and a recreate loses. */
async function summary(version: Json): Promise<VersionSummary> {
  const locals = await getAll(
    `/v1/appStoreVersions/${version.id}/appStoreVersionLocalizations?limit=50` +
      `&fields[appStoreVersionLocalizations]=locale,description,keywords,whatsNew,promotionalText,supportUrl,marketingUrl`,
  );
  const localizations = await Promise.all(
    locals.data.map(async (loc: Json) => {
      const fields = ["description", "keywords", "whatsNew", "promotionalText", "supportUrl", "marketingUrl"].filter(
        (key) => String(loc.attributes?.[key] ?? "").trim().length > 0,
      );
      const sets = await getAll(
        `/v1/appStoreVersionLocalizations/${loc.id}/appScreenshotSets?limit=50&include=appScreenshots`,
      );
      const screenshotSets = sets.data.map((set: Json) => {
        const count = (sets.included ?? []).filter(
          (shot: Json) => shot.type === "appScreenshots" && shot.relationships?.appScreenshotSet?.data?.id === set.id,
        ).length;
        return `${set.attributes?.screenshotDisplayType ?? "unknown"} ${count}`;
      });
      return { locale: String(loc.attributes?.locale ?? "?"), fields, screenshotSets };
    }),
  );
  const review = await asc("GET", `/v1/appStoreVersions/${version.id}/appStoreReviewDetail`);
  const build = await asc("GET", `/v1/appStoreVersions/${version.id}/build?fields[builds]=version`);
  return {
    id: version.id,
    versionString: String(version.attributes?.versionString ?? "?"),
    state: String(version.attributes?.appVersionState ?? "?"),
    createdDate: String(version.attributes?.createdDate ?? "?").slice(0, 10),
    buildNumber: build.data?.attributes?.version ?? null,
    localizations,
    reviewDetail: Boolean(review.data),
  };
}

function printSummary(row: VersionSummary): void {
  console.log(`  ${row.versionString}  ${row.state}  created ${row.createdDate}  build ${row.buildNumber ?? "none"}`);
  console.log(`    id ${row.id}`);
  for (const loc of row.localizations) {
    console.log(`    ${loc.locale}: ${loc.fields.join(", ") || "no fields set"}`);
    if (loc.screenshotSets.length) console.log(`    ${loc.locale} screenshots: ${loc.screenshotSets.join("; ")}`);
  }
  console.log(`    review detail: ${row.reviewDetail ? "yes" : "no"}`);
}

// MARK: - Requests

type Step = { what: string; method: "POST" | "PATCH" | "DELETE"; path: string; body?: Json };

const RELEASE_ZONE = "America/Los_Angeles";

/** Minutes America/Los_Angeles is ahead of UTC at `at` (negative: -480 standard, -420 daylight). */
function zoneOffsetMinutes(at: Date): number {
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat("en-US", {
      timeZone: RELEASE_ZONE,
      hourCycle: "h23",
      year: "numeric",
      month: "numeric",
      day: "numeric",
      hour: "numeric",
      minute: "numeric",
    })
      .formatToParts(at)
      .map((p) => [p.type, Number(p.value)]),
  );
  const asUtc = Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute);
  return Math.round((asUtc - at.getTime()) / 60_000);
}

/** The next Tuesday 09:00 America/Los_Angeles after `now`, as an ISO instant (App Store release slot). */
export function nextReleaseSlot(now: Date): string {
  for (let day = 0; day <= 7; day++) {
    const probe = new Date(now.getTime() + day * 86_400_000);
    const local = new Date(probe.getTime() + zoneOffsetMinutes(probe) * 60_000);
    if (local.getUTCDay() !== 2) continue;
    const nineLocal = Date.UTC(local.getUTCFullYear(), local.getUTCMonth(), local.getUTCDate(), 9);
    const slot = new Date(nineLocal - zoneOffsetMinutes(new Date(nineLocal)) * 60_000);
    if (slot.getTime() > now.getTime()) return slot.toISOString().replace(".000Z", "Z");
  }
  throw new Error("no Tuesday within a week");
}

/** What `submit`'s flags say about when the version goes out: at the next release slot unless one says otherwise. */
export function releaseOption(
  options: Record<string, string | true>,
  now: Date,
): { attributes: { releaseType: string; earliestReleaseDate: string | null }; when: string } {
  const given = ["release-at", "release-after-approval", "release-manually"].filter((key) => key in options);
  if (given.length > 1) throw new Error(`Pass only one of ${given.map((key) => `--${key}`).join(" and ")}.`);
  const [flag] = given;
  if (flag && flag !== "release-at" && options[flag] !== true) throw new Error(`--${flag} takes no value.`);
  if (flag === "release-manually") {
    return { attributes: { releaseType: "MANUAL", earliestReleaseDate: null }, when: "wait after approval until somebody releases it" };
  }
  if (flag === "release-after-approval") {
    return { attributes: { releaseType: "AFTER_APPROVAL", earliestReleaseDate: null }, when: "release as soon as App Review approves it" };
  }
  let earliestReleaseDate = nextReleaseSlot(now);
  if (flag) {
    const at = new Date(String(options[flag]));
    if (!(at.getTime() > now.getTime())) throw new Error("--release-at must be a future ISO date-time.");
    earliestReleaseDate = at.toISOString().replace(".000Z", "Z");
  }
  return { attributes: { releaseType: "SCHEDULED", earliestReleaseDate }, when: `release after approval, no earlier than ${earliestReleaseDate}` };
}

/** Version states App Review has approved; `hold-release` leaves these alone. */
const APPROVED_STATES = new Set([
  "ACCEPTED",
  "PENDING_APPLE_RELEASE",
  "PENDING_DEVELOPER_RELEASE",
  "PROCESSING_FOR_DISTRIBUTION",
  "READY_FOR_DISTRIBUTION",
]);
/** Submitted, not yet decided: the states `hold-release` switches to manual release. */
const AWAITING_REVIEW_STATES = new Set(["WAITING_FOR_REVIEW", "IN_REVIEW", "READY_FOR_REVIEW", "WAITING_FOR_EXPORT_COMPLIANCE"]);

function releaseOptionStep(versionId: string, attributes: Json, what: string): Step {
  return {
    what,
    method: "PATCH",
    path: `/v1/appStoreVersions/${versionId}`,
    body: { data: { type: "appStoreVersions", id: versionId, attributes } },
  };
}

function renameSteps(version: Json, to: string): Step[] {
  return [
    {
      what: `rename ${version.attributes.versionString} to ${to}`,
      method: "PATCH",
      path: `/v1/appStoreVersions/${version.id}`,
      body: { data: { type: "appStoreVersions", id: version.id, attributes: { versionString: to } } },
    },
  ];
}

function createStep(appId: string, platform: string, versionString: string): Step {
  return {
    what: `create ${versionString}`,
    method: "POST",
    path: "/v1/appStoreVersions",
    body: {
      data: {
        type: "appStoreVersions",
        attributes: { platform, versionString },
        relationships: { app: { data: { type: "apps", id: appId } } },
      },
    },
  };
}

function recreateSteps(appId: string, version: Json, to: string): Step[] {
  return [
    {
      what: `delete ${version.attributes.versionString}`,
      method: "DELETE",
      path: `/v1/appStoreVersions/${version.id}`,
    },
    createStep(appId, String(version.attributes.platform ?? DEFAULT_PLATFORM), to),
  ];
}

function attachStep(versionId: string, build: Json): Step {
  return {
    what: `attach build ${build.attributes?.version}`,
    method: "PATCH",
    path: `/v1/appStoreVersions/${versionId}/relationships/build`,
    body: { data: { type: "builds", id: build.id } },
  };
}

function reviewSubmissionCreateBody(appId: string, platform: string): Json {
  return {
    data: {
      type: "reviewSubmissions",
      attributes: { platform },
      relationships: { app: { data: { type: "apps", id: appId } } },
    },
  };
}

function reviewSubmissionItemBody(submissionId: string, versionId: string): Json {
  return {
    data: {
      type: "reviewSubmissionItems",
      relationships: {
        reviewSubmission: { data: { type: "reviewSubmissions", id: submissionId } },
        appStoreVersion: { data: { type: "appStoreVersions", id: versionId } },
      },
    },
  };
}

function reviewSubmissionSubmitBody(submissionId: string): Json {
  return {
    data: { type: "reviewSubmissions", id: submissionId, attributes: { submitted: true } },
  };
}

function requireEditable(version: Json, label: string): void {
  const state = String(version.attributes?.appVersionState);
  if (state !== EDITABLE_STATE) {
    die(`${label} is ${state}; this script writes only a version in ${EDITABLE_STATE}.`);
  }
}

async function applySteps(steps: Step[]): Promise<void> {
  for (const step of steps) {
    process.stdout.write(`${step.method} ${step.path} (${step.what}) … `);
    const result = await asc(step.method, step.path, step.body);
    console.log(step.method === "POST" ? `created ${result?.data?.id ?? ""}` : "ok");
  }
}

function printBody(body: Json): void {
  console.log(JSON.stringify(body, null, 2).split("\n").map((l) => `  ${l}`).join("\n"));
}

function printStep(step: Step): void {
  console.log(`${step.method} ${step.path}  (${step.what})`);
  if (step.body) printBody(step.body);
}

function printPlan(steps: Step[], apply: boolean): void {
  steps.forEach(printStep);
  console.log("");
  if (!apply) {
    console.log("Nothing written. Re-run with --apply to send these requests.");
  }
}

// MARK: - Commands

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
    const key = arg.slice(2);
    const next = args[i + 1];
    if (next && !next.startsWith("--")) {
      options[key] = next;
      i++;
    } else {
      options[key] = true;
    }
  }
  return { positionals, options };
}

function opt(options: Options, key: string): string {
  const value = options.options[key];
  if (typeof value !== "string") die(`Pass --${key} <value>.`);
  return value;
}

async function cmdShow(bundleId: string, platform: string): Promise<void> {
  const app = await findApp(bundleId);
  const versions = await listVersions(app.id, platform);
  console.log(`${app.attributes?.name ?? bundleId} (${bundleId}) ${platform}, read ${new Date().toISOString()}`);
  if (!versions.length) {
    console.log("No App Store versions.");
    return;
  }
  for (const version of versions) printSummary(await summary(version));
}

/** Shared guard: the target must not exist yet, and the source must be editable. */
async function writeTarget(
  bundleId: string,
  platform: string,
  from: string,
  to: string,
  buildNumber: string | undefined,
  apply: boolean,
  stepsFor: (appId: string, version: Json) => Step[],
): Promise<void> {
  const app = await findApp(bundleId);
  const existing = await findVersion(app.id, platform, to);
  if (existing) die(`Version ${to} already exists (${existing.attributes.appVersionState}).`);
  const version = await findVersion(app.id, platform, from);
  if (!version) die(`No ${platform} App Store version ${from}.`);
  requireEditable(version, `Version ${from}`);

  const steps = stepsFor(app.id, version);
  const build = buildNumber ? await checkBuild(app.id, buildNumber, version.id) : null;

  console.log(`${bundleId} ${platform}: ${from} → ${to}`);
  steps.forEach(printStep);
  if (build) {
    // `recreate` creates the version the build goes to, so that version's id exists only after the write.
    console.log(`Then attach the build. Use the id above, or for recreate the id the POST returned:`);
    console.log(`PATCH /v1/appStoreVersions/<id>/relationships/build`);
    printBody({ data: { type: "builds", id: build.id } });
  }
  console.log("");
  if (!apply) {
    console.log("Nothing written. Re-run with --apply to send these requests.");
    return;
  }

  await applySteps(steps);
  if (build) {
    const target = (await findVersion(app.id, platform, to)) ?? die(`Version ${to} is missing after the write.`);
    await applySteps([attachStep(target.id, build)]);
  }
}

/** A build may be attached only when recorded public, VALID and not held by another version. */
async function checkBuild(appId: string, buildNumber: string, versionId: string): Promise<Json> {
  const refusal = publicUseRefusalFor(REPO_ROOT, buildNumber);
  if (refusal) die(`Refusing: ${refusal}.`);
  const build = await findBuild(appId, buildNumber);
  if (build.attributes?.processingState !== "VALID") {
    die(`Build ${buildNumber} is ${build.attributes?.processingState}; only a VALID build can be attached.`);
  }
  const attached = await buildAttachedVersion(build.id);
  if (attached && attached.id !== versionId) {
    die(`Build ${buildNumber} is attached to version ${attached.attributes?.versionString}; detach it first.`);
  }
  return build;
}

async function cmdRename(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const from = opt(options, "from");
  const to = opt(options, "to");
  const buildNumber = typeof options.options.build === "string" ? options.options.build : undefined;
  await writeTarget(bundleId, platform, from, to, buildNumber, apply, (_appId, version) => renameSteps(version, to));
}

async function cmdRecreate(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const from = opt(options, "from");
  const to = opt(options, "to");
  const buildNumber = typeof options.options.build === "string" ? options.options.build : undefined;
  await writeTarget(bundleId, platform, from, to, buildNumber, apply, (appId, version) => recreateSteps(appId, version, to));
}

async function cmdAttach(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const target = opt(options, "version");
  const buildNumber = opt(options, "build");
  const app = await findApp(bundleId);
  const version = await findVersion(app.id, platform, target);
  if (!version) die(`No ${platform} App Store version ${target}.`);
  requireEditable(version, `Version ${target}`);
  const steps = [attachStep(version.id, await checkBuild(app.id, buildNumber, version.id))];
  console.log(`${bundleId} ${platform}: build ${buildNumber} → ${target}`);
  printPlan(steps, apply);
  if (apply) await applySteps(steps);
}

async function cmdCreate(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const versionString = opt(options, "version");
  const buildNumber = typeof options.options.build === "string" ? options.options.build : undefined;
  const app = await findApp(bundleId);
  const existing = await findVersion(app.id, platform, versionString);
  if (existing) {
    die(`Version ${versionString} already exists (${existing.attributes.appVersionState}); rename or attach it instead.`);
  }
  const editable = await findEditableVersion(app.id, platform);
  if (editable) {
    die(
      `Version ${editable.attributes.versionString} is ${editable.attributes.appVersionState}; rename it to ${versionString} instead of creating another version.`,
    );
  }

  // The new version has no id yet, so any attachment means this build belongs to another version.
  const build = buildNumber ? await checkBuild(app.id, buildNumber, "") : null;
  const steps = [createStep(app.id, platform, versionString)];
  console.log(`${bundleId} ${platform}: create ${versionString}`);
  printStep(steps[0]);
  if (build) {
    console.log("Then attach the build to the id the POST returns:");
    console.log("PATCH /v1/appStoreVersions/<id>/relationships/build");
    printBody({ data: { type: "builds", id: build.id } });
  }
  console.log("");
  if (!apply) {
    console.log("Nothing written. Re-run with --apply to send these requests.");
    return;
  }

  await applySteps(steps);
  const created = (await findVersion(app.id, platform, versionString)) ?? die(`Version ${versionString} is missing after the write.`);
  if (build) await applySteps([attachStep(created.id, build)]);
}

async function cmdSubmit(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const versionString = opt(options, "version");
  const buildNumber = opt(options, "build");
  const refusal = publicUseRefusalFor(REPO_ROOT, buildNumber);
  if (refusal) die(`Refusing: ${refusal}.`);
  const release = releaseOption(options.options, new Date());
  const app = await findApp(bundleId);
  const version = await findVersion(app.id, platform, versionString);
  if (!version) die(`No ${platform} App Store version ${versionString}.`);
  requireEditable(version, `Version ${versionString}`);
  const build = await versionBuild(version.id);
  if (!build) die(`Version ${versionString} has no build attached; attach build ${buildNumber} first.`);
  const attached = String(build.attributes?.version ?? "");
  if (attached !== buildNumber) {
    die(`Version ${versionString} has build ${attached} attached, not ${buildNumber}; attach the right build first.`);
  }

  const submissions = await getAll(
    `/v1/apps/${app.id}/reviewSubmissions?filter[platform]=${platform}&filter[state]=READY_FOR_REVIEW` +
      `&fields[reviewSubmissions]=state,platform&limit=50`,
  );
  const existing = submissions.data[0] ?? null;
  let hasItem = false;
  if (existing) {
    const items = await getAll(
      `/v1/reviewSubmissions/${existing.id}/items?fields[reviewSubmissionItems]=state,appStoreVersion&limit=50`,
    );
    hasItem = items.data.some((item: Json) => item.relationships?.appStoreVersion?.data?.id === version.id);
  }

  const { attributes, when: releaseWhen } = release;
  const releaseStep = releaseOptionStep(version.id, attributes, releaseWhen);

  const placeholder = "<id from the POST above>";
  const plannedId = existing?.id ?? placeholder;
  const plan: Step[] = [releaseStep];
  if (!existing) {
    plan.push({
      what: "create review submission",
      method: "POST",
      path: "/v1/reviewSubmissions",
      body: reviewSubmissionCreateBody(app.id, platform),
    });
  }
  if (!hasItem) {
    plan.push({
      what: `add version ${versionString}`,
      method: "POST",
      path: "/v1/reviewSubmissionItems",
      body: reviewSubmissionItemBody(plannedId, version.id),
    });
  }
  plan.push({
    what: "submit for App Review",
    method: "PATCH",
    path: `/v1/reviewSubmissions/${plannedId}`,
    body: reviewSubmissionSubmitBody(plannedId),
  });

  console.log(`${bundleId} ${platform}: submit ${versionString} with build ${buildNumber}`);
  if (existing) console.log(`Reusing READY_FOR_REVIEW review submission ${existing.id}.`);
  printPlan(plan, apply);
  if (!apply) return;

  await applySteps([releaseStep]);
  let reviewSubmissionId = existing?.id ?? null;
  if (!reviewSubmissionId) {
    process.stdout.write("POST /v1/reviewSubmissions (create) … ");
    const created = await asc("POST", "/v1/reviewSubmissions", reviewSubmissionCreateBody(app.id, platform));
    reviewSubmissionId = created?.data?.id ?? die("ASC did not return the new review submission id.");
    console.log(`created ${reviewSubmissionId}`);
  }
  if (!hasItem) {
    process.stdout.write(`POST /v1/reviewSubmissionItems (add ${versionString}) … `);
    await asc("POST", "/v1/reviewSubmissionItems", reviewSubmissionItemBody(reviewSubmissionId, version.id));
    console.log("created");
  }
  process.stdout.write(`PATCH /v1/reviewSubmissions/${reviewSubmissionId} (submit) … `);
  await asc("PATCH", `/v1/reviewSubmissions/${reviewSubmissionId}`, reviewSubmissionSubmitBody(reviewSubmissionId));
  console.log("ok");
  console.log(`Submitted ${versionString} (build ${buildNumber}) for App Review; ${releaseWhen}.`);
}

async function cmdHoldRelease(bundleId: string, platform: string, options: Options, apply: boolean): Promise<void> {
  const versionString = opt(options, "version");
  const app = await findApp(bundleId);
  const version = (await findVersion(app.id, platform, versionString)) ?? die(`No ${platform} App Store version ${versionString}.`);
  const state = String(version.attributes?.appVersionState);
  const releaseType = String(version.attributes?.releaseType);
  if (APPROVED_STATES.has(state)) {
    console.log(`${versionString} is ${state}: approved, release option ${releaseType} left alone.`);
    return;
  }
  if (!AWAITING_REVIEW_STATES.has(state)) {
    console.log(`${versionString} is ${state}: not awaiting review, nothing to hold.`);
    return;
  }
  if (releaseType === "MANUAL") {
    console.log(`${versionString} is ${state} and already on manual release.`);
    return;
  }
  const step = releaseOptionStep(
    version.id,
    { releaseType: "MANUAL", earliestReleaseDate: null },
    `switch ${versionString} (${state}) to manual release`,
  );
  printPlan([step], apply);
  if (!apply) return;
  await applySteps([step]);
  console.log(`HELD: ${versionString} was ${state} at the Wednesday cutoff; it now waits for a manual release next Tuesday.`);
}

const HELP = `Usage:
  bun scripts/release/apple/app-store-version.ts show [--bundle-id <id>] [--platform IOS]
  bun scripts/release/apple/app-store-version.ts create --version <next> [--build N] [--apply]
  bun scripts/release/apple/app-store-version.ts rename --from <current> --to <next> [--build N] [--apply]
  bun scripts/release/apple/app-store-version.ts recreate --from <current> --to <next> [--build N] [--apply]
  bun scripts/release/apple/app-store-version.ts attach --version <v> --build N [--apply]
  bun scripts/release/apple/app-store-version.ts submit --version <v> --build N [--release-at <iso> | --release-after-approval | --release-manually] [--apply]
  bun scripts/release/apple/app-store-version.ts hold-release --version <v> [--apply]

Print the requests and write nothing unless --apply is passed. Never run --apply
yourself: dry runs only; submit --apply waits for explicit approval.`;

async function main(): Promise<void> {
  const { positionals, options } = parseArgs(process.argv.slice(2));
  const command = positionals[0];
  const bundleId = typeof options["bundle-id"] === "string" ? options["bundle-id"] : DEFAULT_BUNDLE_ID;
  const platform = typeof options.platform === "string" ? options.platform : DEFAULT_PLATFORM;
  const apply = options.apply === true;

  switch (command) {
    case "show":
      await cmdShow(bundleId, platform);
      return;
    case "rename":
      await cmdRename(bundleId, platform, { positionals, options }, apply);
      return;
    case "recreate":
      await cmdRecreate(bundleId, platform, { positionals, options }, apply);
      return;
    case "attach":
      await cmdAttach(bundleId, platform, { positionals, options }, apply);
      return;
    case "create":
      await cmdCreate(bundleId, platform, { positionals, options }, apply);
      return;
    case "submit":
      await cmdSubmit(bundleId, platform, { positionals, options }, apply);
      return;
    case "hold-release":
      await cmdHoldRelease(bundleId, platform, { positionals, options }, apply);
      return;
    default:
      console.log(HELP);
      process.exit(command === "--help" || command === "-h" ? 0 : 1);
  }
}

if (import.meta.main) {
  main().catch((error) => {
    console.error(error?.message || error);
    process.exit(1);
  });
}
