#!/usr/bin/env bun
/**
 * Refresh the pinned copy of yuwp-kit's `Fixtures/wire/asr-stream` (schema + wire
 * fixtures) under server/tests/fixtures/yuwp-asr-stream from a kit checkout.
 *
 *   bun server/scripts/sync-yuwp-asr-stream-fixtures.ts --tag v0.3.0 [--kit <path>]
 *
 * `--kit` defaults to `$YUWPKIT_PATH`, else `~/workspace/yuwp-kit`. `--tag` defaults
 * to the tag currently recorded in the fixture README. Reads the tag with
 * `git -C <kit> archive <tag> Fixtures/wire/asr-stream` and copies the JSON files
 * verbatim, so review the diff before keeping it. No network or npm dependency.
 */
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const DEST_DIR = path.join(REPO_ROOT, "server", "tests", "fixtures", "yuwp-asr-stream");
const UPSTREAM_PATH = "Fixtures/wire/asr-stream";
const UPSTREAM_REPO = "https://github.com/duh17/yuwp-kit";

function usage(): string {
  return "usage: bun server/scripts/sync-yuwp-asr-stream-fixtures.ts [--tag <tag>] [--kit <yuwp-kit clone>]";
}

function parseArgs(argv: string[]): { tag?: string; kit?: string } {
  const args: { tag?: string; kit?: string } = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      console.log(usage());
      process.exit(0);
    }
    if (arg === "--tag" || arg === "--kit") {
      const value = argv[++i];
      if (!value || value.startsWith("--")) throw new Error(`${arg} needs a value\n${usage()}`);
      if (arg === "--tag") args.tag = value;
      else args.kit = value;
      continue;
    }
    throw new Error(`unknown argument: ${arg}\n${usage()}`);
  }
  return args;
}

function pinnedTagFromReadme(): string | undefined {
  const readme = path.join(DEST_DIR, "README.md");
  if (!existsSync(readme)) return undefined;
  return /Pinned tag: `([^`]+)`/.exec(readFileSync(readme, "utf8"))?.[1];
}

function renderReadme(tag: string): string {
  return `# yuwp-asr HTTP stream wire fixtures

Pinned copy of \`${UPSTREAM_PATH}\` from ${UPSTREAM_REPO}.
Pinned tag: \`${tag}\`

Do not edit these files by hand. Refresh from a yuwp-kit checkout:

    bun server/scripts/sync-yuwp-asr-stream-fixtures.ts --tag <tag> --kit <path-to-yuwp-kit>
`;
}

const args = parseArgs(process.argv.slice(2));
const tag = args.tag ?? pinnedTagFromReadme();
if (!tag)
  throw new Error(`no --tag given and no pinned tag found in ${DEST_DIR}/README.md\n${usage()}`);
if (!/^[A-Za-z0-9][A-Za-z0-9._/-]*$/.test(tag)) throw new Error(`invalid tag: ${tag}`);

const kitDir =
  args.kit ?? process.env.YUWPKIT_PATH ?? path.join(homedir(), "workspace", "yuwp-kit");
if (!existsSync(path.join(kitDir, ".git"))) {
  throw new Error(`not a yuwp-kit git checkout: ${kitDir}`);
}

let archive: Buffer;
try {
  archive = execFileSync("git", ["-C", kitDir, "archive", "--format=tar", tag, UPSTREAM_PATH], {
    maxBuffer: 64 * 1024 * 1024,
  });
} catch (err) {
  throw new Error(
    `git archive ${tag} ${UPSTREAM_PATH} failed in ${kitDir}: ${err instanceof Error ? err.message : String(err)}`,
  );
}

const scratch = mkdtempSync(path.join(tmpdir(), "oppi-yuwp-asr-stream-"));
try {
  execFileSync("tar", ["-xf", "-", "-C", scratch], {
    input: archive,
    maxBuffer: 64 * 1024 * 1024,
  });
  const sourceDir = path.join(scratch, UPSTREAM_PATH);
  const files = readdirSync(sourceDir)
    .filter((name) => name.endsWith(".json"))
    .sort();
  if (!files.includes("schema.json")) {
    throw new Error(`no ${UPSTREAM_PATH}/schema.json in tag ${tag}`);
  }

  mkdirSync(DEST_DIR, { recursive: true });
  for (const existing of readdirSync(DEST_DIR)) {
    if (existing.endsWith(".json")) unlinkSync(path.join(DEST_DIR, existing));
  }
  for (const file of files) {
    copyFileSync(path.join(sourceDir, file), path.join(DEST_DIR, file));
  }
  writeFileSync(path.join(DEST_DIR, "README.md"), renderReadme(tag));
  console.log(
    `synced ${files.length} files from duh17/yuwp-kit@${tag} into ${path.relative(REPO_ROOT, DEST_DIR)}`,
  );
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
