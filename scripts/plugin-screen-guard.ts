#!/usr/bin/env bun
// Plugin views are generic: the app draws any built-in plugin's view with one list screen, from
// the page's own words, and lists it where its placement says. This guard fails when app code
// names a view: its id (`oppi.mcp`) anywhere under the app's sources, comments included, and, in
// a `PluginScreen*` file, also the id's last part as a word (`mcp`, in any case). The views are
// those `protocol/screens.json` lists, the server's real sidebar, server menu and chat views, and
// the screens of the app's places (`places`: Pinned). A place view's last word is the app's own
// place (`pinned`), which the app names as a place, so only its id is checked.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { basename, dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const roots = ["clients/apple/Oppi", "clients/apple/OppiCore"].map((root) => join(repoRoot, root));

function swiftFiles(root: string): string[] {
  if (!existsSync(root)) return [];
  return readdirSync(root, { withFileTypes: true }).flatMap((entry) => {
    const path = join(root, entry.name);
    if (entry.isDirectory()) return swiftFiles(path);
    return entry.name.endsWith(".swift") ? [path] : [];
  });
}

const fixture = JSON.parse(readFileSync(join(repoRoot, "protocol/screens.json"), "utf8")) as {
  serverInfo: {
    sidebar: { id: string }[];
    serverMenu: { id: string }[];
    chat: { id: string }[];
    places: { id: string }[];
  };
};
const ids = [
  ...fixture.serverInfo.sidebar,
  ...fixture.serverInfo.serverMenu,
  ...fixture.serverInfo.chat,
].map((entry) => entry.id);
const placeIds = fixture.serverInfo.places.map((entry) => entry.id);
const escape = (text: string): string => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const idPatterns = [...ids, ...placeIds].map((id) => new RegExp(escape(id)));
const wordPatterns = ids.map(
  (id) => new RegExp(`\\b${escape(id.split(".").at(-1) ?? id)}\\b`, "i"),
);

const hits: string[] = [];
const files = roots.flatMap(swiftFiles);
const screens = files.filter((file) => basename(file).startsWith("PluginScreen"));
for (const file of files) {
  const patterns = screens.includes(file) ? [...idPatterns, ...wordPatterns] : idPatterns;
  readFileSync(file, "utf8")
    .split("\n")
    .forEach((line, index) => {
      if (patterns.some((pattern) => pattern.test(line)))
        hits.push(`${relative(repoRoot, file)}:${index + 1}: ${line.trim()}`);
    });
}

if (screens.length === 0 || ids.length === 0) {
  console.error("plugin-screen-guard: no PluginScreen* Swift files or no views in the fixture");
  process.exit(1);
}
if (hits.length > 0) {
  console.error(
    `plugin-screen-guard: app code must not name a view (${[...ids, ...placeIds].join(", ")}); ` +
      "draw it from the page and list it by its placement instead:",
  );
  for (const hit of hits) console.error(`  ${hit}`);
  process.exit(1);
}
console.log(
  `plugin-screen-guard: ${files.length} app files name no view id; ` +
    `${screens.map((file) => basename(file)).join(", ")} name none by its last word either`,
);
