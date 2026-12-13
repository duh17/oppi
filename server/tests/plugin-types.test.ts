import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { makeTempDir } from "./harness/temp-dir.js";

// `oppi/v1` as an outside plugin author gets it: the server package installed under the name
// `oppi` (`npm install --save-dev oppi@npm:oppi-server`), resolved through its `exports`, with
// no path mapping. The shipped example plugins, copied out of the repository, must type-check
// against it, and so must the view examples the docs print.

const serverRoot = fileURLToPath(new URL("..", import.meta.url));
const tsc = join(serverRoot, "node_modules", "@typescript", "native", "bin", "tsc");
const EXAMPLES = [
  "example-board",
  "example-bookmarks",
  "example-release-notes",
  "example-shelf",
  "example-datasource",
  "example-groups",
  "rex-panes",
];

/** A folder outside the repository with the package installed as `oppi`, its types built. */
function installedPackage(): string {
  const root = makeTempDir("oppi-plugin-types-");
  const pkg = join(root, "node_modules", "oppi");
  mkdirSync(pkg, { recursive: true });
  copyFileSync(join(serverRoot, "package.json"), join(pkg, "package.json"));
  // The published declarations, as `npm run build` writes them into the package's dist/types.
  execFileSync(
    process.execPath,
    [tsc, "-p", "tsconfig.v1-types.json", "--declarationDir", join(pkg, "dist", "types")],
    { cwd: serverRoot, stdio: "pipe" },
  );
  // The package's dependencies, which npm installs beside it.
  for (const scope of ["@earendil-works", "@types"])
    symlinkSync(join(serverRoot, "node_modules", scope), join(root, "node_modules", scope), "dir");
  return root;
}

function typecheck(root: string, files: Record<string, string>): string {
  const plugin = join(root, "my-plugin");
  mkdirSync(plugin, { recursive: true });
  // An ES module, as a plugin's package.json declares (`"type": "module"`).
  writeFileSync(join(plugin, "package.json"), JSON.stringify({ type: "module" }));
  for (const [name, source] of Object.entries(files)) {
    mkdirSync(dirname(join(plugin, name)), { recursive: true });
    writeFileSync(join(plugin, name), source);
  }
  writeFileSync(
    join(plugin, "tsconfig.json"),
    JSON.stringify({
      compilerOptions: {
        target: "ES2022",
        module: "NodeNext",
        moduleResolution: "NodeNext",
        strict: true,
        noEmit: true,
        skipLibCheck: true,
      },
      include: ["**/*.ts"],
    }),
  );
  try {
    execFileSync(process.execPath, [tsc, "-p", plugin], { stdio: "pipe" });
    return "";
  } catch (error) {
    return String((error as { stdout?: Buffer }).stdout ?? error);
  }
}

describe("oppi/v1 published types", () => {
  it("type-check an outside plugin folder, and reject a plugin that misuses the API", () => {
    const root = installedPackage();
    const files: Record<string, string> = {};
    // Each example's folder, its modules beside its server.ts; its tests run under `bun test`.
    for (const example of EXAMPLES) {
      const folder = join(serverRoot, "plugins", example);
      for (const name of readdirSync(folder)) {
        if (name.endsWith(".ts") && !name.endsWith(".test.ts"))
          files[`${example}/${name}`] = readFileSync(join(folder, name), "utf8");
      }
    }
    // The views guide's sidebar page, chat view and images (docs/extensions/views.md).
    const guide = readFileSync(join(serverRoot, "..", "docs", "extensions", "views.md"), "utf8");
    files["guide-view.ts"] = /## A sidebar page\n[\s\S]*?```ts\n([\s\S]*?)```/.exec(guide)![1]!;
    files["guide-chat-view.ts"] = /## Chat views\n[\s\S]*?```ts\n([\s\S]*?)```/.exec(guide)![1]!;
    files["guide-images.ts"] = /## Images\n[\s\S]*?```ts\n([\s\S]*?)```/.exec(guide)![1]!;
    // The plugins guide's server document (docs/extensions/plugins.md).
    const plugins = readFileSync(
      join(serverRoot, "..", "docs", "extensions", "plugins.md"),
      "utf8",
    );
    files["guide-server-doc.ts"] =
      /### State for the whole server\n[\s\S]*?```ts\n([\s\S]*?)```/.exec(plugins)![1]!;
    files["guide-slash-command.ts"] =
      /## Add a slash command\n[\s\S]*?```ts\n([\s\S]*?)```/.exec(plugins)![1]!;
    // Real types, not `any`: each misuse below must be an error for its expectation to hold.
    files["misuse.ts"] = [
      'import { chat, defineView, definePlugin, serverMenu } from "oppi/v1";',
      'import { str } from "oppi/v1/schema";',
      "// @ts-expect-error a string schema takes options, not a number",
      "str(1);",
      "// @ts-expect-error a page reads what load answers",
      'defineView({ id: "x", title: "X", icon: "list.bullet", load: () => 1, page: (n: string) => ({ title: n, sections: [] }) });',
      'const view = defineView({ id: "x", title: "X", icon: "list.bullet", load: () => 1, page: (n) => ({ title: String(n), sections: [] }) });',
      "// @ts-expect-error a server-menu view has no workspace page",
      "serverMenu({ order: 1, workspace: true });",
      "// @ts-expect-error a chat view opens in a drawer or a pane",
      'chat({ opens: "sheet" });',
      "// @ts-expect-error a plugin without views needs its extension",
      "definePlugin({ views: undefined });",
      "definePlugin({ views: [view] });",
      "",
    ].join("\n");
    expect(typecheck(root, files)).toBe("");
  });
});
