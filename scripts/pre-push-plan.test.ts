import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { planForPaths, roamPlugins } from "./pre-push-plan";

describe("pre-push gate planning", () => {
  test.each([
    ["docs only", ["README.md", "docs/usage.md"], ["none", "none", false]],
    ["generic docs only", ["README.md", "docs/index.md"], ["none", "none", false]],
    ["testing guide doc", ["dev/testing/README.md"], ["none", "none", false]],
    ["dev data", ["dev/testing/lane-budgets.json"], ["none", "none", true]],
    ["server source", ["server/src/server.ts"], ["changed", "none", false]],
    ["server tests", ["server/tests/server.test.ts"], ["changed", "none", false]],
    ["server critical source", ["server/src/pairing-code.ts"], ["changed", "none", false]],
    ["server critical session source", ["server/src/session-lifecycle.ts"], ["changed", "none", false]],
    ["server approval source", ["server/src/pairing-approval.ts"], ["changed", "none", false]],
    ["server auth source", ["server/src/mcp-auth.ts"], ["changed", "none", false]],
    ["server identity route", ["server/src/routes/identity.ts"], ["changed", "none", false]],
    ["server session route", ["server/src/routes/session-files.ts"], ["changed", "none", false]],
    ["server session source", ["server/src/session-commands.ts"], ["changed", "none", false]],
    ["server durable session source", ["server/src/durable-session-doc.ts"], ["changed", "none", false]],
    ["server local sessions source", ["server/src/local-sessions.ts"], ["changed", "none", false]],
    ["server storage source", ["server/src/storage/foo.ts"], ["changed", "none", false]],
    ["server state store", ["server/src/state-store/foo.ts"], ["changed", "none", false]],
    ["server app event stream", ["server/src/app-event-stream.ts"], ["changed", "none", false]],
    ["server secret patterns", ["server/src/shared/secret-patterns.ts"], ["changed", "none", false]],
    ["server code the plugin shares", ["server/src/shared/push/hpke.ts"], ["changed", "none", false]],
    ["server pairing cli", ["server/src/cli/commands/pair-code.ts"], ["changed", "none", false]],
    ["server tailscale source", ["server/src/tailscale-pair.ts"], ["changed", "none", false]],
    ["server runtime worker", ["server/src/tls-preparation-worker.ts"], ["changed", "none", false]],
    ["server config", ["server/vitest.config.ts"], ["changed", "none", false]],
    ["server package", ["server/package.json"], ["changed", "none", false]],
    ["Bun lane pin", ["server/.bun-version"], ["changed", "none", false]],
    ["server protocol fixture tsconfig", ["server/tsconfig.protocol-fixtures.json"], ["changed", "none", false]],
    ["server knip config", ["server/knip.json"], ["changed", "none", false]],
    ["server e2e", ["server/e2e/pairing.ts"], ["changed", "none", false]],
    ["server plugin", ["server/plugins/ask/server.ts"], ["changed", "none", false]],
    ["server plugins manifest", ["server/plugins/package.json"], ["changed", "none", false]],
    ["server shared plugin file", ["server/plugins/classic-params.ts"], ["changed", "none", false]],
    ["server script", ["server/scripts/check-home-paths.ts"], ["changed", "none", false]],
    ["server harness", ["server/tests/harness/temp-dir.ts"], ["changed", "none", false]],
    ["pi extension", ["pi-extensions/oppi-roam/server.ts"], ["changed", "none", false]],
    ["iOS app", ["clients/apple/Oppi/App/OppiApp.swift"], ["none", "unit", false]],
    ["iOS unit tests", ["clients/apple/OppiTests/Network/APIClientTests.swift"], ["none", "unit", false]],
    ["iOS E2E", ["clients/apple/OppiE2ETests/ReleaseGateE2ETests.swift"], ["none", "all", false]],
    ["iOS UI tests", ["clients/apple/OppiUITests/LaunchTests.swift"], ["none", "all", false]],
    ["iOS widget", ["clients/apple/OppiControlWidget/Widget.swift"], ["none", "all", false]],
    ["iOS extension", ["clients/apple/OppiShareExtension/Share.swift"], ["none", "all", false]],
    ["debug harness", ["clients/apple/OppiDebugHarness/Stage.swift"], ["none", "unit", false]],
    ["QA support", ["clients/apple/QAVerificationSupport/OppiTestLaunch.swift"], ["none", "all", false]],
    ["Apple protocol model", ["clients/apple/OppiCore/Models/ServerMessage.swift"], ["none", "unit", false]],
    ["shared Apple source", ["clients/apple/Shared/SharedConstants.swift"], ["none", "unit", false]],
    ["Apple project", ["clients/apple/project.yml"], ["none", "all", false]],
    ["Apple package pins", ["clients/apple/Package.resolved"], ["none", "all", false]],
    ["Apple xcconfig", ["clients/apple/Base.xcconfig"], ["none", "unit", false]],
    ["Apple project generator", ["clients/apple/scripts/generate-project.sh"], ["none", "unit", true]],
    ["Apple xcode pin", ["clients/apple/scripts/xcode-toolchain.txt"], ["none", "unit", true]],
    ["Apple sim-pool build code", ["clients/apple/scripts/sim-pool-ops.ts"], ["none", "unit", true]],
    ["Apple unit shards", ["clients/apple/scripts/unit-shards.ts"], ["none", "unit", true]],
    ["Apple hot-reload script", ["clients/apple/scripts/hot-reload.ts"], ["none", "none", true]],
    ["Apple QA script", ["clients/apple/scripts/qa-verify.ts"], ["none", "none", true]],
    ["Apple shard weights data", ["clients/apple/scripts/unit-shard-seconds.json"], ["none", "none", true]],
    ["Apple unit shards test", ["clients/apple/scripts/unit-shards.test.ts"], ["none", "none", true]],
    ["accessibility id guard", ["scripts/ax-id-guard.ts", "scripts/ax-id-baseline.json"], ["none", "none", true]],
    ["document edit guard", ["scripts/document-edit-guard.ts"], ["none", "none", true]],
    ["icon registry guard", ["scripts/icon-registry-guard.ts", "scripts/icon-registry-baseline.json"], ["none", "none", true]],
    ["theme surface guard", ["scripts/theme-surface-guard.ts"], ["none", "none", true]],
    ["UIKit structure guard", ["scripts/uikit-structure-guard.ts", "scripts/uikit-structure-baseline.json"], ["none", "none", true]],
    ["Apple UI guardrails", ["scripts/duplication-scan.ts"], ["none", "none", true]],
    ["protocol", ["protocol/server-messages.json"], ["changed", "unit", false]],
    ["server protocol model", ["server/src/shared/types/protocol.ts"], ["changed", "unit", false]],
    ["server session protocol model", ["server/src/shared/types/session.ts"], ["changed", "unit", false]],
    ["server thinking levels protocol type", ["server/src/shared/thinking-levels.ts"], ["changed", "unit", false]],
    ["gate policy", [".githooks/pre-push"], ["none", "unit", true]],
    ["gate planner", ["scripts/pre-push-plan.ts"], ["none", "unit", true]],
    ["gate affected tests", ["scripts/affected-tests.ts"], ["none", "unit", true]],
    ["heavy-job semaphore", ["scripts/heavy.sh"], ["none", "unit", true]],
    ["heavy-job semaphore test", ["scripts/heavy.test.ts"], ["none", "none", true]],
    ["gate allowlist", [".gitignore"], ["none", "none", true]],
    ["test-health audit", ["scripts/test-health-audit.ts", "scripts/test-health-audit.test.ts"], ["none", "none", true]],
    ["batch gate", ["scripts/batch-gate.ts"], ["none", "unit", true]],
    ["app runs", ["scripts/app-run-job.sh"], ["none", "unit", true]],
    ["gate report", ["scripts/gate-report.ts"], ["none", "unit", true]],
    ["worker gate", ["scripts/worker-gate.sh"], ["none", "unit", true]],
    ["changelog fragment", ["changelog/fixed/x.md"], ["none", "none", false]],
    ["changelog", ["CHANGELOG.md"], ["none", "none", false]],
    ["docs oppi page", ["docs/oppi/index.md"], ["none", "none", false]],
    ["architecture guard script", ["server/scripts/check-architecture-boundaries.ts"], ["changed", "none", false]],
    ["unknown path", ["tools/release.ts"], ["none", "unit", false]],
    ["mixed root gate and Apple script", [".githooks/pre-push", "clients/apple/scripts/sim-pool-ops.ts"], ["none", "unit", true]],
  ] as const)("classifies %s", (_name, paths, expected) => {
    const plan = planForPaths(paths);
    expect([plan.server, plan.apple, plan.harness]).toEqual(expected);
  });

  test("takes the strongest union for mixed changes", () => {
    const plan = planForPaths([
      "server/src/server.ts",
      "server/package-lock.json",
      "clients/apple/Oppi/App/OppiApp.swift",
      "clients/apple/OppiUITests/LaunchTests.swift",
    ]);

    expect(plan.server).toBe("changed");
    expect(plan.apple).toBe("all");
  });

  test("unknown paths are recorded for the iOS selection", () => {
    expect(planForPaths(["tools/release.ts", "server/src/server.ts"]).unknownPaths).toEqual(["tools/release.ts"]);
  });

  test("dev docs, budgets, and their guard", () => {
    for (const paths of [["dev/architecture-client.md"], ["dev/testing/apple.md"], ["dev/doc-budgets.json"], ["scripts/dev-docs-guard.ts"]]) {
      expect(planForPaths(paths).docs).toBe(true);
    }
    for (const paths of [["dev/testing/lane-budgets.json"], ["docs/usage.md", "README.md"], ["server/src/server.ts"]]) {
      expect(planForPaths(paths).docs).toBe(false);
    }
  });

  test("changelog fragments, the changelog, public docs, and the checker", () => {
    for (const paths of [["changelog/fixed/x.md"], ["CHANGELOG.md"], ["docs/extensions/views.md"], ["scripts/release/changelog.ts"]]) {
      expect(planForPaths(paths).changelog).toBe(true);
    }
    for (const paths of [["dev/architecture.md"], ["README.md"], ["server/src/server.ts"]]) {
      expect(planForPaths(paths).changelog).toBe(false);
    }
  });

  const plugins = ["garden", "orchard"];
  test.each([
    ["a plugin's file", ["pi-extensions/garden/server.ts"], ["garden"]],
    ["a plugin's test and its manifest", ["pi-extensions/garden/test/a.test.ts", "pi-extensions/orchard/package.json"], plugins],
    ["an extension that is no Roam plugin", ["pi-extensions/garden-shed/index.ts"], []],
    ["text for people alone", ["pi-extensions/garden/README.md", "pi-extensions/garden/CHANGELOG.md", "pi-extensions/garden/LICENSE"], []],
    ["a README beside code", ["pi-extensions/garden/README.md", "pi-extensions/garden/web.tsx"], ["garden"]],
    ["what every plugin's tests load first", ["pi-extensions/no-watch.mts"], plugins],
    ["shared server code", ["server/src/shared/push/hpke.ts"], plugins],
    ["file formats the build bakes in", ["protocol/formats.json"], plugins],
    ["the server's version and packages", ["server/package-lock.json"], plugins],
    ["other server code", ["server/src/server.ts", "server/plugins/package.json"], []],
  ])("Roam plugins checked for %s", (_name, paths, expected) => {
    expect(planForPaths(paths, plugins).roamPlugins).toEqual(expected);
  });

  test("finds Roam plugins by plugin.json and their peer dependency", () => {
    const root = mkdtempSync(join(tmpdir(), "roam-plugins-"));
    try {
      const folder = (name: string, files: Record<string, object>) => {
        mkdirSync(join(root, "pi-extensions", name), { recursive: true });
        for (const [file, value] of Object.entries(files)) writeFileSync(join(root, "pi-extensions", name, file), JSON.stringify(value));
      };
      const roam = { peerDependencies: { "@earendil-works/pi-roam": "^1.0.0" } };
      folder("plugin", { "plugin.json": {}, "package.json": roam });
      folder("no-manifest", { "package.json": roam });
      folder("other-host", { "plugin.json": {}, "package.json": { peerDependencies: { "@earendil-works/pi-coding-agent": "*" } } });
      expect(roamPlugins(root)).toEqual(["plugin"]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("deduplicates and sorts paths for deterministic cache input", () => {
    const plan = planForPaths(["server/src/z.ts", "server/src/a.ts", "server/src/z.ts"]);
    expect(plan.changedPaths).toEqual(["server/src/a.ts", "server/src/z.ts"]);
  });
});
