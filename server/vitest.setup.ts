/**
 * Isolate every Vitest worker from developer-machine state.
 *
 * Git exports repository-local variables to hooks. Tests that create fixture
 * repositories must not inherit those variables and mutate the checkout instead.
 * Integration and unit paths that call discoverLocalSessions / getPiSessionsRoot
 * must also not cold-scan ~/.pi/agent/sessions (thousands of JSONLs on busy machines).
 * OPPI_LOCAL_SESSIONS_ROOT is read dynamically by local-sessions.ts.
 */
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, vi } from "vitest";
import { machineGondolinImageStore } from "./vitest.gondolin-image-store.js";

// Node's os.homedir() reads HOME on every call; Bun's reads it once at launch. The temp home
// below, and tests that point HOME at a fixture, change HOME after launch, so under Bun the
// code under test would see the developer's real home. Give it Node's behaviour here.
// Production sets HOME before launch, so both runtimes agree there. Dependencies Vitest does
// not transform miss this mock; vitest.global-setup.ts launches Bun workers with a temp home.
// Tests that mock node:os themselves replace this one. Bun only: on Node even a pass-through
// mock of node:os left files in the per-file temp home at teardown.
if (process.versions.bun) {
  const homeFollowingOs = async (importOriginal: () => Promise<typeof import("node:os")>) => {
    const os = await importOriginal();
    const homedir = () => process.env.HOME || os.homedir();
    return { ...os, homedir, default: { ...os, homedir } };
  };
  vi.doMock("node:os", homeFollowingOs);
  vi.doMock("os", homeFollowingOs);
}

export function sanitizeGitLocalEnvironment(
  environment: NodeJS.ProcessEnv,
  localVariableNames: Iterable<string>,
): void {
  for (const name of localVariableNames) delete environment[name];

  // GIT_CONFIG_COUNT is repository-local, but Git does not include its numbered
  // key/value companions in `rev-parse --local-env-vars`.
  for (const name of Object.keys(environment)) {
    if (/^GIT_CONFIG_(?:KEY|VALUE)_\d+$/.test(name)) delete environment[name];
  }
}

/**
 * OPPI_TAILSCALE_BIN redirects every `tailscale` lookup. A developer who exports
 * it for the macOS app CLI would make in-process tests bypass their fake-PATH
 * setups and run `<bin> cert` for real. Tests that need a specific binary set it
 * themselves; CLI spawns get a stopped fake from tests/harness/cli-process.ts.
 */
export function clearTailscaleBinaryOverride(environment: NodeJS.ProcessEnv): void {
  delete environment.OPPI_TAILSCALE_BIN;
}
clearTailscaleBinaryOverride(process.env);

const PROVIDER_AUTH_ENV_VARS = [
  "ANTHROPIC_AUTH_TOKEN",
  "ANTHROPIC_OAUTH_TOKEN",
  "COPILOT_GITHUB_TOKEN",
  "HF_TOKEN",
  "GOOGLE_CLOUD_PROJECT",
  "GCLOUD_PROJECT",
  "GOOGLE_CLOUD_LOCATION",
  "GOOGLE_APPLICATION_CREDENTIALS",
  "AWS_PROFILE",
  "AWS_ACCESS_KEY_ID",
  "AWS_SECRET_ACCESS_KEY",
  "AWS_BEARER_TOKEN_BEDROCK",
  "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI",
  "AWS_CONTAINER_CREDENTIALS_FULL_URI",
  "AWS_WEB_IDENTITY_TOKEN_FILE",
] as const;

/**
 * Pi's model registry treats any matching provider API key or cloud credential in the
 * shell environment as a signed-in model provider. Scrub them so tests that expect an
 * unauthenticated server (or deterministic model selection) never depend on the
 * developer's shell. Tests that need a key set it themselves.
 */
export function clearProviderAuthEnvironment(environment: NodeJS.ProcessEnv): void {
  for (const name of Object.keys(environment)) {
    if (name.endsWith("_API_KEY")) delete environment[name];
  }
  for (const name of PROVIDER_AUTH_ENV_VARS) delete environment[name];
}
clearProviderAuthEnvironment(process.env);

const gitLocalVariableNames = execFileSync("git", ["rev-parse", "--local-env-vars"], {
  encoding: "utf8",
})
  .split("\n")
  .filter(Boolean);
sanitizeGitLocalEnvironment(process.env, gitLocalVariableNames);

const existing = process.env.OPPI_LOCAL_SESSIONS_ROOT?.trim();
const localSessionsRoot =
  existing && existing.length > 0
    ? existing
    : mkdtempSync(join(tmpdir(), "oppi-vitest-local-sessions-"));

mkdirSync(localSessionsRoot, { recursive: true });
process.env.OPPI_LOCAL_SESSIONS_ROOT = localSessionsRoot;

// Remove the worker-temp roots we created once the file's tests finish (process "exit"
// hooks do not run when Vitest terminates a worker). Leave pre-set roots alone so callers
// can point a single suite at a fixture tree.
if (!existing) {
  afterAll(() => {
    rmSync(localSessionsRoot, { recursive: true, force: true });
  });
}

// Pi reads mcp.json, settings, trust, and credentials from its agent dir. Sessions
// started by tests must never connect the developer's MCP servers or read their
// logins; tests that need Pi config point PI_CODING_AGENT_DIR at their own fixture.
const piAgentDir = mkdtempSync(join(tmpdir(), "oppi-vitest-pi-agent-"));
process.env.PI_CODING_AGENT_DIR = piAgentDir;
afterAll(() => {
  rmSync(piAgentDir, { recursive: true, force: true });
});

// Gondolin boots its guest from an image store that the SDK fills by pulling the guest image from
// GitHub (the builtin image registry, then the release archive). HOME points at a temp dir here,
// so that store would live in a throwaway cache: every file of every run pulls the image again,
// and a host without network cannot boot a VM at all. Keep the store on the machine instead — the
// first run on a host fetches it once, every later run is offline. GONDOLIN_IMAGE_STORE is the
// SDK's own knob for the store, and `tests/helpers/real-vm.ts` skips a real-VM test that has none.
// Under Bun, vitest.global-setup.ts has already set it: HOME here is that run's temp home.
process.env.GONDOLIN_IMAGE_STORE ??= machineGondolinImageStore();

// Skill discovery (Pi's SDK and Oppi's resource service) reads ~/.agents/skills,
// ~/.claude/skills and other user-level dirs through os.homedir(), which follows HOME. A skill
// the developer installs there must not change what tests see, so every file runs against an
// empty temp home. Tests that need a populated home set HOME themselves and restore it.
const home = mkdtempSync(join(tmpdir(), "oppi-vitest-home-"));
process.env.HOME = home;
process.env.USERPROFILE = home;
afterAll(() => {
  rmSync(home, { recursive: true, force: true });
});
