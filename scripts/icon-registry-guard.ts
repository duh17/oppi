#!/usr/bin/env bun
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

/**
 * Icon registry guard for the Apple app and its extensions.
 *
 * Call sites name an icon role (`UIImage.icon(.statusDone)`, `IconRef.role`), and
 * `clients/apple/Shared/Icons` alone names SF Symbols (`IconCatalog.swift`) and the
 * app's own art (`IconSet.swift`), so one edit there swaps an icon everywhere
 * (dev/architecture-client.md, "Icons"). A raw symbol name elsewhere is a site:
 *
 *  1. A string literal passed as `systemName:`, `systemImage:`, `systemImageName:`,
 *     `symbolName:`, `symbol:`, `icon:`, `glyph:`, or to `.symbol(`, or assigned to a
 *     name ending in Symbol, Icon, Glyph, SymbolName, or systemImage.
 *  2. Any other string literal equal to a dotted SF Symbol the catalog declares
 *     (`checkmark.circle.fill`). A plain word (`calendar`, `function`) is also a JSON
 *     key or a capture name, so it counts only in an icon position (rule 1).
 *
 * Comments are skipped; `OppiDebugHarness` previews are out of scope, as for the
 * theme guard. The sites are a ratchet: each file's count may not exceed
 * scripts/icon-registry-baseline.json (files absent from it have baseline 0), so a
 * new raw name fails and a migration lowers the count.
 *
 *   bun scripts/icon-registry-guard.ts            check
 *   bun scripts/icon-registry-guard.ts --update   rewrite the baseline from current
 *                                                 source (deliberate regeneration only)
 */

const repoRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const apple = join(repoRoot, "clients/apple");
const scanRoots = [
  "Oppi",
  "OppiCore",
  "Shared",
  "OppiShareExtension",
  "OppiActivityExtension",
  "OppiControlWidget",
  "OppiNotificationService",
].map((dir) => join(apple, dir));
const registryDir = join(apple, "Shared/Icons");
const catalogPath = join(registryDir, "IconCatalog.swift");
const baselinePath = join(repoRoot, "scripts/icon-registry-baseline.json");

type Literal = { line: number; text: string; context: string };
type Site = { file: string; line: number; text: string };

function swiftFiles(root: string): string[] {
  if (!existsSync(root)) return [];
  return readdirSync(root, { withFileTypes: true }).flatMap((entry) => {
    const path = join(root, entry.name);
    if (entry.isDirectory()) return path === registryDir ? [] : swiftFiles(path);
    return entry.name.endsWith(".swift") ? [path] : [];
  });
}

/**
 * The plain string literals of a Swift file, comments skipped. A literal with an
 * interpolation is not a symbol name and is left out. `context` is the source from
 * the start of the literal's line up to the literal.
 */
function literals(source: string): Literal[] {
  const found: Literal[] = [];
  let line = 1;
  let i = 0;
  const n = source.length;

  function skipInterpolation() {
    let depth = 1;
    while (i < n && depth > 0) {
      const ch = source[i];
      if (ch === "\n") line++;
      if (ch === "\"") {
        readString();
        continue;
      }
      if (ch === "(") depth++;
      if (ch === ")") depth--;
      i++;
    }
  }

  /** Reads the literal at `i`; null when it interpolates. */
  function readString(): string | null {
    const multiline = source.startsWith("\"\"\"", i);
    i += multiline ? 3 : 1;
    let text = "";
    let interpolated = false;
    while (i < n) {
      const ch = source[i];
      if (multiline ? source.startsWith("\"\"\"", i) : ch === "\"") {
        i += multiline ? 3 : 1;
        return interpolated ? null : text;
      }
      if (ch === "\n") {
        if (!multiline) return null;
        line++;
      }
      if (ch === "\\") {
        if (source[i + 1] === "(") {
          i += 2;
          skipInterpolation();
          interpolated = true;
          continue;
        }
        text += source[i + 1];
        i += 2;
        continue;
      }
      text += ch;
      i++;
    }
    return null;
  }

  while (i < n) {
    const ch = source[i];
    if (ch === "\n") {
      line++;
      i++;
    } else if (source.startsWith("//", i)) {
      while (i < n && source[i] !== "\n") i++;
    } else if (source.startsWith("/*", i)) {
      let depth = 1;
      i += 2;
      while (i < n && depth > 0) {
        if (source.startsWith("/*", i)) {
          depth++;
          i += 2;
        } else if (source.startsWith("*/", i)) {
          depth--;
          i += 2;
        } else {
          if (source[i] === "\n") line++;
          i++;
        }
      }
    } else if (ch === "\"") {
      const start = i;
      const startLine = line;
      const text = readString();
      if (text !== null) {
        const from = source.lastIndexOf("\n", start - 1) + 1;
        found.push({ line: startLine, text, context: source.slice(from, start) });
      }
    } else {
      i++;
    }
  }
  return found;
}

/** The SF Symbols the catalog declares: `case .role: "name"`. */
function declaredNames(): Set<string> {
  const names = new Set<string>();
  for (const { text, context } of literals(readFileSync(catalogPath, "utf8"))) {
    if (/\bcase\b[^"]*:\s*$/.test(context)) names.add(text);
  }
  return names;
}

/**
 * An icon argument, `.symbol(`, or an assignment to an icon-named property, directly before the literal, or a
 * ternary's arm there (`symbol: cond ? "a" : "b"`). The ternary part admits no comma or bracket, so a later
 * labelled argument (`Row(icon: .role(.toolRead), title: "Read")`) is no icon position.
 */
const iconSite =
  /(?:\b(?:systemName|systemImage|systemImageName|symbolName|symbol|icon|glyph)\s*:|\.symbol\(|\b\w*(?:Symbol|Icon|Glyph|SymbolName|systemImage|symbol|icon|glyph)\s*=)\s*(?:[^"\n,()]*\?(?:\s*"[^"\n]*"\s*:)?\s*)?$/;

const declared = declaredNames();
const sites: Site[] = [];
for (const path of scanRoots.flatMap(swiftFiles)) {
  const file = relative(repoRoot, path);
  for (const { line, text, context } of literals(readFileSync(path, "utf8"))) {
    if (text.length === 0) continue;
    if (iconSite.test(context) || (text.includes(".") && declared.has(text))) sites.push({ file, line, text });
  }
}

const current: Record<string, number> = {};
for (const site of sites) current[site.file] = (current[site.file] ?? 0) + 1;

if (process.argv.includes("--update")) {
  const files = Object.fromEntries(Object.entries(current).sort(([a], [b]) => a.localeCompare(b)));
  writeFileSync(baselinePath, `${JSON.stringify({ version: 1, files }, null, 2)}\n`);
  console.log(`Icon registry guard: baseline rewritten (${Object.keys(files).length} files, ${sites.length} raw symbol names).`);
  process.exit(0);
}

const baseline: Record<string, number> = existsSync(baselinePath)
  ? (JSON.parse(readFileSync(baselinePath, "utf8")) as { files: Record<string, number> }).files
  : {};
const over: string[] = [];
for (const [file, count] of Object.entries(current)) {
  const limit = baseline[file] ?? 0;
  if (count <= limit) continue;
  over.push(`- ${file}: ${count} raw symbol names, baseline ${limit}`);
  for (const site of sites.filter((s) => s.file === file)) over.push(`    ${site.file}:${site.line}: "${site.text}"`);
}
const lowered = Object.entries(baseline).filter(([file, limit]) => (current[file] ?? 0) < limit).length;

if (over.length === 0) {
  console.log(`Icon registry guard: PASS — ${sites.length} raw symbol names within baseline.`);
  if (lowered > 0) {
    console.log(`  ${lowered} file(s) are below their baseline: \`bun scripts/icon-registry-guard.ts --update\` lowers it.`);
  }
  process.exit(0);
}

console.log("Icon registry guard: FAIL\n");
console.log("Raw SF Symbol names beyond the baseline:");
for (const line of over) console.log(line);
console.log(`
Name an icon role instead: \`UIImage.icon(.statusDone)\`, or \`IconRef.role(...)\` in a
model. Add a role in clients/apple/Shared/Icons (IconRole.swift and its SF Symbol in
IconCatalog.swift) when none fits; a name from the server or a plugin passes through
\`IconRef.symbol(name)\` without a literal. See dev/architecture-client.md, "Icons".
The count only goes down: \`bun scripts/icon-registry-guard.ts --update\` lowers the
baseline after a migration.`);
process.exit(1);
