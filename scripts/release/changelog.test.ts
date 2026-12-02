import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  assembleSections,
  checkChangelog,
  cutChangelog,
  headingSlugs,
  MAX_BULLET_VISIBLE_CHARS,
  newestReleasedSection,
  readFragments,
  visibleBulletLength,
} from "./changelog";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function fragmentsDir(files: Record<string, string>): string {
  const dir = mkdtempSync(join(tmpdir(), "changelog-fragments-"));
  dirs.push(dir);
  writeFileSync(join(dir, "README.md"), "# Changelog fragments\n");
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(join(dir, path, ".."), { recursive: true });
    writeFileSync(join(dir, path), text);
  }
  return dir;
}

describe("changelog fragments", () => {
  test("assemble in section order, then file-name order, skipping empty sections", () => {
    const dir = fragmentsDir({
      "migration-notes/server.md": "- **Compatibility:** Needs `oppi-server@0.56.0`.\n",
      "fixed/b-second.md": "- **Server:** Second fix.\n",
      "added/panes.md": "- **Client:** Panes.\n- **Server:** Layouts.\n\n",
      "fixed/a-first.md": "\n- **Client:** First fix.\n",
    });

    expect(assembleSections(readFragments(dir))).toBe(
      [
        "### Added",
        "",
        "- **Client:** Panes.",
        "- **Server:** Layouts.",
        "",
        "### Fixed",
        "",
        "- **Client:** First fix.",
        "- **Server:** Second fix.",
        "",
        "### Migration notes",
        "",
        "- **Compatibility:** Needs `oppi-server@0.56.0`.",
        "",
      ].join("\n"),
    );
  });

  test("reject a folder that names no section and a fragment that is not a bullet", () => {
    expect(() => readFragments(fragmentsDir({ "bugfixes/x.md": "- **Client:** X.\n" }))).toThrow(
      "not a changelog section folder",
    );
    expect(() => readFragments(fragmentsDir({ "fixed/x.md": "Fixed X.\n" }))).toThrow("must hold Markdown bullets");
  });

  test("cut puts the release below [Unreleased] and above the previous release", () => {
    const changelog = [
      "# Changelog",
      "",
      "## [Unreleased]",
      "<!-- fragments -->",
      "",
      "## [0.55.0] - 2026-11-14",
      "",
      "### Fixed",
      "",
      "- Old.",
      "",
    ].join("\n");

    const cut = cutChangelog(changelog, "0.56.0", "2026-11-20", "### Added\n\n- New.\n");

    expect(cut).toBe(
      [
        "# Changelog",
        "",
        "## [Unreleased]",
        "<!-- fragments -->",
        "",
        "## [0.56.0] - 2026-11-20",
        "",
        "### Added",
        "",
        "- New.",
        "",
        "## [0.55.0] - 2026-11-14",
        "",
        "### Fixed",
        "",
        "- Old.",
        "",
      ].join("\n"),
    );
    expect(() => cutChangelog(cut, "0.56.0", "2026-11-20", "### Added\n\n- New.\n")).toThrow("already has a [0.56.0]");
    expect(() => cutChangelog(changelog, "0.56.0", "2026-11-20", "")).toThrow("no changelog fragments");
  });
});

function repo(files: Record<string, string>): string {
  const dir = mkdtempSync(join(tmpdir(), "changelog-check-"));
  dirs.push(dir);
  mkdirSync(join(dir, "changelog"), { recursive: true });
  writeFileSync(join(dir, "changelog", "README.md"), "# Changelog fragments\n");
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(join(dir, path, ".."), { recursive: true });
    writeFileSync(join(dir, path), text);
  }
  return dir;
}

const CHANGELOG_HEAD = "# Changelog\n\n## [Unreleased]\n\n";

describe("changelog check", () => {
  test("counts link labels but not link targets, inline code or emphasis markers toward the 320 cap", () => {
    const words = "word ".repeat(50).trim(); // 249 characters
    const bullet = `- **Client:** ${words} [doc](docs/some/very/long/path/${"x".repeat(200)}.md) \`${"code".repeat(40)}\``;
    expect(bullet.length).toBeGreaterThan(MAX_BULLET_VISIBLE_CHARS);
    // "Client: " (8) + words (249) + " doc" (4); the trailing space before the dropped code is trimmed.
    expect(visibleBulletLength(bullet)).toBe(261);
    expect(visibleBulletLength(`- ${"a".repeat(321)}`)).toBe(321);
    expect(visibleBulletLength("- *one* __two__ _three_ snake_case_name 2*3*4")).toBe("one two three snake_case_name 2*3*4".length);
  });

  test("a bold scope does not count toward the cap", () => {
    // "Client: " is 8 visible characters, so these bodies are 320 and 321 visible characters.
    const root = repo({
      "CHANGELOG.md": CHANGELOG_HEAD,
      "changelog/added/ok.md": `- **Client:** ${"b".repeat(312)}\n`,
      "changelog/added/long.md": `- **Client:** ${"a".repeat(313)}\n`,
    });
    const failures = checkChangelog(root);
    expect(failures).toHaveLength(1);
    expect(failures[0]).toContain("changelog/added/long.md:1: bullet is 321 visible characters");
  });

  test("an empty fragments folder and a clean newest release pass", () => {
    const root = repo({ "CHANGELOG.md": `${CHANGELOG_HEAD}## [1.0.0] - 2026-01-01\n\n- **Client:** Fine.\n` });
    expect(checkChangelog(root)).toEqual([]);
  });

  test("fails a fragment bullet over 320 visible characters and passes one at the limit", () => {
    const root = repo({
      "CHANGELOG.md": CHANGELOG_HEAD,
      "changelog/added/long.md": `- ${"a".repeat(321)}\n`,
      "changelog/added/ok.md": `- ${"b".repeat(320)}\n`,
    });
    const failures = checkChangelog(root);
    expect(failures).toHaveLength(1);
    expect(failures[0]).toContain("changelog/added/long.md:1: bullet is 321 visible characters");
  });

  test("ignores links inside inline code and skips URI schemes", () => {
    const root = repo({
      "CHANGELOG.md": CHANGELOG_HEAD,
      "changelog/added/stream.md":
        "- **Client:** Embed with `![Simulator](stream:sim)` or `[x](missing.md)`; see [site](https://example.com), [mail](mailto:a@b.c) and [live](oppi://session/1).\n",
    });
    expect(checkChangelog(root)).toEqual([]);
  });

  test("checks relative files and GitHub heading anchors from the repo root", () => {
    const root = repo({
      "CHANGELOG.md": CHANGELOG_HEAD,
      "docs/page.md": [
        "# Page",
        "## Setup",
        "## Setup",
        "### Composer pills: Subagents, Jobs, and Live",
        "## Stream a tool's work live",
        "```markdown",
        "## Hidden heading",
        "```",
      ].join("\n"),
      "changelog/fixed/links.md": [
        "- **Client:** [a](docs/page.md#setup) [b](docs/page.md#setup-1) [c](docs/page.md#composer-pills-subagents-jobs-and-live) [d](docs/page.md#stream-a-tools-work-live) [e](docs/page.md).",
        "- **Server:** [f](docs/missing.md) [g](docs/page.md#nope) [h](docs/page.md#hidden-heading).",
      ].join("\n"),
    });
    const failures = checkChangelog(root);
    expect(failures).toHaveLength(3);
    expect(failures[0]).toContain('changelog/fixed/links.md:2: broken link "docs/missing.md"');
    expect(failures[1]).toContain('broken anchor "docs/page.md#nope"');
    expect(failures[2]).toContain('broken anchor "docs/page.md#hidden-heading"');
  });

  test("checks links in the newest release only, and never its bullet length", () => {
    const root = repo({
      "CHANGELOG.md": [
        CHANGELOG_HEAD,
        "## [2.0.0] - 2026-02-01",
        "",
        `- **Client:** ${"long ".repeat(80)}[gone](docs/gone.md#x)`,
        "",
        "```markdown",
        "- [example](docs/example.md)",
        "```",
        "",
        "## [1.0.0] - 2026-01-01",
        "",
        "- **Client:** [old](docs/old.md)",
        "",
      ].join("\n"),
    });
    const failures = checkChangelog(root);
    expect(failures).toHaveLength(1);
    expect(failures[0]).toMatch(/^CHANGELOG\.md:8: broken link "docs\/gone\.md#x"/);
  });

  test("finds the newest release and numbers duplicate headings", () => {
    expect(newestReleasedSection(`${CHANGELOG_HEAD}## [1.2.0] - x\n\nA\n\n## [1.1.0] - y\n`)).toEqual({
      version: "1.2.0",
      startLine: 5,
      text: "## [1.2.0] - x\n\nA\n",
    });
    expect(newestReleasedSection(CHANGELOG_HEAD)).toBeNull();
    expect([...headingSlugs("# A\n## A\n## A\n")]).toEqual(["a", "a-1", "a-2"]);
  });
});
