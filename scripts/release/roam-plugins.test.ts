import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { installText, npmTag, packageProblems, pluginFolder, ROAM_PLUGINS, versionProblems, versionsOf } from "./roam-plugins";
import { withVersion } from "./set-version";

const ROOT = join(import.meta.dir, "../..");
const read = (path: string) => readFileSync(join(ROOT, path), "utf8");
/** The repository as it is before a release, when each plugin has something new written down. */
const beforeRelease = (path: string) =>
  path.endsWith("/CHANGELOG.md") ? "# Changelog\n\n## [Unreleased]\n\n- New.\n" : path === "docs/pi-roam.md" ? undefined : read(path);

const good = () =>
  new Map([
    ["package.json", '{ "name": "oppi-x", "version": "1.2.3" }'],
    ["plugin.json", '{ "version": "1.2.3" }'],
    ["CHANGELOG.md", "# Changelog\n\n## [1.2.3]\n\n- New.\n\n## [1.2.2]\n"],
    ["README.md", "# X\n"],
    ["LICENSE", "MIT"],
    ["THIRD_PARTY_NOTICES.md", "## `@acme/delta`\n"],
    ["core/oppi.js", "// ../../server/node_modules/@acme/delta/dist/index.js\nexport {};\n"],
  ]);
const tracked = new Set([...good().keys()].filter((file) => file !== "core/oppi.js"));
const problems = (change: Record<string, string>, without: string[] = []) => {
  const files = good();
  for (const [file, text] of Object.entries(change)) files.set(file, text);
  for (const file of without) files.delete(file);
  return packageProblems({ files, tracked, folders: ["/private/var/build-7"] });
};

describe("what a plugin's package may hold", () => {
  test("accepts a complete one", () => expect(problems({})).toEqual([]));

  test.each([
    ["a home path in built code", { "core/oppi.js": "// /Users/somebody/oppi/a.ts" }, "core/oppi.js has a full home path: /Users/somebody"],
    ["a Linux home path", { "README.md": "cd /home/somebody/oppi" }, "README.md has a full home path: /home/somebody"],
    ["the build folder", { "core/oppi.js": "// /private/var/build-7/a.ts" }, "core/oppi.js names a folder of this computer"],
    ["a file that isn't in the commit", { "notes.ts": "" }, "notes.ts is not in the commit"],
    ["built code outside core", { "phone/oppi.js": "" }, "phone/oppi.js is not in the commit"],
    ["devDependencies", { "package.json": '{ "version": "1.2.3", "devDependencies": {} }' }, "package.json has devDependencies"],
    ["another version in plugin.json", { "plugin.json": '{ "version": "1.2.2" }' }, "plugin.json says 1.2.2, package.json 1.2.3"],
    ["a changelog that is behind", { "CHANGELOG.md": "## [Unreleased]\n\n## [1.2.3]\n" }, "CHANGELOG.md says Unreleased, package.json 1.2.3"],
    ["bundled code without its notice", { "core/oppi.js": "// node_modules/left-pad/index.js" }, "core/oppi.js has code of left-pad, which THIRD_PARTY_NOTICES.md doesn't name"],
    ["an import that leads nowhere", { "core/oppi.js": 'export * from "../pairing/web.ts";' }, "core/oppi.js imports ../pairing/web.ts, which is not in the package"],
    ["such code inside a string", { "core/child.js": 'export const child = "// node_modules/@acme/other/a.js\\n";' }, "core/child.js has code of @acme/other, which THIRD_PARTY_NOTICES.md doesn't name"],
  ])("refuses %s", (_, change, problem) => expect(problems(change as unknown as Record<string, string>)).toEqual([problem]));

  test("refuses a missing licence", () => expect(problems({}, ["LICENSE"])).toEqual(["LICENSE is missing"]));
});

test("only what the oldest supported Pi Roam can install becomes npm's latest", () => {
  const tag = (range: string) => npmTag({ peerDependencies: { "@earendil-works/pi-roam": range } });
  expect(["^1.10.0", ">=1.9.0", "^1.10.1", "^1.11.0", "^2.0.0"].map(tag)).toEqual(["latest", "latest", "next", "next", "next"]);
  expect(() => npmTag({})).toThrow("which Pi Roam");
});

test("one version goes into every package of a release, and nothing else changes", () => {
  const changed = withVersion("9.8.7", beforeRelease);
  const after = (path: string) => changed.get(path) ?? beforeRelease(path)!;
  for (const name of ROAM_PLUGINS) {
    const versions = versionsOf((file) => (existsSync(join(ROOT, pluginFolder(name), file)) ? after(`${pluginFolder(name)}/${file}`) : undefined));
    expect(versionProblems(versions)).toEqual([]);
    expect(versions["package.json"]).toBe("9.8.7");
  }
  const { components } = JSON.parse(after("release/intent.json"));
  expect([components.server, components.mirror, components.plugins]).toEqual(Array(3).fill({ release: true, version: "9.8.7" }));
  expect(components.ios).toEqual(JSON.parse(read("release/intent.json")).components.ios);
  for (const [path, text] of changed) {
    const [before, now] = [beforeRelease(path)!.split("\n"), text.split("\n")];
    expect(now.length).toBe(before.length);
    const lines = now.filter((line, index) => line !== before[index]);
    for (const line of lines) expect(line).toMatch(/9\.8\.7|"release": true/);
  }
});

test("the page with the download commands follows the version, and must have them", () => {
  const page = (version: string) => installText(version, ROAM_PLUGINS.map((name) => ({ name, title: name })));
  const docs = (text: string) => withVersion("9.8.7", (path) => (path === "docs/pi-roam.md" ? text : beforeRelease(path))).get("docs/pi-roam.md");
  const commands = (text: string) => text.split("\n").filter((line) => line.includes(".tgz"));
  expect(commands(docs(page("0.61.0"))!)).toEqual(commands(page("9.8.7")));
  expect(() => docs(page("0.61.0").replaceAll("oppi-schedule-0.61.0", "oppi-schedule"))).toThrow("no download link for oppi-schedule");
});

test("a README's own download command follows the version too", () => {
  const readme = `${pluginFolder("oppi-agents")}/README.md`;
  const text = "curl -fsSL https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-agents-0.61.0.tgz | tar -xzf -\n";
  expect(withVersion("9.8.7", (path) => (path === readme ? text : beforeRelease(path))).get(readme)).toBe(text.replaceAll("0.61.0", "9.8.7"));
});

test("a plugin with nothing new written down stops the release", () => {
  const changelog = `${pluginFolder("oppi-schedule")}/CHANGELOG.md`;
  expect(() => withVersion("9.8.7", (path) => (path === changelog ? "# Changelog\n\n## [9.8.6]\n" : beforeRelease(path)))).toThrow("write what is new in 9.8.7");
  expect(() => withVersion("9.8.7", (path) => (path === changelog ? "## [Unreleased]\n\n## [9.8.6]\n\n- Old.\n" : beforeRelease(path)))).toThrow("write what is new in 9.8.7");
});
