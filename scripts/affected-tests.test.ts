import { describe, expect, test } from "bun:test";
import { parseVitestList, selectHarness, selectIos, selectServerExtras, topLevelDeclarations, type IosTestFile } from "./affected-tests";

const testFiles: IosTestFile[] = [
  { path: "clients/apple/OppiTests/Settings/SettingsViewTests.swift", text: "struct SettingsViewTests {\n    @Test func a() {}\n}\n" },
  { path: "clients/apple/OppiTests/Icons/IconTests.swift", text: "struct IconTests {\n    @Test func pick() {}\n}\n" },
  { path: "clients/apple/OppiTests/Icons/AssetNamedTests.swift", text: 'let asset = "SettingsView"\nstruct AssetNamedTests {\n    @Test func pick() {}\n}\n' },
  { path: "clients/apple/OppiTests/Chat/ChatTests.swift", text: "struct ChatTests {\n    @Test func sends() {}\n}\n" },
  { path: "clients/apple/OppiTests/Chat/SettingsModelTests.swift", text: "struct SettingsModelTests {\n    @Test func loads() {}\n}\n" },
];
const weights = { SettingsViewTests: 10, IconTests: 5, AssetNamedTests: 1, ChatTests: 5, SettingsModelTests: 5 };
const map = (entries: [string, string[]][]) => new Map(entries);
const ios = (overrides: Partial<Parameters<typeof selectIos>[0]>) => selectIos({ changedPaths: [], candidatesByPath: new Map(), testFiles, weights, ...overrides });

describe("affected iOS tests", () => {
  test.each([
    ["a changed test file runs", ["clients/apple/OppiTests/Chat/ChatTests.swift"], ["ChatTests"]],
    ["the OppiTests folder named like the app folder runs", ["clients/apple/Oppi/Features/Settings/NewPage.swift"], ["SettingsViewTests"]],
    ["a changed app declaration runs tests naming it", ["clients/apple/Oppi/App/OldSettingsView.swift"], ["OldTests"]],
    ["UI, E2E, perf and QA targets select none", ["clients/apple/OppiUITests/LaunchTests.swift", "clients/apple/OppiE2ETests/ChatE2ETests.swift", "clients/apple/OppiPerfTests/LaunchPerfTests.swift", "clients/apple/QAVerificationSupport/OppiTestLaunch.swift"], []],
    ["an asset runs Icons and tests naming it", ["clients/apple/Oppi/Resources/Assets.xcassets/SettingsView.imageset/Contents.json"], ["IconTests", "AssetNamedTests"]],
  ] as const)("%s", (name, paths, suites) => {
    const testSet = name.includes("declaration")
      ? [...testFiles, { path: "clients/apple/OppiTests/Chat/OldTests.swift", text: "let subject = OldSettingsView()\nstruct OldTests {\n    @Test func legacy() {}\n}\n" }]
      : testFiles;
    const candidates = map([["clients/apple/Oppi/App/OldSettingsView.swift", ["OldSettingsView"]]]);
    const result = ios({ changedPaths: [...paths], candidatesByPath: candidates, testFiles: testSet });
    if (suites.length === 0) expect(result.kind).toBe("none");
    else if (result.kind === "affected") expect(result.suites.sort()).toEqual([...suites].sort());
    else throw new Error(`${name}: expected affected, got ${result.kind}`);
  });

  test.each([
    ["critical path", ["clients/apple/OppiCore/Client/APIClient.swift"], /critical path/],
    ["app source selecting no test", ["clients/apple/Oppi/App/Lonely.swift"], /selects no test/],
    ["non-Swift app input", ["clients/apple/Oppi/Resources/Info.plist"], /non-Swift app input/],
    ["test support", ["clients/apple/OppiTests/Support/TestFactories.swift"], /Support or Fixtures/],
    ["unit runner", ["clients/apple/scripts/unit-shards.ts"], /gate code/],
    ["protocol boundary", ["protocol/server-messages.json"], /protocol boundary/],
    ["unknown path", ["tools/release.ts"], /unknown to the planner/],
  ] as const)("runs full for %s", (_name, paths, reason) => {
    const result = ios({ changedPaths: [...paths], unknownPaths: paths[0] === "tools/release.ts" ? paths : [] });
    expect(result.kind).toBe("full");
    if (result.kind === "full") expect(result.reasons.join(" ")).toMatch(reason);
  });

  test.each([
    ["top-level @Test", "struct ChatTests {\n    @Test func a() {}\n}\n@Test func topLevel() {}\n"],
    ["XCTestCase", "final class OldTests: XCTestCase {\n    func testA() {}\n}\n"],
    ["extension-only suite", "extension OtherType {\n    @Test func added() {}\n}\n"],
  ] as const)("a changed test file with %s runs full", (_name, text) => {
    const result = ios({ changedPaths: ["clients/apple/OppiTests/Chat/ChatTests.swift"], testFiles: [{ path: "clients/apple/OppiTests/Chat/ChatTests.swift", text }] });
    expect(result.kind).toBe("full");
  });

  test("a changed OppiTests helper selects tests naming it, and is full when none does", () => {
    const helpers: IosTestFile[] = [
      { path: "clients/apple/OppiTests/Settings/SettingsFakes.swift", text: "struct SettingsFakes {}\n" },
      { path: "clients/apple/OppiTests/Settings/UsesFakesTests.swift", text: "let fakes = SettingsFakes()\nstruct UsesFakesTests {\n    @Test func a() {}\n}\n" },
    ];
    const selected = ios({
      changedPaths: ["clients/apple/OppiTests/Settings/SettingsFakes.swift"],
      candidatesByPath: map([["clients/apple/OppiTests/Settings/SettingsFakes.swift", ["SettingsFakes"]]]),
      testFiles: [...testFiles, ...helpers],
    });
    expect(selected.kind === "affected" && selected.suites).toEqual(["UsesFakesTests"]);
    const lonely = ios({
      changedPaths: ["clients/apple/OppiTests/Settings/LonelyHelper.swift"],
      candidatesByPath: map([["clients/apple/OppiTests/Settings/LonelyHelper.swift", ["LonelyHelper"]]]),
      testFiles: [...testFiles, { path: "clients/apple/OppiTests/Settings/LonelyHelper.swift", text: "struct LonelyHelper {}\n" }],
    });
    expect(lonely.kind === "full" && lonely.reasons.join(" ")).toMatch(/selects no test/);
  });

  test("a selection heavier than 60% of the suite runs it all, and missing weights count TEST_SECONDS per @Test", () => {
    const heavy = ios({
      changedPaths: ["clients/apple/Oppi/Features/Settings/NewPage.swift"],
      candidatesByPath: map([["clients/apple/Oppi/Features/Settings/NewPage.swift", ["NewPage"]]]),
      weights: { SettingsViewTests: 65, IconTests: 5, ChatTests: 20, SettingsModelTests: 10 },
    });
    expect(heavy.kind === "full" && heavy.reasons.join(" ")).toContain("60%");
    const missing = ios({
      changedPaths: ["clients/apple/OppiTests/Chat/MissingWeightTests.swift"],
      testFiles: [...testFiles, { path: "clients/apple/OppiTests/Chat/MissingWeightTests.swift", text: "struct MissingWeightTests {\n    @Test func a() {}\n    @Test func b() {}\n}\n" }],
    });
    expect(missing.kind === "affected" && [missing.seconds, missing.totalSeconds]).toEqual([0.1, 26.1]);
  });

  test.each([
    ["column-0 declaration", "struct OldSettingsView {}\n", new Set<string>(), ["OldSettingsView"]],
    ["attributed modified declaration", "@MainActor public final class NewView {}\n", new Set<string>(), ["NewView"]],
    ["extension of undeclared type", "extension String {\n    static func trimmed() {\n        let text = 1\n    }\n}\nclass Other {\n    var title = 1\n}\n", new Set<string>(), ["trimmed", "Other"]],
    ["extension of app-declared type", "extension SettingsView {\n    var title: String { \"\" }\n}\n", new Set(["SettingsView"]), ["SettingsView"]],
  ] as const)("declaration candidates: %s", (_name, text, declared, expected) => {
    expect(topLevelDeclarations(text, declared)).toEqual([...expected]);
  });

  test("named suites are added to the affected selection", () => {
    const result = ios({ namedSuites: ["ChatTests"] });
    expect(result.kind === "affected" && result.suites).toEqual(["ChatTests"]);
  });
});

describe("affected server tests", () => {
  const serverTests = [
    { path: "server/tests/plugin-bg.test.ts", text: 'import "../plugins/background-jobs/server.js";\nconst name = "background-jobs";\n' },
    { path: "server/tests/notify-name.test.ts", text: 'const plugin = "oppi-notify";\n' },
    { path: "server/tests/ask-unrelated.test.ts", text: 'const text = "ask";\n' },
    { path: "server/tests/plugin-host-boot.test.ts", text: "beforeAll(bootDurablePlugins);\n" },
    { path: "server/tests/check-home-paths.test.ts", text: 'import "../scripts/check-home-paths.ts";\n' },
    { path: "server/tests/ai-review-script.test.ts", text: 'const file = "ServerMessage.swift";\n' },
    { path: "server/tests/declaration-only.test.ts", text: 'const name = "ServerMessage";\n' },
    { path: "server/tests/extension-ui-contract.test.ts", text: 'const url = "../../docs/extensions/native-ui.md";\n' },
    { path: "server/tests/oppi-docs.test.ts", text: 'import { getOppiDocsPath } from "../src/oppi-docs.js";\n' },
    { path: "server/tests/other.test.ts", text: "export const other = 1;\n" },
  ];

  test.each([
    ["plugin id/package/path and host-boot suites", ["server/plugins/notify/server.ts"], ["tests/notify-name.test.ts", "tests/plugin-host-boot.test.ts"], [], map([["notify", "oppi-notify"]])],
    ["script name", ["server/scripts/check-home-paths.ts"], ["tests/check-home-paths.test.ts"], [], undefined],
    ["Swift basename only, never declarations", ["clients/apple/OppiCore/Models/ServerMessage.swift"], ["tests/ai-review-script.test.ts"], [], undefined],
    ["doc basename", ["docs/extensions/native-ui.md"], ["tests/extension-ui-contract.test.ts"], [], undefined],
    ["docs/oppi also selects oppi-docs", ["docs/oppi/index.md"], ["tests/oppi-docs.test.ts"], [], undefined],
    ["generic basenames select nothing", ["README.md", "docs/index.md", "package.json", "tsconfig.json", "LICENSE", "CHANGELOG.md", "changelog/fixed/x.md"], [], [], undefined],
    ["named files are always added", ["server/src/ansi.ts"], ["tests/named.test.ts"], ["tests/named.test.ts"], undefined],
  ] as const)("%s", (_name, changedPaths, expected, named, packages) => {
    const result = selectServerExtras({ changedPaths: [...changedPaths], serverTests, pluginPackageNames: packages, namedServerFiles: named });
    expect(result.extra).toEqual([...expected].sort());
  });
});

describe("affected harness tests", () => {
  const harnessTests = [
    { path: "scripts/heavy.test.ts", text: 'spawn("scripts/heavy.sh")\n' },
    { path: "clients/apple/scripts/generate-project.test.ts", text: 'const script = "generate-project.sh";\n' },
    { path: "clients/apple/scripts/sim-pool-lifecycle.test.ts", text: "copyFileSync(`sim-pool-lifecycle.fake-${tool}.sh`)\n" },
    { path: "clients/apple/scripts/sim-pool-cli.test.ts", text: 'const cli = join(import.meta.dir, "sim-pool.ts");\n' },
    { path: "clients/apple/scripts/sim-slim.test.ts", text: 'SIM_SLIM_LABELS_FILE: join(scripts, "sim-pool-slim-labels.txt")\n' },
    { path: "clients/apple/scripts/unit-shards.test.ts", text: 'const weights = "unit-shard-seconds.json";\n' },
    { path: "scripts/uses-foo.test.ts", text: 'const script = "foo.ts";\n' },
    { path: "scripts/other.test.ts", text: "export const other = 1;\n" },
  ];

  test.each([
    ["shell script names its tests and runs fixtures", ["scripts/heavy.sh"], { tests: ["scripts/heavy.test.ts"], fixtures: true, tsc: false }],
    ["fake script selects tests naming it without .fake", ["clients/apple/scripts/sim-pool-lifecycle.fake-oppi.sh"], { tests: ["clients/apple/scripts/sim-pool-lifecycle.test.ts"], tsc: true }],
    ["any scripts file selects tests naming its basename", ["scripts/foo.ts"], { tests: ["scripts/uses-foo.test.ts"] }],
    ["non-test sim-pool source selects tests naming sim-pool.sh or sim-pool.ts", ["clients/apple/scripts/sim-pool-ops.ts"], { tests: ["clients/apple/scripts/sim-pool-cli.test.ts"] }],
    ["data file selects only tests naming it", ["clients/apple/scripts/sim-pool-slim-labels.txt"], { tests: ["clients/apple/scripts/sim-slim.test.ts"], fixtures: false, tsc: true }],
    ["shard weights data selects its test", ["clients/apple/scripts/unit-shard-seconds.json"], { tests: ["clients/apple/scripts/unit-shards.test.ts"], fixtures: false, tsc: true }],
    ["script no test names selects none", ["scripts/gate-report.ts"], { tests: [], fixtures: false, tsc: false }],
    ["hook change runs fixtures", [".githooks/pre-push"], { tests: [], fixtures: true }],
    ["affected-tests change runs no fixtures", ["scripts/affected-tests.ts"], { fixtures: false }],
    ["guard baseline runs its guard", ["scripts/uikit-structure-baseline.json"], { guards: ["scripts/uikit-structure-guard.ts"] }],
  ] as const)("%s", (_name, changedPaths, expected) => {
    expect(selectHarness({ changedPaths: [...changedPaths], harnessTests })).toMatchObject(expected);
  });
});

describe("vitest list parsing", () => {
  const root = "/repo/server";
  test.each([
    ["string rows", '["/repo/server/tests/a.test.ts"]', ["tests/a.test.ts"]],
    ["object rows", '[{"file":"/repo/server/tests/b.test.ts"}]', ["tests/b.test.ts"]],
    ["invalid JSON", "not json", /not JSON/],
    ["not an array", "{}", /not an array/],
    ["row without file", '[{"file":""}]', /no file/],
  ] as const)("%s", (_name, text, expected) => {
    if (typeof expected === "string" || Array.isArray(expected)) {
      expect(parseVitestList(root, text)).toEqual([...(expected as readonly string[])]);
    } else {
      expect(() => parseVitestList(root, text)).toThrow(expected as RegExp);
    }
  });
});
