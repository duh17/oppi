#!/usr/bin/env bun

import { existsSync, readdirSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";

export type ServerGateMode = "none" | "changed" | "full";
export type AppleGateMode = "none" | "unit" | "all";

export type PrePushPlan = {
  server: ServerGateMode;
  apple: AppleGateMode;
  harness: boolean;
  docs: boolean;
  changelog: boolean;
  /** Folders in pi-extensions/ whose own `npm run check` runs. */
  roamPlugins: string[];
  changedPaths: string[];
  /** Paths no rule classified: full lanes on both sides (fail closed). */
  unknownPaths: string[];
};

function affectsDevDocs(path: string): boolean {
  return (path.startsWith("dev/") && path.endsWith(".md"))
    || path === "dev/doc-budgets.json"
    || path === "scripts/dev-docs-guard.ts";
}

// Changelog links point into docs/, so a renamed heading there can break a fragment or the newest release.
function affectsChangelog(path: string): boolean {
  return path.startsWith("changelog/")
    || path === "CHANGELOG.md"
    || path.startsWith("docs/")
    || path === "scripts/release/changelog.ts";
}

const SERVER_RANK: ServerGateMode[] = ["none", "changed", "full"];
const APPLE_RANK: AppleGateMode[] = ["none", "unit", "all"];

function stronger<T extends string>(rank: readonly T[], lhs: T, rhs: T): T {
  return rank.indexOf(rhs) > rank.indexOf(lhs) ? rhs : lhs;
}

function isDocumentation(path: string): boolean {
  return path === "LICENSE"
    || path === "SECURITY.md"
    || path === "CHANGELOG.md"
    || path === "README.md"
    || path.startsWith("docs/")
    || path.startsWith("changelog/")
    || path.endsWith(".md");
}

const GENERIC_SERVER_BASENAMES = new Set(["README.md", "index.md", "package.json", "tsconfig.json", "LICENSE"]);

/** Basename with extension for server-test name matching (outside server/, not changelog/generic). */
export function serverBasenameCandidate(path: string): string | null {
  if (path.startsWith("server/")) return null;
  if (path.startsWith("changelog/") || path === "CHANGELOG.md") return null;
  const base = basename(path);
  return GENERIC_SERVER_BASENAMES.has(base) ? null : base;
}

export function isProtocolBoundaryPath(path: string): boolean {
  return path.startsWith("protocol/")
    || path.startsWith("server/src/shared/types/")
    || path === "server/src/shared/thinking-levels.ts";
}

export function isIosCriticalPath(path: string): boolean {
  if (!path.startsWith("clients/apple/")) return false;
  const rel = path.slice("clients/apple/".length);
  if (/^OppiCore\/(Client|Models|Runtime|Sessions|Stores)\//.test(rel)) return true;
  if (/^Oppi\/Core\/(Networking|Runtime|Push|Models|WireGuard)\//.test(rel)) return true;
  if (/^Oppi\/Features\/(Approvals|Onboarding|Sessions|Servers)\//.test(rel)) return true;
  if (/^Shared\/(Auth|AIConsent|AppLock)\//.test(rel)) return true;
  return /(Keychain|Credential|Auth|Pairing|SignIn|Approval|Permission|Session(Store|Manager)|DeviceKey|Biometric|AppLock|ScopedLock|ConnectionCoordinator|ServerStore|LocalDataProtection|Invite|Consent|MessageQueue|TimelineCache)/.test(rel);
}

const UNIT_RUNNER_FILES = new Set(["unit-shards.ts", "sim-pool.sh", "sim-pool.ts", "build-root.ts", "xcode-toolchain.ts", "xcode-cache-args.ts"]);

export function isUnitRunnerPath(path: string): boolean {
  if (!path.startsWith("clients/apple/scripts/")) return false;
  const rel = path.slice("clients/apple/scripts/".length);
  return UNIT_RUNNER_FILES.has(rel) || (/^sim-pool-[a-z-]+\.ts$/.test(rel) && rel !== "sim-pool-test-support.ts");
}

const GATE_CODE_PATHS = new Set([
  ".githooks/pre-push",
  "scripts/pre-push-plan.ts",
  "scripts/affected-tests.ts",
  "scripts/app-run.ts",
  "scripts/app-run-job.sh",
  "scripts/batch-gate.ts",
  "scripts/gate-report.ts",
  "scripts/heavy.sh",
  "scripts/worker-gate.sh",
]);

export function isGateCodePath(path: string): boolean {
  return GATE_CODE_PATHS.has(path) || isUnitRunnerPath(path);
}

export function isAppleBuildScriptPath(path: string): boolean {
  if (isUnitRunnerPath(path)) return true;
  return path === "clients/apple/scripts/generate-project.sh"
    || path === "clients/apple/scripts/xcode-toolchain.txt"
    || path === "clients/apple/scripts/xcode-toolchain.sh"
    || path === "clients/apple/scripts/xcodegen-version.txt"
    || path === "clients/apple/scripts/ensure-prebuilt-frameworks.sh";
}

const GUARDS = new Set([
  "scripts/ax-id-guard.ts", "scripts/document-edit-guard.ts", "scripts/duplication-scan.ts",
  "scripts/icon-registry-guard.ts", "scripts/theme-surface-guard.ts", "scripts/uikit-structure-guard.ts",
  "scripts/screenshot-screen-guard.ts", "scripts/scroll-offset-guard.ts", "scripts/plugin-screen-guard.ts",
]);
const GUARD_BASELINES: Record<string, string> = {
  "scripts/ax-id-baseline.json": "scripts/ax-id-guard.ts",
  "scripts/icon-registry-baseline.json": "scripts/icon-registry-guard.ts",
  "scripts/uikit-structure-baseline.json": "scripts/uikit-structure-guard.ts",
};

export function guardForPath(path: string): string | null {
  return GUARD_BASELINES[path] ?? (GUARDS.has(path) ? path : null);
}

const SERVER_CRITICAL_BASENAMES = /^(?:pairing-code|auth-module|stream-auth-renewal|invite|request-principal|request-trust|sessions|stream|event-ring|project-trust|durable-conversation-stream|sdk-backend|sdk-ui-bridge)\.ts$/;
const SERVER_CRITICAL_PREFIXES = ["session", "durable-session", "durable-store", "local-sessions", "storage", "credential-", "ws-", "provider-auth", "pair", "tailscale"];

export function isServerCriticalSource(path: string): boolean {
  if (!path.startsWith("server/src/")) return false;
  const rel = path.slice("server/src/".length);
  // The oppi-roam plugin runs this code too: pairing, push, credentials, chat frames.
  if (rel.startsWith("shared/")) return true;
  const base = rel.split("/").pop() ?? rel;
  if (SERVER_CRITICAL_BASENAMES.test(base)) return true;
  if (SERVER_CRITICAL_PREFIXES.some((prefix) => base.startsWith(prefix))) return true;
  if (/approval/i.test(base) || /auth/i.test(base) || /pairing/i.test(base)) return true;
  if (rel.startsWith("storage/") || rel.startsWith("state-store")) return true;
  if (rel === "provider-auth" || rel.startsWith("provider-auth/")) return true;
  if (/^routes\/(?:identity|sessions|session-[^/]+)\.ts$/.test(rel)) return true;
  if (rel === "app-event-stream.ts") return true;
  if (base.endsWith("-worker.ts")) return true;
  return false;
}

const SERVER_FULL_CONFIG = new Set([
  "server/package.json",
  "server/package-lock.json",
  "server/.bun-version",
  "server/tsconfig.json",
]);

export function serverFullReason(path: string): string | null {
  if (isProtocolBoundaryPath(path)) return `${path} is the protocol boundary`;
  if (isServerCriticalSource(path)) return `${path} is a critical server source`;
  if (SERVER_FULL_CONFIG.has(path) || path === "server/tsconfig.v1-types.json" || path.startsWith("server/vitest")) {
    return `${path} is a server configuration input`;
  }
  if (path.startsWith("server/tests/harness/")) return `${path} is the server test harness`;
  if (path.startsWith("server/plugins/") && !/^server\/plugins\/[^/]+\//.test(path)) {
    return `${path} is a shared plugin input`;
  }
  return null;
}

export const PI_ROAM = "@earendil-works/pi-roam";

/** The Pi Roam plugins of the checkout at `root`: folders in pi-extensions/ with a plugin.json and Pi Roam as a peer. */
export function roamPlugins(root = join(import.meta.dir, "..")): string[] {
  const parent = join(root, "pi-extensions");
  return readdirSync(parent).filter((name) => {
    const manifest = join(parent, name, "package.json");
    return existsSync(join(parent, name, "plugin.json")) && existsSync(manifest)
      && JSON.parse(readFileSync(manifest, "utf8")).peerDependencies?.[PI_ROAM] !== undefined;
  }).sort();
}

// What the plugins' builds and tests read outside their folders: what their tests load first, the shared server code
// they bundle (it imports nothing of server/src outside itself: architecture-layer-rules.mjs), the file formats and push
// vectors, and the server's version and packages. Any of it touches every plugin, whether or not that one bundles it today.
const ROAM_PLUGIN_INPUT = /^(?:pi-extensions\/no-watch\.mts$|server\/src\/shared\/|protocol\/|server\/package(?:-lock)?\.json$)/;

/** Those of `plugins` that `path` touches. Text for people (Markdown, a license) is no input of a check. */
function touchedRoamPlugins(path: string, plugins: readonly string[]): readonly string[] {
  if (path.endsWith(".md") || basename(path) === "LICENSE") return [];
  if (ROAM_PLUGIN_INPUT.test(path)) return plugins;
  // A test of oppi-roam runs the example.
  const example = path.startsWith("pi-extensions/example-recipes/");
  return plugins.filter((plugin) => path.startsWith(`pi-extensions/${plugin}/`) || (example && plugin === "oppi-roam"));
}

/** Targets whose sources no OppiTests file can import. */
export const APPLE_NO_UNIT_TESTS = [
  "OppiUITests/",
  "OppiE2ETests/",
  "OppiPerfTests/",
  "QAVerificationSupport/",
];

export const APPLE_BUILD_ONLY = [
  ...APPLE_NO_UNIT_TESTS,
  "OppiActivityExtension/",
  "OppiControlWidget/",
  "OppiNotificationService/",
  "OppiShareExtension/",
];

export const APPLE_APP_DIRS = ["Oppi/", "OppiCore/", "Shared/", "Packages/"];

type PathClass = {
  server: ServerGateMode;
  apple: AppleGateMode;
  harness: boolean;
  unknown?: boolean;
};

function classifyPath(path: string): PathClass {
  const none = (harness = false): PathClass => ({ server: "none", apple: "none", harness });

  if (isProtocolBoundaryPath(path)) return { server: "full", apple: "unit", harness: false };
  if (isGateCodePath(path)) return { server: "full", apple: "unit", harness: true };

  if (path.startsWith("server/")) {
    return { server: serverFullReason(path) ? "full" : "changed", apple: "none", harness: false };
  }

  if (path.startsWith("pi-extensions/")) return { server: "changed", apple: "none", harness: false };

  if (path.startsWith("clients/apple/")) {
    const rel = path.slice("clients/apple/".length);
    if (rel.startsWith("scripts/")) {
      return { server: "none", apple: isAppleBuildScriptPath(path) ? "unit" : "none", harness: true };
    }
    if (APPLE_BUILD_ONLY.some((prefix) => rel.startsWith(prefix))) {
      return { server: "none", apple: "all", harness: false };
    }
    if (rel === "project.yml" || rel === "Package.resolved") {
      return { server: "none", apple: "all", harness: false };
    }
    if (rel.startsWith("docs/") || rel.endsWith(".md")) return none();
    return { server: "none", apple: "unit", harness: false };
  }

  if (path.startsWith("scripts/") || path.startsWith(".githooks/") || path.startsWith(".github/")
    || (!path.includes("/") && path.startsWith("."))) {
    return none(true);
  }

  if (path.startsWith("dev/")) return path.endsWith(".md") ? none() : none(true);

  if (isDocumentation(path)) return none();

  return { server: "full", apple: "unit", harness: false, unknown: true };
}

export function planForPaths(inputPaths: Iterable<string>, plugins: readonly string[] = roamPlugins()): PrePushPlan {
  const changedPaths = [...new Set([...inputPaths].filter(Boolean))].sort();
  let server: ServerGateMode = "none";
  let apple: AppleGateMode = "none";
  let harness = false;
  let docs = false;
  let changelog = false;
  const touched = new Set<string>();
  const unknownPaths: string[] = [];

  for (const path of changedPaths) {
    if (affectsDevDocs(path)) docs = true;
    if (affectsChangelog(path)) changelog = true;
    for (const plugin of touchedRoamPlugins(path, plugins)) touched.add(plugin);
    const classified = classifyPath(path);
    server = stronger(SERVER_RANK, server, classified.server);
    apple = stronger(APPLE_RANK, apple, classified.apple);
    harness ||= classified.harness;
    if (classified.unknown) unknownPaths.push(path);
  }

  return { server, apple, harness, docs, changelog, roamPlugins: [...touched].sort(), changedPaths, unknownPaths };
}

function usage(): never {
  console.error("Usage: scripts/pre-push-plan.ts (--paths-file <path> | --paths0-file <path>) [--format shell|json]");
  process.exit(2);
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  const textFileIndex = args.indexOf("--paths-file");
  const zeroFileIndex = args.indexOf("--paths0-file");
  const fileIndex = textFileIndex >= 0 ? textFileIndex : zeroFileIndex;
  if (fileIndex < 0 || !args[fileIndex + 1]) usage();
  const formatIndex = args.indexOf("--format");
  const format = formatIndex >= 0 ? args[formatIndex + 1] : "json";
  if (format !== "json" && format !== "shell") usage();

  const separator = zeroFileIndex >= 0 ? "\0" : "\n";
  const paths = readFileSync(args[fileIndex + 1]!, "utf8").split(separator).filter(Boolean);
  const plan = planForPaths(paths);
  if (format === "json") {
    console.log(JSON.stringify(plan, null, 2));
  } else {
    console.log(`SERVER_MODE=${plan.server}`);
    console.log(`APPLE_MODE=${plan.apple}`);
    console.log(`HARNESS_CHANGED=${plan.harness ? 1 : 0}`);
    console.log(`DOCS_CHANGED=${plan.docs ? 1 : 0}`);
    console.log(`CHANGELOG_CHANGED=${plan.changelog ? 1 : 0}`);
    console.log(`ROAM_PLUGINS=${plan.roamPlugins.join(" ")}`);
    console.log(`CHANGED_COUNT=${plan.changedPaths.length}`);
  }
}
