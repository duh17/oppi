import { describe, expect, test } from "bun:test";
import { selectHarness, selectIos, selectServer, topLevelDeclarations, type IosTestFile } from "./affected-tests";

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
    ["critical path", "clients/apple/OppiCore/Client/APIClient.swift", /critical path/],
    ["app source selecting no test", "clients/apple/Oppi/App/Lonely.swift", /selects no test/],
    ["non-Swift app input", "clients/apple/Oppi/Resources/Info.plist", /non-Swift app input/],
    ["test support", "clients/apple/OppiTests/Support/TestFactories.swift", /Support or Fixtures/],
    ["unit runner", "clients/apple/scripts/unit-shards.ts", /gate code/],
    ["protocol boundary", "protocol/server-messages.json", /protocol boundary/],
    ["unknown path", "tools/release.ts", /unknown to the planner/],
  ] as const)("%s runs the suites that name it and leaves the rest to the full run, saying so", (_name, path, reason) => {
    const unknownPaths = path === "tools/release.ts" ? [path] : [];
    const lonely = ios({ changedPaths: [path], unknownPaths });
    expect(lonely.kind).toBe("none");
    expect(lonely.notes.join("\n")).toMatch(reason);
    const naming = { path: "clients/apple/OppiTests/Net/NamingTests.swift", text: `// ${path.split("/").at(-1)}\nstruct NamingTests {\n    @Test func a() {}\n}\n` };
    const named = ios({ changedPaths: [path], unknownPaths, testFiles: [...testFiles, naming], candidatesByPath: path.endsWith(".swift") ? map([[path, [path.split("/").at(-1)!]]]) : new Map() });
    expect(named.kind === "affected" && named.suites).toEqual(["NamingTests"]);
  });

  test.each([
    ["top-level @Test", "struct ChatTests {\n    @Test func a() {}\n}\n@Test func topLevel() {}\n", ["ChatTests"]],
    ["XCTestCase", "final class OldTests: XCTestCase {\n    func testA() {}\n}\n", undefined],
    ["extension-only suite", "extension OtherType {\n    @Test func added() {}\n}\n", undefined],
  ] as const)("a changed test file with %s says what the scanner cannot select", (_name, text, suites) => {
    const result = ios({ changedPaths: ["clients/apple/OppiTests/Chat/ChatTests.swift"], testFiles: [{ path: "clients/apple/OppiTests/Chat/ChatTests.swift", text }] });
    expect(result.kind === "affected" ? result.suites : undefined).toEqual(suites as string[] | undefined);
    expect(result.notes.join("\n")).toMatch(/the scanner does not count/);
  });

  test("a changed OppiTests helper selects tests naming it, and says when none does", () => {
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
    expect(lonely.kind === "none" && lonely.notes.join("\n")).toMatch(/selects no test/);
  });

  test("over the budget: named suites run whatever they cost, then changed tests, then the suites most changed paths point to; the rest is listed", () => {
    const file = (name: string, text = "") => ({ path: `clients/apple/OppiTests/X/${name}.swift`, text: `${text}\nstruct ${name} {\n    @Test func a() {}\n}\n` });
    const paths = ["clients/apple/Oppi/App/One.swift", "clients/apple/Oppi/App/Two.swift", "clients/apple/OppiTests/X/ChangedTests.swift"];
    const result = ios({
      changedPaths: paths,
      candidatesByPath: map([[paths[0]!, ["One"]], [paths[1]!, ["Two"]]]),
      testFiles: [file("NamedTests"), file("ChangedTests"), file("BothTests", "// One Two"), file("OneTests", "// One"), file("BigTests", "// One")],
      weights: { NamedTests: 500, ChangedTests: 30, BothTests: 40, OneTests: 20, BigTests: 90 },
      namedSuites: ["NamedTests"],
      budget: 600,
    });
    expect(result.kind === "affected" && [result.suites, result.seconds]).toEqual([["NamedTests", "ChangedTests", "BothTests", "OneTests"], 590]);
    expect(result.notes.join("\n")).toContain("left to the full run, over the budget: 1 suite, ~90 s: BigTests");
  });

  test("over the budget, suites of a critical path and of the protocol come before cheaper ones that more files point to", () => {
    const file = (name: string, text = "") => ({ path: `clients/apple/OppiTests/X/${name}.swift`, text: `${text}\nstruct ${name} {\n    @Test func a() {}\n}\n` });
    const paths = ["clients/apple/Oppi/App/One.swift", "clients/apple/Oppi/App/Two.swift", "clients/apple/OppiCore/Stores/Vault.swift", "protocol/frames.json", "clients/apple/OppiTests/X/ChangedTests.swift"];
    const select = (budget: number) => ios({
      changedPaths: paths,
      candidatesByPath: map([[paths[0]!, ["One"]], [paths[1]!, ["Two"]], [paths[2]!, ["Vault"]]]),
      testFiles: [file("PopularTests", "// One Two"), file("CheapTests", "// One"), file("VaultTests", "// Vault"), file("FramesTests", "// frames.json"), file("ChangedTests")],
      weights: { PopularTests: 10, CheapTests: 1, VaultTests: 60, FramesTests: 50, ChangedTests: 30 },
      budget,
    });
    const suites = (budget: number) => { const result = select(budget); return result.kind === "affected" && result.suites; };
    expect(suites(140)).toEqual(["ChangedTests", "FramesTests", "VaultTests"]);
    expect(suites(95)).toEqual(["ChangedTests", "FramesTests", "PopularTests", "CheapTests"]);
    expect(select(140).notes.join("\n")).toContain("left to the full run, over the budget: 2 suites, ~11 s: CheapTests, PopularTests");
  });

  test("missing weights count TEST_SECONDS per @Test", () => {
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
  const serverFiles = [
    { path: "server/src/ansi.ts", text: "export const ansi = 1;\n" },
    { path: "server/src/table.ts", text: 'import { ansi } from "./ansi.js";\n' },
    { path: "server/src/screen.ts", text: 'import type { Ansi } from "./ansi.js";\nimport { table } from "./table.js";\n' },
    { path: "server/src/scan-worker.ts", text: "postMessage(1);\n" },
    { path: "server/src/pairing-code.ts", text: "export const code = 1;\n" },
    { path: "server/src/routes.ts", text: 'import { code } from "./pairing-code.js";\n' },
    { path: "server/src/server.ts", text: 'import "./routes.js";\n' },
    { path: "server/src/oppi-v1.ts", text: "export const v1 = 1;\n" },
    { path: "server/tests/ansi.test.ts", text: 'import { ansi } from "../src/ansi.ts";\n' },
    { path: "server/tests/table.test.ts", text: 'import { table } from "../src/table.js";\n' },
    { path: "server/tests/screen.test.ts", text: 'import { screen } from "../src/screen.js";\n' },
    { path: "server/tests/types-only.test.ts", text: 'import type { Ansi } from "../src/ansi.js";\n' },
    { path: "server/tests/scan.test.ts", text: 'new Worker(new URL("../src/scan-worker.ts", import.meta.url));\n' },
    { path: "server/tests/server.test.ts", text: 'import "../src/server.js";\n' },
    { path: "server/tests/helper.ts", text: 'readFileSync(new URL("../../protocol/links.json", import.meta.url));\n' },
    { path: "server/tests/links.test.ts", text: 'import { links } from "./helper.js";\n' },
    { path: "server/tests/settings.test.ts", text: 'join(root, "protocol", "settings.json");\n' },
    { path: "server/tests/mirror.test.ts", text: 'import "../../pi-extensions/oppi-mirror/extensions/oppi-mirror.ts";\n' },
    { path: "server/plugins/ask/ask.test.ts", text: 'import { v1 } from "oppi/v1";\n' },
    { path: "server/plugins/subagents/own.test.ts", text: 'import { v1 } from "oppi/v1";\n' },
    { path: "server/e2e/pair.test.ts", text: 'import { code } from "../src/pairing-code.js";\n' },
    { path: "server/tests/plugin-bg.test.ts", text: 'const name = "background-jobs";\n' },
    { path: "server/tests/notify-name.test.ts", text: 'const plugin = "oppi-notify";\n' },
    { path: "server/tests/plugin-host-boot.test.ts", text: "beforeAll(bootDurablePlugins);\n" },
    { path: "server/tests/check-home-paths.test.ts", text: 'join(scripts, "check-home-paths.ts");\n' },
    { path: "server/tests/ai-review-script.test.ts", text: 'const files = ["ServerMessage.swift", "server.ts"];\n' },
    { path: "server/tests/formats.test.ts", text: "// FormatTable.generated.swift\n" },
    { path: "server/tests/extension-ui-contract.test.ts", text: 'const url = "../../docs/extensions/native-ui.md";\n' },
    { path: "server/tests/oppi-docs.test.ts", text: 'import { getOppiDocsPath } from "../src/oppi-docs.js";\n' },
  ];

  test.each([
    ["a changed test runs, a deleted one doesn't", ["server/tests/ansi.test.ts", "server/tests/gone.test.ts"], ["tests/ansi.test.ts"]],
    ["the tests that load a changed file, and those that load what loads it; no further, and no types", ["server/src/ansi.ts"], ["tests/ansi.test.ts", "tests/table.test.ts"]],
    ["a pairing file runs every test that reaches it, but no E2E test", ["server/src/pairing-code.ts"], ["tests/server.test.ts"]],
    ["a worker started by its path", ["server/src/scan-worker.ts"], ["tests/scan.test.ts"]],
    ["the plugin API by its name; plugins with bun tests run those themselves", ["server/src/oppi-v1.ts"], ["plugins/ask/ask.test.ts"]],
    ["a protocol file through a test helper", ["protocol/links.json"], ["tests/links.test.ts"]],
    ["a protocol file by its name", ["protocol/settings.json"], ["tests/settings.test.ts"]],
    ["the mirror extension", ["pi-extensions/oppi-mirror/extensions/oppi-mirror.ts"], ["tests/mirror.test.ts"]],
    ["another extension's file named like one of the server's selects nothing", ["pi-extensions/oppi-roam/server.ts"], []],
    ["an app file selects nothing, but the table the server's test checks", ["clients/apple/OppiCore/Models/ServerMessage.swift", "clients/apple/OppiCore/Models/FormatTable.generated.swift"], ["tests/formats.test.ts"]],
    ["a script by its name", ["server/scripts/check-home-paths.ts"], ["tests/check-home-paths.test.ts"]],
    ["a doc by its name", ["docs/extensions/native-ui.md"], ["tests/extension-ui-contract.test.ts"]],
    ["docs/oppi also selects oppi-docs", ["docs/oppi/index.md"], ["tests/oppi-docs.test.ts"]],
    ["generic names select nothing", ["README.md", "docs/index.md", "protocol/README.md", "CHANGELOG.md", "changelog/fixed/x.md"], []],
  ] as const)("%s", (_name, changedPaths, expected) => {
    expect(selectServer({ changedPaths: [...changedPaths], serverFiles }).extra).toEqual([...expected]);
  });

  test("a plugin selects tests with its id, package or path, and the host-boot suites", () => {
    const result = selectServer({ changedPaths: ["server/plugins/notify/server.ts"], serverFiles, pluginPackageNames: new Map([["notify", "oppi-notify"]]) });
    expect(result.extra).toEqual(["tests/notify-name.test.ts", "tests/plugin-host-boot.test.ts"]);
  });

  test("named tests are always added, and a change no test is near is said", () => {
    const result = selectServer({ changedPaths: ["server/package-lock.json"], serverFiles, namedServerFiles: ["tests/named.test.ts"] });
    expect(result.extra).toEqual(["tests/named.test.ts"]);
    expect(result.notes).toContain("no test near, left to the nightly suite: server/package-lock.json");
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
