#!/usr/bin/env bun
// Sets one version for every npm package of a release: oppi-server with its lockfile, oppi-mirror, the
// Pi Roam plugins (package.json, plugin.json, changelog), the download links in
// docs/pi-roam.md and in the plugins' READMEs, and release/intent.json. It commits nothing.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ReleaseIntent } from "./preflight";
import { pluginFolder, ROAM_PLUGINS } from "./roam-plugins";

const UNRELEASED = "## [Unreleased]";
const DOCS = "docs/pi-roam.md";

/** Every file that changes, with its new text. Throws, and nothing is written, when one doesn't fit. */
export function withVersion(version: string, find: (path: string) => string | undefined): Map<string, string> {
  if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Error("Pass the version as X.Y.Z");
  const read = (path: string) => {
    const text = find(path);
    if (text === undefined) throw new Error(`${path} is missing`);
    return text;
  };
  const changed = new Map<string, string>();
  const manifest = (path: string) => {
    const text = read(path);
    const line = /^ {2}"version": "[^"]*"/m;
    if (!line.test(text)) throw new Error(`${path} has no version`);
    changed.set(path, text.replace(line, `  "version": "${version}"`));
  };
  const json = <T>(path: string, change: (value: T) => void) => {
    const value = JSON.parse(read(path)) as T;
    change(value);
    changed.set(path, `${JSON.stringify(value, null, 2)}\n`);
  };

  manifest("server/package.json");
  json<{ version: string; packages: Record<string, { version: string }> }>("server/package-lock.json", (lock) => {
    lock.version = version;
    lock.packages[""]!.version = version;
  });
  manifest("pi-extensions/oppi-mirror/package.json");
  for (const name of ROAM_PLUGINS) {
    manifest(`${pluginFolder(name)}/package.json`);
    manifest(`${pluginFolder(name)}/plugin.json`);
    const path = `${pluginFolder(name)}/CHANGELOG.md`;
    const text = read(path);
    if (text.includes(`## [${version}]`)) continue;
    // Pi Roam shows the entry as "What's new", so somebody has to have written one.
    const [, entry = ""] = text.split(`${UNRELEASED}\n`);
    if (!entry.split(/^## /m)[0]!.trim()) throw new Error(`${path} has nothing under "${UNRELEASED}": write what is new in ${version}`);
    changed.set(path, text.replace(UNRELEASED, `## [${version}]`));
  }
  // The page with the download commands, once it is there, and a README that has one of them.
  for (const path of [DOCS, ...ROAM_PLUGINS.map((name) => `${pluginFolder(name)}/README.md`)]) {
    const before = find(path);
    if (before === undefined) continue;
    let text = before;
    for (const name of ROAM_PLUGINS) {
      const link = new RegExp(`/v\\d+\\.\\d+\\.\\d+/${name}-\\d+\\.\\d+\\.\\d+\\.tgz`, "g");
      if (path === DOCS && !link.test(text)) throw new Error(`${DOCS} has no download link for ${name}`);
      text = text.replace(link, `/v${version}/${name}-${version}.tgz`).replace(new RegExp(`\\b${name}-\\d+\\.\\d+\\.\\d+\\.tgz`, "g"), `${name}-${version}.tgz`);
    }
    if (text !== before) changed.set(path, text);
  }
  json<ReleaseIntent>("release/intent.json", ({ components }) => {
    for (const part of [components.server, components.mirror, components.plugins]) Object.assign(part, { release: true, version });
  });
  return changed;
}

if (import.meta.main) {
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
  try {
    const [version = "", ...rest] = Bun.argv.slice(2);
    if (rest.length > 0) throw new Error("Usage: bun scripts/release/set-version.ts X.Y.Z");
    const changed = withVersion(version, (path) => (existsSync(join(root, path)) ? readFileSync(join(root, path), "utf8") : undefined));
    for (const [path, text] of changed) writeFileSync(join(root, path), text);
    console.log(`${version}:\n${[...changed.keys()].map((path) => `  ${path}`).join("\n")}`);
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(1);
  }
}
