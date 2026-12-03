import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const MAX_FILE_WORKERS = 8;

/**
 * File-worker cap. OPPI_VITEST_MAX_WORKERS may only lower it: Vitest treats 0 and NaN as
 * unset (one worker per core), so a typo must fail instead of silently removing the cap.
 */
export function resolveMaxWorkers(raw: string | undefined): number {
  if (raw === undefined) return MAX_FILE_WORKERS;
  const workers = /^\d+$/.test(raw) ? Number(raw) : Number.NaN;
  if (!Number.isInteger(workers) || workers < 1 || workers > MAX_FILE_WORKERS) {
    throw new Error(
      `OPPI_VITEST_MAX_WORKERS must be an integer from 1 to ${MAX_FILE_WORKERS}, got ${JSON.stringify(raw)}`,
    );
  }
  return workers;
}

export default defineConfig({
  test: {
    testTimeout: 10_000,
    // CLI tests launch child processes; cap file workers so host-core fan-out does
    // not starve nested subprocesses or the concurrent Apple pre-push lane.
    // 8 because the CLI suite is split into several files that overlap: at 4 workers the
    // full suite took 192 s (cli.test.ts alone 181 s); the 4-file split at 8 workers took
    // 108 s with 5838/5838 passing. Set OPPI_VITEST_MAX_WORKERS to lower it on a busy host.
    maxWorkers: resolveMaxWorkers(process.env.OPPI_VITEST_MAX_WORKERS),
    // Build the CLI once in an invocation-local directory so parallel test files or
    // external release builds cannot mutate the executable and docs under test.
    globalSetup: ["./vitest.global-setup.ts"],
    // temp-guard scopes TMPDIR to the file and fails it on leftovers; it must come first
    // (see vitest.temp-guard.ts). setup points OPPI_LOCAL_SESSIONS_ROOT at a temp tree
    // before any test file imports local-sessions discovery (avoids scanning the developer
    // home Pi sessions root).
    setupFiles: ["./vitest.temp-guard.ts", "./vitest.setup.ts"],
    exclude: [
      "dist/**",
      "node_modules/**",
      "e2e/**",
      "proxy-review/**",
      // Plugins' own tests, written for `bun test` (run it in the plugin's folder).
      "plugins/background-jobs/*.test.ts",
      "plugins/subagents/*.test.ts",
      "plugins/example-rex-panes/*.test.ts",
    ],
    coverage: {
      provider: "v8",
      include: ["src/**/*.ts", "plugins/**/*.ts"],
      exclude: [
        "src/cli.ts", // CLI entry point — not unit-testable
        "src/server-metric-registry.ts", // const registry + types — no logic to test
        "src/routes/types.ts", // type-only exports — no runtime code
        "plugins/**/*.test.ts",
      ],
      reporter: ["text", "json-summary"],
      reportsDirectory: "coverage",
      thresholds: {
        statements: 70,
        branches: 63,
        functions: 77,
        lines: 70,
      },
    },
  },
  resolve: {
    alias: [
      // Tests import plugin facets directly; production evaluates them only through the plugin
      // host, which hands them the server's `oppi/v1` the same way.
      {
        find: /^oppi\/v1$/,
        replacement: fileURLToPath(new URL("./src/oppi-v1.ts", import.meta.url)),
      },
      {
        find: /^oppi\/v1\/schema$/,
        replacement: fileURLToPath(new URL("./src/oppi-v1-schema.ts", import.meta.url)),
      },
      // Resolve .js imports to .ts sources (NodeNext moduleResolution)
      { find: /^(\..+)\.js$/, replacement: "$1.ts" },
    ],
  },
});
