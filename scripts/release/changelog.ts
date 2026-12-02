#!/usr/bin/env bun
// Assembles the changelog fragments in changelog/<section>/*.md into CHANGELOG.md.
// Each change adds its own fragment file, so two branches with entries never edit the
// same file; the release cut moves every fragment under a new version heading and
// deletes the fragments in that commit. The format is in changelog/README.md.
// `check` holds fragment bullets to MAX_BULLET_VISIBLE_CHARS and resolves relative links and
// anchors in the fragments and the newest release; the pre-push hook runs it.
import { existsSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// Folder name → heading, in the order the sections appear under a release.
export const SECTIONS: ReadonlyArray<readonly [folder: string, heading: string]> = [
  ["added", "Added"],
  ["changed", "Changed"],
  ["fixed", "Fixed"],
  ["removed", "Removed"],
  ["migration-notes", "Migration notes"],
];

export const MAX_BULLET_VISIBLE_CHARS = 320;

export type Fragment = { section: string; path: string; text: string };

const UNRELEASED_HEADING = "## [Unreleased]";
const SCHEME_RE = /^[a-zA-Z][a-zA-Z0-9+.-]*:/;
const LINK_RE = /!?\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g;

/** Removes Markdown inline code spans (`...` and multi-backtick spans) from a line. */
export function stripInlineCode(text: string): string {
  let out = "";
  let i = 0;
  while (i < text.length) {
    if (text[i] !== "`") {
      out += text[i];
      i += 1;
      continue;
    }
    let ticks = 0;
    while (i + ticks < text.length && text[i + ticks] === "`") ticks += 1;
    let j = i + ticks;
    let closed = -1;
    while (j < text.length) {
      if (text[j] !== "`") {
        j += 1;
        continue;
      }
      let run = 0;
      while (j + run < text.length && text[j + run] === "`") run += 1;
      if (run === ticks) {
        closed = j + run;
        break;
      }
      j += run;
    }
    if (closed >= 0) {
      i = closed;
    } else {
      out += text.slice(i, i + ticks);
      i += ticks;
    }
  }
  return out;
}

/**
 * Drops `**`, `__`, `*` and `_` emphasis delimiters, keeping the text between them. Single `_` only
 * delimits at word boundaries, so `snake_case` keeps its underscores.
 */
function stripEmphasis(text: string): string {
  return text
    .replace(/(\*\*|__)(?=\S)(.+?)(?<=\S)\1/g, "$2")
    .replace(/(^|[^\w*])\*(?=\S)([^*]+?)(?<=\S)\*(?![\w*])/g, "$1$2")
    .replace(/(^|[^\w_])_(?=\S)([^_]+?)(?<=\S)_(?![\w_])/g, "$1$2");
}

/**
 * Visible character length of a bullet after dropping inline code and emphasis markers and replacing
 * links with labels. Links go first so underscores in link targets never pair up as emphasis.
 */
export function visibleBulletLength(bullet: string): number {
  const withoutPrefix = bullet.replace(/^\s*-\s+/, "");
  const withoutCode = stripInlineCode(withoutPrefix);
  const withoutUrls = withoutCode.replace(LINK_RE, "$1");
  return stripEmphasis(withoutUrls).replace(/\s+/g, " ").trim().length;
}

function githubSlug(heading: string): string {
  const plain = heading
    .replace(LINK_RE, "$1")
    .replace(/`([^`]*)`/g, "$1")
    .replace(/[*~]/g, "")
    .replace(/(^|\s)_([^_]+)_(?=\s|$)/g, "$1$2")
    .trim()
    .toLowerCase();
  return plain
    .replace(/[^\p{L}\p{N} _-]/gu, "")
    .replace(/ /g, "-");
}

/** GitHub-style heading anchors in `markdown`, ignoring fenced code blocks and numbering duplicates. */
export function headingSlugs(markdown: string): Set<string> {
  const slugs = new Set<string>();
  const counts = new Map<string, number>();
  let fence: string | null = null;
  for (const raw of markdown.split(/\r?\n/)) {
    const trimmed = raw.trim();
    const fenceMark = /^(`{3,}|~{3,})/.exec(trimmed)?.[1];
    if (fence) {
      if (fenceMark && fenceMark[0] === fence[0] && fenceMark.length >= fence.length) fence = null;
      continue;
    }
    if (fenceMark) {
      fence = fenceMark;
      continue;
    }
    const match = /^#{1,6}\s+(.+?)\s*$/.exec(raw);
    if (!match) continue;
    const base = githubSlug(match[1].replace(/\s+#+\s*$/, ""));
    if (!base) continue;
    let candidate = base;
    let count = counts.get(base) ?? 0;
    while (slugs.has(candidate)) {
      count += 1;
      candidate = `${base}-${count}`;
    }
    counts.set(base, count);
    slugs.add(candidate);
  }
  return slugs;
}

/** Relative Markdown links in `markdown`, skipping fenced code blocks, inline code, and URI schemes. */
export function extractRelativeLinks(
  markdown: string,
  startLine = 1,
): Array<{ line: number; target: string }> {
  const links: Array<{ line: number; target: string }> = [];
  let fence: string | null = null;
  for (const [index, raw] of markdown.split(/\r?\n/).entries()) {
    const trimmed = raw.trim();
    const fenceMark = /^(`{3,}|~{3,})/.exec(trimmed)?.[1];
    if (fence) {
      if (fenceMark && fenceMark[0] === fence[0] && fenceMark.length >= fence.length) fence = null;
      continue;
    }
    if (fenceMark) {
      fence = fenceMark;
      continue;
    }
    const cleaned = stripInlineCode(raw);
    for (const match of cleaned.matchAll(LINK_RE)) {
      let target = match[2];
      if (target.startsWith("<") && target.endsWith(">")) target = target.slice(1, -1);
      if (!target || SCHEME_RE.test(target) || target.startsWith("//")) continue;
      links.push({ line: startLine + index, target });
    }
  }
  return links;
}

/** The newest released `## [version]` section in `CHANGELOG.md`, or null if none exists yet. */
export function newestReleasedSection(
  changelog: string,
): { version: string; startLine: number; text: string } | null {
  const lines = changelog.split(/\r?\n/);
  let fence: string | null = null;
  let start = -1;
  let version = "";
  let end = lines.length;
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i].trim();
    const fenceMark = /^(`{3,}|~{3,})/.exec(trimmed)?.[1];
    if (fence) {
      if (fenceMark && fenceMark[0] === fence[0] && fenceMark.length >= fence.length) fence = null;
      continue;
    }
    if (fenceMark) {
      fence = fenceMark;
      continue;
    }
    const match = /^## \[([^\]]+)\]/.exec(lines[i]);
    if (!match) continue;
    if (match[1].toLowerCase() === "unreleased") continue;
    if (start < 0) {
      start = i;
      version = match[1];
    } else {
      end = i;
      break;
    }
  }
  if (start < 0) return null;
  return { version, startLine: start + 1, text: lines.slice(start, end).join("\n") };
}

function parseBullets(raw: string): Array<{ line: number; text: string }> {
  const bullets: Array<{ line: number; text: string }> = [];
  let current: { line: number; parts: string[] } | null = null;
  for (const [index, line] of raw.split(/\r?\n/).entries()) {
    const trimmed = line.trim();
    if (trimmed === "") {
      if (current) {
        bullets.push({ line: current.line, text: current.parts.join(" ") });
        current = null;
      }
      continue;
    }
    if (line.startsWith("- ")) {
      if (current) bullets.push({ line: current.line, text: current.parts.join(" ") });
      current = { line: index + 1, parts: [trimmed] };
    } else if (current) {
      current.parts.push(trimmed);
    }
  }
  if (current) bullets.push({ line: current.line, text: current.parts.join(" ") });
  return bullets;
}

function safeDecode(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

/** Checks fragment bullet lengths and relative links/anchors in fragments and the newest release. */
export function checkChangelog(root: string): string[] {
  const failures: string[] = [];
  const slugCache = new Map<string, Set<string>>();
  const changelogPath = join(root, "CHANGELOG.md");

  const slugsFor = (filePath: string): Set<string> => {
    let slugs = slugCache.get(filePath);
    if (!slugs) {
      slugs = headingSlugs(readFileSync(filePath, "utf8"));
      slugCache.set(filePath, slugs);
    }
    return slugs;
  };

  const checkLinks = (sourceLabel: string, links: Array<{ line: number; target: string }>): void => {
    for (const { line, target } of links) {
      const hashIndex = target.indexOf("#");
      const rawPath = (hashIndex >= 0 ? target.slice(0, hashIndex) : target).split("?")[0];
      const rawAnchor = hashIndex >= 0 ? target.slice(hashIndex + 1) : "";
      const decodedPath = safeDecode(rawPath);
      const decodedAnchor = safeDecode(rawAnchor);
      const targetPath = decodedPath ? resolve(root, decodedPath) : changelogPath;

      if (!existsSync(targetPath)) {
        failures.push(`${sourceLabel}:${line}: broken link "${target}" (file not found)`);
        continue;
      }
      if (!decodedAnchor) continue;
      if (statSync(targetPath).isDirectory()) {
        failures.push(`${sourceLabel}:${line}: broken anchor "${target}" (target is a directory)`);
        continue;
      }
      const slugs = slugsFor(targetPath);
      if (!slugs.has(decodedAnchor)) {
        failures.push(
          `${sourceLabel}:${line}: broken anchor "${target}" (heading "#${decodedAnchor}" not found in ${relative(root, targetPath)})`,
        );
      }
    }
  };

  const fragmentsDir = join(root, "changelog");
  if (existsSync(fragmentsDir)) {
    let fragments: Fragment[] = [];
    try {
      fragments = readFragments(fragmentsDir);
    } catch (error) {
      failures.push(error instanceof Error ? error.message : String(error));
    }
    for (const fragment of fragments) {
      const raw = readFileSync(fragment.path, "utf8");
      const label = relative(root, fragment.path);
      for (const bullet of parseBullets(raw)) {
        const len = visibleBulletLength(bullet.text);
        if (len > MAX_BULLET_VISIBLE_CHARS) {
          failures.push(
            `${label}:${bullet.line}: bullet is ${len} visible characters (limit ${MAX_BULLET_VISIBLE_CHARS}). Shorten it or move details to docs/.`,
          );
        }
      }
      checkLinks(label, extractRelativeLinks(raw, 1));
    }
  }

  if (existsSync(changelogPath)) {
    const changelog = readFileSync(changelogPath, "utf8");
    const newest = newestReleasedSection(changelog);
    if (newest) {
      checkLinks("CHANGELOG.md", extractRelativeLinks(newest.text, newest.startLine));
    }
  }

  return failures;
}

/** Reads every fragment, sections in `SECTIONS` order and files by name within a section. */
export function readFragments(dir: string): Fragment[] {
  const known = new Set(SECTIONS.map(([folder]) => folder));
  for (const entry of readdirSync(dir)) {
    if (entry === "README.md") continue;
    if (!known.has(entry) || !statSync(join(dir, entry)).isDirectory()) {
      throw new Error(
        `${join(dir, entry)}: not a changelog section folder (expected one of ${[...known].join(", ")})`,
      );
    }
  }
  const fragments: Fragment[] = [];
  for (const [folder] of SECTIONS) {
    const sectionDir = join(dir, folder);
    if (!existsSync(sectionDir)) continue;
    for (const name of readdirSync(sectionDir).sort()) {
      const path = join(sectionDir, name);
      if (!name.endsWith(".md")) throw new Error(`${path}: a fragment must be a .md file`);
      const text = readFileSync(path, "utf8").trim();
      if (!text.startsWith("- ")) throw new Error(`${path}: a fragment must hold Markdown bullets starting with "- "`);
      fragments.push({ section: folder, path, text });
    }
  }
  return fragments;
}

/** The `### Section` blocks of a release, with no empty sections, ending in one newline. */
export function assembleSections(fragments: Fragment[]): string {
  const blocks: string[] = [];
  for (const [folder, heading] of SECTIONS) {
    const bullets = fragments.filter((fragment) => fragment.section === folder).map((fragment) => fragment.text);
    if (bullets.length > 0) blocks.push(`### ${heading}\n\n${bullets.join("\n")}\n`);
  }
  return blocks.join("\n");
}

/** Inserts `## [version] - date` and the assembled sections right after the [Unreleased] block. */
export function cutChangelog(changelog: string, version: string, date: string, sections: string): string {
  if (!sections) throw new Error("no changelog fragments to release");
  if (changelog.includes(`\n## [${version}]`)) throw new Error(`CHANGELOG.md already has a [${version}] section`);
  const unreleased = changelog.indexOf(`\n${UNRELEASED_HEADING}\n`);
  if (unreleased < 0) throw new Error(`CHANGELOG.md has no "${UNRELEASED_HEADING}" heading`);
  const next = changelog.indexOf("\n## [", unreleased + 1);
  const at = next < 0 ? changelog.length : next + 1;
  const head = changelog.slice(0, at).replace(/\n*$/, "\n\n");
  return `${head}## [${version}] - ${date}\n\n${sections}\n${changelog.slice(at)}`;
}

function usage(): never {
  console.error(`Usage:
  changelog.ts check                                Check fragment length and links, and links in the newest release
  changelog.ts preview                              Print the next release's sections from the fragments
  changelog.ts cut --version X.Y.Z [--date Y-M-D]   Move the fragments into CHANGELOG.md and delete them`);
  process.exit(2);
}

function main(argv: string[]): void {
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
  const fragmentsDir = join(root, "changelog");
  const changelogPath = join(root, "CHANGELOG.md");
  const [command, ...rest] = argv;
  if (command === "check") {
    const failures = checkChangelog(root);
    if (failures.length === 0) {
      console.log("Changelog check: PASS. Fragments fit the bullet limit and links resolve.");
      return;
    }
    for (const failure of failures) console.error(failure);
    console.error(`Changelog check: FAIL (${failures.length}). Rules: changelog/README.md`);
    process.exit(1);
  }
  const option = (name: string): string | undefined => {
    const index = rest.indexOf(name);
    return index < 0 ? undefined : rest[index + 1];
  };

  const fragments = readFragments(fragmentsDir);
  const sections = assembleSections(fragments);
  if (command === "preview") {
    process.stdout.write(sections);
    return;
  }
  if (command !== "cut") usage();
  const version = option("--version");
  if (!version || !/^\d+\.\d+\.\d+$/.test(version)) usage();
  const date = option("--date") ?? new Date().toLocaleDateString("en-CA");
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) usage();

  writeFileSync(changelogPath, cutChangelog(readFileSync(changelogPath, "utf8"), version, date, sections));
  for (const fragment of fragments) rmSync(fragment.path);
  console.log(`CHANGELOG.md: [${version}] - ${date} from ${fragments.length} fragment(s); fragments deleted.`);
}

if (import.meta.main) main(Bun.argv.slice(2));
