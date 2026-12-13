import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { defineExtension, defineTool } from "@earendil-works/pi-durable";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { obj } from "@earendil-works/pi-schema";
import { PluginHost } from "../src/plugin-host.js";
import { serverResourceId } from "../src/server-resource-id.js";
import { makeTempDir } from "./harness/temp-dir.js";

const hosts: PluginHost[] = [];
afterEach(async () => {
  await Promise.all(hosts.splice(0).map((host) => host.close()));
});

const codemode = defineExtension({
  name: "codemode",
  tools: [
    defineTool({
      name: "codemode",
      description: "core",
      parameters: obj({}),
      execute: async () => ({ output: [] }),
    }),
  ],
});

function write(path: string, text: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

/** A `server.ts` plugin whose extension's tools report `version` in their description. */
function facet(
  extension: string,
  tools: string[],
  options: { version?: string; runtimes?: string[]; extra?: string } = {},
): string {
  return [
    'import { defineExtension, definePlugin, defineTool } from "oppi/v1";',
    'import { obj } from "oppi/v1/schema";',
    "const tools = [",
    ...tools.map(
      (name) =>
        `  defineTool({ name: ${JSON.stringify(name)}, description: ${JSON.stringify(options.version ?? "v1")}, parameters: obj({}), execute: async () => ({ output: [] }) }),`,
    ),
    "];",
    "export default definePlugin({",
    `  extension: defineExtension({ name: ${JSON.stringify(extension)}, tools${options.runtimes ? `, runtimes: ${JSON.stringify(options.runtimes)}` : ""} }),`,
    "});",
    options.extra ?? "",
  ].join("\n");
}

/** A `server.ts` plugin that offers one view, `id`, at `placement`, after `header`. */
function viewFacet(id: string, placement = "sidebar({ order: 1 })", header = ""): string {
  return [
    header,
    'import { appPlace, definePlugin, defineView, serverMenu, sidebar } from "oppi/v1";',
    `const view = defineView({ id: ${JSON.stringify(id)}, title: "T", icon: "list.bullet", placement: ${placement},`,
    '  load: () => 1, page: () => ({ title: "T", sections: [] }) });',
    "export default definePlugin({ views: [view] });",
  ].join("\n");
}

/** A directory plugin: `package.json` named `name` and a `server.ts`. */
function plugin(dir: string, name: string, source: string, manifest: object = {}): void {
  write(join(dir, "package.json"), JSON.stringify({ name, ...manifest }));
  write(join(dir, "server.ts"), source);
}

function fixture(options: {
  required?: string[];
  builtIns: string[];
  removed?: Set<string>;
  ownerOff?: Set<string>;
  legacyDisabled?: Set<string>;
  onMigrateOwnerOff?: (name: string, extension?: string) => void;
  knownExtensions?: Record<string, string>;
  onKnownExtension?: (name: string, extension: string) => void;
  held?: { reason?: string };
}) {
  const base = makeTempDir("oppi-plugin-host-");
  const builtInDir = join(base, "built-in");
  const agentDir = join(base, "agent");
  mkdirSync(agentDir, { recursive: true });
  write(
    join(builtInDir, "package.json"),
    JSON.stringify({ name: "test-built-ins", private: true, chord: { plugins: options.builtIns } }),
  );
  const host = new PluginHost({
    builtInDir,
    agentDir,
    required: new Set(options.required ?? []),
    ...(options.removed ? { removed: () => options.removed! } : {}),
    ...(options.ownerOff ? { ownerOff: () => options.ownerOff! } : {}),
    ...(options.legacyDisabled ? { legacyDisabled: () => options.legacyDisabled! } : {}),
    ...(options.onMigrateOwnerOff ? { onMigrateOwnerOff: options.onMigrateOwnerOff } : {}),
    ...(options.knownExtensions ? { knownExtensions: () => options.knownExtensions! } : {}),
    ...(options.onKnownExtension ? { onKnownExtension: options.onKnownExtension } : {}),
    ...(options.held ? { ownerPluginsHeld: () => options.held!.reason } : {}),
    core: { first: [CodingTools], afterBuiltIns: [codemode] },
  });
  hosts.push(host);
  const installed = () =>
    host
      .registry()
      .snapshot()
      .installed()
      .map((extension) => extension.name);
  const description = (tool: string) =>
    host
      .registry()
      .snapshot()
      .tools()
      .find((entry) => entry.tool.name === tool)?.tool.description;
  return { builtInDir, agentDir, host, installed, description };
}

describe("plugin host", () => {
  it("installs built-ins in their listed order around the core, then the owner's plugins", async () => {
    const f = fixture({ builtIns: ["./zeta", "./alpha", "group/*", "!group/draft"] });
    plugin(join(f.builtInDir, "zeta"), "zeta", facet("zeta", ["zeta_tool"]));
    plugin(
      join(f.builtInDir, "alpha"),
      "alpha",
      facet("alpha", ["alpha_tool"], { runtimes: ["host", "sandbox"] }),
    );
    plugin(join(f.builtInDir, "group/one"), "one", facet("one", []));
    // Excluded: loading it would fail.
    plugin(join(f.builtInDir, "group/draft"), "draft", 'throw new Error("excluded");');
    // The owner's plugin root: a single-file plugin and a package listing its plugins.
    write(join(f.agentDir, "plugins/solo.server.ts"), facet("solo", ["solo_tool"]));
    write(
      join(f.agentDir, "plugins/repo/package.json"),
      JSON.stringify({ name: "repo", chord: { plugins: ["./inner"] } }),
    );
    plugin(join(f.agentDir, "plugins/repo/inner"), "inner", facet("inner", []));
    // A Pi package with a classic entry and a facet: its plugin carries the classic ID.
    const pkg = join(f.agentDir, "extensions/pkg");
    plugin(pkg, "pkg", facet("pkg", ["pkg_tool"]), { pi: { extensions: ["./index.ts"] } });
    write(join(pkg, "index.ts"), "export default function () {}\n");

    const report = await f.host.load();

    expect(report.errors).toEqual([]);
    expect(f.installed()).toEqual([
      "coding-tools",
      "zeta",
      "alpha",
      "one",
      "codemode",
      "inner",
      "solo",
      "pkg",
    ]);
    const byName = new Map(f.host.plugins.map((loaded) => [loaded.name, loaded]));
    expect(byName.get("alpha")).toMatchObject({
      source: "built-in",
      runtimes: ["host", "sandbox"],
    });
    expect(byName.get("zeta")?.runtimes).toEqual(["host"]);
    expect(byName.get("pkg")).toMatchObject({
      source: "owner",
      extensionIds: [serverResourceId("extension", realpathSync(join(pkg, "index.ts")))],
    });
  });

  it("refuses a new plugin that clashes with a loaded one, and keeps old code when new code breaks", async () => {
    const f = fixture({ builtIns: ["./jobs"] });
    // A built-in may replace a core tool; an owner plugin may not.
    plugin(join(f.builtInDir, "jobs"), "jobs", facet("jobs", ["bash"]));
    plugin(join(f.agentDir, "plugins/hello"), "hello", facet("hello", ["greet"]));
    write(join(f.agentDir, "plugins/shell.server.ts"), facet("shell", ["bash"]));
    const first = await f.host.load();
    expect(first.errors).toEqual([
      expect.objectContaining({
        plugin: "shell",
        message: 'Tool "bash" is taken by plugin "jobs"',
      }),
    ]);

    // A newcomer found first still loses to the plugin already loaded.
    plugin(join(f.agentDir, "plugins/aaa"), "aaa", facet("aaa", ["greet"]));
    plugin(
      join(f.agentDir, "plugins/hello"),
      "hello",
      facet("hello", ["greet"], { version: "v2" }),
    );
    const second = await f.host.reload();
    expect(second.errors).toContainEqual(
      expect.objectContaining({
        plugin: "aaa",
        message: 'Tool "greet" is taken by plugin "hello"',
      }),
    );
    expect(f.installed()).not.toContain("aaa");
    expect(f.description("greet")).toBe("v2");

    plugin(
      join(f.agentDir, "plugins/hello"),
      "hello",
      facet("hello", ["greet"], { version: "v3", extra: "export const = ;" }),
    );
    const broken = await f.host.reload();
    expect(broken.kept.map((loaded) => loaded.name)).toEqual(["hello"]);
    expect(broken.errors).toContainEqual(expect.objectContaining({ plugin: "hello" }));
    expect(f.description("greet")).toBe("v2");
  });

  it("counts an owner package named like a built-in as that built-in", async () => {
    const f = fixture({ builtIns: ["./ask"] });
    plugin(join(f.builtInDir, "ask"), "ask", facet("ask", ["ask"]));
    // The owner's Pi link to a checkout of the same feature.
    const linked = join(f.agentDir, "extensions/ask");
    plugin(linked, "ask", facet("ask", ["ask"], { version: "checkout" }), {
      pi: { extensions: ["./index.ts"] },
    });
    write(join(linked, "index.ts"), "export default function () {}\n");

    const report = await f.host.load();

    expect(report.errors).toEqual([]);
    expect(report.skipped).toEqual([
      expect.objectContaining({ message: '"ask" is built into Oppi' }),
    ]);
    expect(f.description("ask")).toBe("v1");
    expect([...f.host.classic.bundled]).toEqual([
      serverResourceId("extension", realpathSync(join(linked, "index.ts"))),
    ]);
  });

  it("finds nothing, and no problem, in classic-only Pi packages", async () => {
    const f = fixture({ builtIns: ["./core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    // A top-level extension folder without a package.json, as Pi allows.
    write(join(f.agentDir, "extensions/faster-resume/index.ts"), "export default function () {}\n");
    // A package with a classic entry and a nested package that is no plugin (a fixture).
    const classic = join(f.agentDir, "extensions/classic");
    write(
      join(classic, "package.json"),
      JSON.stringify({ name: "classic", pi: { extensions: ["./index.ts"] } }),
    );
    write(join(classic, "index.ts"), "export default function () {}\n");
    write(join(classic, "fixtures/package.json"), JSON.stringify({ name: "Not A Plugin" }));

    expect((await f.host.load()).errors).toEqual([]);
    expect((await f.host.reload()).errors).toEqual([]);
  });

  it("treats a symlinked plugin folder the same listed by path or by glob", async () => {
    const f = fixture({ builtIns: ["./core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    const outside = join(f.agentDir, "..", "outside");
    plugin(outside, "outside", facet("outside", []));
    for (const [repo, listed] of [
      ["by-path", ["./inside", "./away"]],
      ["by-glob", ["plugins/*"]],
    ] as const) {
      const root = join(f.agentDir, "plugins", repo);
      const folder = listed[0] === "plugins/*" ? join(root, "plugins") : root;
      write(join(root, "package.json"), JSON.stringify({ name: repo, chord: { plugins: listed } }));
      plugin(join(root, "real"), `${repo}-inside`, facet(`${repo}-inside`, []));
      mkdirSync(folder, { recursive: true });
      // A link inside the package is followed; one out of it is refused.
      symlinkSync(join(root, "real"), join(folder, "inside"));
      symlinkSync(outside, join(folder, "away"));
    }

    const report = await f.host.load();

    expect(f.installed()).toEqual(expect.arrayContaining(["by-path-inside", "by-glob-inside"]));
    expect(f.installed()).not.toContain("outside");
    expect(report.errors.map((issue) => issue.message)).toEqual([
      "listed in chord.plugins, links out of the package",
      "listed in chord.plugins, links out of the package",
    ]);
  });

  it("names `oppi.durable` in a package that still declares it", async () => {
    const f = fixture({ builtIns: ["./core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    const old = join(f.agentDir, "extensions/old");
    write(
      join(old, "package.json"),
      JSON.stringify({
        name: "old",
        pi: { extensions: ["./index.ts"] },
        oppi: { durable: { entry: "./durable.ts" } },
      }),
    );
    write(join(old, "index.ts"), "export default function () {}\n");

    expect((await f.host.load()).errors).toEqual([
      expect.objectContaining({
        path: realpathSync(old),
        message: expect.stringContaining("`oppi.durable` is no longer read"),
      }),
    ]);
  });

  it("fails the first load for a required built-in only", async () => {
    const optional = fixture({ builtIns: ["./core", "./extra"], required: ["core"] });
    plugin(join(optional.builtInDir, "core"), "core", facet("core", []));
    plugin(join(optional.builtInDir, "extra"), "extra", 'throw new Error("extra is broken");');
    const report = await optional.host.load();
    expect(report.errors).toEqual([
      expect.objectContaining({
        plugin: "extra",
        message: expect.stringContaining("extra is broken"),
      }),
    ]);
    expect(optional.installed()).toContain("core");

    const required = fixture({ builtIns: ["./core"], required: ["core"] });
    plugin(join(required.builtInDir, "core"), "core", 'throw new Error("core is broken");');
    await expect(required.host.load()).rejects.toThrow(/core is broken/);
  });

  it("uninstalls a removed owner plugin and keeps a required built-in whose folder is gone", async () => {
    const f = fixture({ builtIns: ["./core"], required: ["core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", ["core_tool"]));
    write(join(f.agentDir, "plugins/gone.server.ts"), facet("gone", ["gone_tool"]));
    await f.host.load();

    rmSync(join(f.agentDir, "plugins/gone.server.ts"));
    rmSync(join(f.builtInDir, "core"), { recursive: true });
    const report = await f.host.reload();

    expect(report.removed).toEqual(["gone"]);
    expect(report.kept.map((loaded) => loaded.name)).toEqual(["core"]);
    expect(f.installed()).toEqual(["coding-tools", "core", "codemode"]);
  });

  it("lets the owner's plugin replace a built-in by extension or tool name, but never the core", async () => {
    const f = fixture({ builtIns: ["./core", "./ask", "./sql"], required: ["core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", ["ls"]));
    plugin(join(f.builtInDir, "ask"), "ask", facet("ask", ["ask"]));
    plugin(join(f.builtInDir, "sql"), "oppi-sql", facet("sql", ["sqlite_query", "sqlite_schema"]));
    // Same extension name, another package: the owner's own `ask`.
    plugin(
      join(f.agentDir, "plugins/my-ask"),
      "my-ask",
      facet("ask", ["ask"], { version: "mine" }),
    );
    // One shared tool name is enough.
    write(join(f.agentDir, "plugins/db.server.ts"), facet("db", ["sqlite_query"]));
    write(join(f.agentDir, "plugins/my-ls.server.ts"), facet("my-ls", ["ls"]));

    const report = await f.host.load();

    expect(report.skipped).toEqual([
      expect.objectContaining({ plugin: "ask", message: '"ask" is replaced by plugin "my-ask"' }),
      expect.objectContaining({
        plugin: "oppi-sql",
        message: '"oppi-sql" is replaced by plugin "db"',
      }),
    ]);
    expect(report.errors).toEqual([
      expect.objectContaining({ plugin: "my-ls", message: 'Tool "ls" is taken by plugin "core"' }),
    ]);
    expect(f.installed()).toEqual(["coding-tools", "core", "codemode", "ask", "db"]);
    expect(f.description("ask")).toBe("mine");
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "oppi-sql",
        source: "built-in",
        enabled: false,
        unloaded: '"oppi-sql" is replaced by plugin "db"',
      }),
    );

    // The owner's plugin gone, the built-in loads again.
    rmSync(join(f.agentDir, "plugins/db.server.ts"));
    await f.host.reload();
    expect(f.installed()).toContain("sql");

    // A would-be replacement that loses a clash with a loaded owner plugin replaces nothing: the
    // built-in stays.
    write(join(f.agentDir, "plugins/greeter.server.ts"), facet("greeter", ["greet"]));
    await f.host.reload();
    write(join(f.agentDir, "plugins/db2.server.ts"), facet("db2", ["sqlite_query", "greet"]));
    const lost = await f.host.reload();
    // Its error is the clash it meets with the built-in back in place.
    expect(lost.errors).toContainEqual(expect.objectContaining({ plugin: "db2" }));
    expect(f.installed()).toContain("sql");
    expect(f.installed()).not.toContain("db2");
  });

  it("leaves out a built-in the owner removed, lists it, and loads it again once restored", async () => {
    const removed = new Set<string>();
    const f = fixture({ builtIns: ["./core", "./sql"], required: ["core"], removed });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    plugin(join(f.builtInDir, "sql"), "oppi-sql", facet("sql", ["sqlite_query"]));
    await f.host.load();
    expect(f.installed()).toContain("sql");

    removed.add("oppi-sql");
    // The core loads whatever the list says.
    removed.add("core");
    const report = await f.host.reload();
    expect(report.removed).toEqual(["sql"]);
    expect(f.installed()).toEqual(["coding-tools", "core", "codemode"]);
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "oppi-sql",
        enabled: false,
        unloaded: expect.stringContaining("oppi extensions restore oppi-sql"),
      }),
    );

    removed.delete("oppi-sql");
    await f.host.reload();
    expect(f.installed()).toContain("sql");
    expect(f.host.listings(() => true).some((listing) => listing.unloaded)).toBe(false);
  });

  /** An owner plugin file that leaves `marker` when its code is imported. */
  function markedFacet(extension: string, tool: string, marker: string): string {
    return facet(extension, [tool], {
      extra: `import { appendFileSync } from "node:fs";\nappendFileSync(${JSON.stringify(marker)}, "imported\\n");`,
    });
  }

  it("does not import an owner plugin turned off, and loads it again once on", async () => {
    const ownerOff = new Set<string>();
    const f = fixture({ builtIns: ["./core"], required: ["core"], ownerOff });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    const marker = join(f.agentDir, "side.marker");
    write(join(f.agentDir, "plugins/side.server.ts"), markedFacet("side", "side_tool", marker));
    await f.host.load();
    expect(f.installed()).toContain("side");
    expect(readFileSync(marker, "utf8")).toBe("imported\n");

    ownerOff.add("side");
    rmSync(marker);
    const report = await f.host.reload();
    expect(report.removed).toEqual(["side"]);
    expect(f.installed()).toEqual(["coding-tools", "core", "codemode"]);
    // Off means its code does not run at all, not only that sessions leave it out.
    expect(existsSync(marker)).toBe(false);
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "side",
        source: "owner",
        enabled: false,
        unloaded: expect.stringContaining("oppi extensions enable side"),
        unloadedKind: "off",
      }),
    );

    ownerOff.delete("side");
    await f.host.reload();
    expect(f.installed()).toContain("side");
    expect(readFileSync(marker, "utf8")).toBe("imported\n");
    expect(f.host.listings(() => true).some((listing) => listing.unloaded)).toBe(false);
  });

  it("isolates owner plugins and built-ins when they share a name in either direction", async () => {
    // Direction 1: `ownerOff` containing a built-in's name (`notify`) must not remove the built-in.
    const ownerOff = new Set<string>(["notify"]);
    const f1 = fixture({ builtIns: ["./core", "./notify"], required: ["core"], ownerOff });
    plugin(join(f1.builtInDir, "core"), "core", facet("core", []));
    plugin(join(f1.builtInDir, "notify"), "notify", facet("built-in-notify", ["bi_notify"]));
    await f1.host.load();
    expect(f1.installed()).toContain("built-in-notify");
    expect(f1.host.listings(() => true).some((listing) => listing.unloaded)).toBe(false);

    // Direction 2: `removed` containing an owner plugin's name (`notify`) must not unload the owner plugin.
    const removed = new Set<string>(["notify"]);
    const f2 = fixture({ builtIns: ["./core"], required: ["core"], removed });
    plugin(join(f2.builtInDir, "core"), "core", facet("core", []));
    const marker = join(f2.agentDir, "notify.marker");
    write(
      join(f2.agentDir, "plugins/notify.server.ts"),
      markedFacet("owner-notify", "owner_notify", marker),
    );
    await f2.host.load();
    expect(f2.installed()).toContain("owner-notify");
    expect(readFileSync(marker, "utf8")).toBe("imported\n");
    expect(f2.host.listings(() => true).some((listing) => listing.unloaded)).toBe(false);
  });

  it("carries over legacy durableExtensions.disabled entries to hold back owner plugins", async () => {
    const ownerOff = new Set<string>();
    const legacyDisabled = new Set<string>(["side", "renamed-ext"]);
    const migrated: string[] = [];
    const f = fixture({
      builtIns: ["./core"],
      required: ["core"],
      ownerOff,
      legacyDisabled,
      onMigrateOwnerOff: (name) => {
        migrated.push(name);
        ownerOff.add(name);
      },
    });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    const sideMarker = join(f.agentDir, "side.marker");
    write(join(f.agentDir, "plugins/side.server.ts"), markedFacet("side", "side_tool", sideMarker));
    const renamedMarker = join(f.agentDir, "renamed.marker");
    plugin(
      join(f.agentDir, "plugins/renamed-pkg"),
      "renamed-pkg",
      markedFacet("renamed-ext", "renamed_tool", renamedMarker),
    );

    await f.host.load();
    // Matching name is held back BEFORE import.
    expect(existsSync(sideMarker)).toBe(false);
    // Different extension name is held back too and persisted to ownerOff for future starts.
    expect(f.installed()).toEqual(["coding-tools", "core", "codemode"]);
    expect(migrated).toEqual(["renamed-pkg"]);
    expect(ownerOff.has("renamed-pkg")).toBe(true);

    // Next reload skips `renamed-pkg` BEFORE import too.
    rmSync(renamedMarker);
    await f.host.reload();
    expect(existsSync(renamedMarker)).toBe(false);

    // Re-enabling loads `renamed-pkg` cleanly once `ownerOff` is cleared and `enablingOwner` is set.
    ownerOff.delete("renamed-pkg");
    await f.host.reload({ enablingOwner: "renamed-pkg" });
    expect(f.installed()).toContain("renamed-ext");
    expect(readFileSync(renamedMarker, "utf8")).toBe("imported\n");
  });

  it("does not push an owner plugin overriding a disabled built-in into ownerOff", async () => {
    const ownerOff = new Set<string>();
    const legacyDisabled = new Set<string>(["working-words"]);
    const migrated: string[] = [];
    const f = fixture({
      builtIns: ["./core", "./working-words"],
      required: ["core"],
      ownerOff,
      legacyDisabled,
      onMigrateOwnerOff: (name) => {
        migrated.push(name);
        ownerOff.add(name);
      },
    });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    plugin(
      join(f.builtInDir, "working-words"),
      "oppi-working-words",
      facet("working-words", ["bi_words"]),
    );
    // Owner plugin overrides the built-in's `working-words` extension. Disabling the built-in
    // writes `"working-words"` to `disabled`, which must NOT carry over into `ownerOff`.
    plugin(
      join(f.agentDir, "plugins/custom-words"),
      "custom-words",
      facet("working-words", ["custom_words"]),
    );

    await f.host.load();
    expect(migrated).toEqual([]);
    expect(ownerOff.size).toBe(0);
    expect(f.installed()).toContain("working-words");
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "custom-words",
        source: "owner",
        extension: "working-words",
      }),
    );
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "oppi-working-words",
        source: "built-in",
        unloadedKind: "replaced",
      }),
    );

    // Reloading again still keeps the owner override loaded (does not migrate it on later loads).
    await f.host.reload();
    expect(migrated).toEqual([]);
    expect(ownerOff.size).toBe(0);
    expect(f.installed()).toContain("working-words");
  });

  it("imports no owner plugin in safe mode, but still loads the built-ins", async () => {
    const held: { reason?: string } = { reason: "safe mode for the test" };
    const f = fixture({ builtIns: ["./core", "./sql"], required: ["core"], held });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    plugin(join(f.builtInDir, "sql"), "oppi-sql", facet("sql", ["sqlite_query"]));
    const marker = join(f.agentDir, "side.marker");
    write(join(f.agentDir, "plugins/side.server.ts"), markedFacet("side", "side_tool", marker));
    plugin(join(f.agentDir, "plugins/dir-plugin"), "dir-plugin", facet("dir", ["dir_tool"]));
    const report = await f.host.load();

    expect(f.installed()).toEqual(["coding-tools", "core", "sql", "codemode"]);
    expect(existsSync(marker)).toBe(false);
    expect(report.skipped.map((issue) => issue.message).sort()).toEqual([
      '"dir-plugin" is not loaded: safe mode for the test',
      '"side" is not loaded: safe mode for the test',
    ]);

    held.reason = undefined;
    await f.host.reload();
    expect(f.installed()).toEqual(expect.arrayContaining(["side", "dir"]));
    expect(existsSync(marker)).toBe(true);
  });

  it("loads an owner plugin's views, and refuses in words one that takes what is Oppi's or imports past oppi/v1", async () => {
    const f = fixture({ builtIns: ["./views"] });
    plugin(join(f.builtInDir, "views"), "views", viewFacet("board"));
    const owned = (name: string, source: string, manifest: object = {}) =>
      plugin(join(f.agentDir, "plugins", name), name, source, manifest);
    // Specifiers in comments, strings, templates and a regular expression are no imports, and a
    // type-only import loads nothing. A package its package.json depends on is its own.
    owned(
      "fine",
      viewFacet(
        "fine.view",
        "sidebar({ order: 2 })",
        [
          'import { join } from "node:path";',
          'import { readFileSync } from "fs";',
          'import { helper } from "./lib/helper.ts";',
          'import { answer } from "@acme/duck/answer.js";',
          'import type { Context } from "@earendil-works/chord";',
          'export type { JsonValue } from "@earendil-works/chord/json";',
          '// import chord from "@earendil-works/chord";',
          '/* export * from "lodash"; */',
          "const quoted = 'require(\"lodash\")';",
          'const templated = `import x from "lodash" ${quoted.length} ${`from "chord"`}`;',
          'const pattern = /from "lodash"[/\']/;',
          "void [join, readFileSync, helper, answer, templated, pattern];",
        ].join("\n"),
      ),
      { dependencies: { "@acme/duck": "1.0.0" } },
    );
    write(join(f.agentDir, "plugins/fine/lib/helper.ts"), "export const helper = 1;\n");
    const duck = join(f.agentDir, "plugins/fine/node_modules/@acme/duck");
    write(join(duck, "package.json"), JSON.stringify({ name: "@acme/duck", version: "1.0.0" }));
    write(join(duck, "answer.js"), "exports.answer = 42;\n");
    owned("taken", viewFacet("board"));
    owned("reserved", viewFacet("oppi.usage"));
    owned("menu", viewFacet("my.menu", "serverMenu({ order: 1 })"));
    owned("place", viewFacet("my.pinned", 'appPlace("pinned")'));
    owned("switched", viewFacet("my.switched", 'sidebar({ order: 1, feature: "mcp" })'));
    owned(
      "upstream",
      viewFacet(
        "upstream.view",
        undefined,
        [
          "globalThis.upstreamRan = true;",
          'import { defineFacet } from "@earendil-works/chord";',
          'import pad from "left-pad";',
          'export { other } from "../fine/lib/helper.ts";',
          "void [defineFacet, pad];",
        ].join("\n"),
      ),
      // Declared or not, an @earendil-works package comes only through oppi/v1.
      { dependencies: { "@earendil-works/chord": "1.7.0" } },
    );

    const report = await f.host.load();

    const errors = Object.fromEntries(report.errors.map((issue) => [issue.plugin, issue.message]));
    expect(errors).toEqual({
      taken: 'View "board": its id is taken by plugin "views"',
      reserved: 'View "oppi.usage": ids that start with "oppi." are Oppi\'s own',
      menu: 'View "my.menu": only Oppi\'s built-in plugins add views to the server menu',
      place: 'View "my.pinned": only Oppi\'s built-in plugins give an app place its screen',
      switched: 'View "my.switched": only Oppi\'s built-in plugins name a feature switch',
      upstream:
        'server.ts imports "@earendil-works/chord", "left-pad", "../fine/lib/helper.ts": a plugin\'s server.ts imports only oppi/v1, oppi/v1/schema, Node\'s own modules, its own files and the packages its package.json depends on (never an @earendil-works one)',
    });
    // Refused before it ran.
    expect((globalThis as { upstreamRan?: boolean }).upstreamRan).toBeUndefined();
    expect(
      f.host
        .views()
        .views()
        .map((hosted) => `${hosted.plugin}:${hosted.view.id}`),
    ).toEqual(["@oppi/core:oppi.chat", "views:board", "fine:fine.view"]);
    expect(f.host.listings(() => true)).toContainEqual(
      expect.objectContaining({
        name: "taken",
        source: "owner",
        loadError: 'View "board": its id is taken by plugin "views"',
      }),
    );

    // A view id an owner plugin loaded first holds is a newcomer's load error too.
    owned("aaa", viewFacet("fine.view"));
    const second = await f.host.reload();
    expect(second.errors).toContainEqual(
      expect.objectContaining({
        plugin: "aaa",
        message: 'View "fine.view": its id is taken by plugin "fine"',
      }),
    );
  });

  it("serves host-owned extensions after the plugins and wakes the reader when they change", async () => {
    const f = fixture({ builtIns: ["./core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    await f.host.load();
    let wakes = 0;
    const stop = f.host.registry().subscribe(() => wakes++);
    const mcp = defineExtension({ name: "oppi.mcp/s1" });

    f.host.install(mcp);
    expect(f.installed().at(-1)).toBe("oppi.mcp/s1");
    f.host.uninstall(mcp);
    expect(f.installed()).not.toContain("oppi.mcp/s1");
    expect(wakes).toBe(2);
    stop();
  });

  it("loads plugin slash commands, refuses reserved built-in names, and rejects duplicate command names", async () => {
    const commandFacet = (extension: string, commandName: string) =>
      [
        'import { defineCommand, defineExtension, definePlugin } from "oppi/v1";',
        `const cmd = defineCommand({ name: ${JSON.stringify(commandName)}, description: "Run it", prompt: (args) => args || "go" });`,
        `export default definePlugin({ extension: defineExtension({ name: ${JSON.stringify(extension)}, commands: [cmd] }) });`,
      ].join("\n");

    const f = fixture({ builtIns: ["./core"], required: ["core"] });
    plugin(join(f.builtInDir, "core"), "core", facet("core", []));
    plugin(join(f.agentDir, "plugins/good"), "good", commandFacet("good", "ship"));
    plugin(join(f.agentDir, "plugins/zed"), "zed", commandFacet("zed", "ship"));
    plugin(
      join(f.agentDir, "plugins/bad-reload"),
      "bad-reload",
      commandFacet("bad-reload", "reload"),
    );
    plugin(
      join(f.agentDir, "plugins/bad-compact"),
      "bad-compact",
      commandFacet("bad-compact", "compact"),
    );
    plugin(join(f.agentDir, "plugins/bad-share"), "bad-share", commandFacet("bad-share", "share"));
    plugin(
      join(f.agentDir, "plugins/bad-skill"),
      "bad-skill",
      commandFacet("bad-skill", "skill:release-notes"),
    );

    const report = await f.host.load();
    const errors = Object.fromEntries(report.errors.map((issue) => [issue.plugin, issue.message]));

    expect(f.installed()).toContain("good");
    expect(f.installed()).not.toContain("zed");
    expect(f.installed()).not.toContain("bad-reload");
    expect(f.installed()).not.toContain("bad-compact");
    expect(f.installed()).not.toContain("bad-share");
    expect(f.installed()).not.toContain("bad-skill");
    expect(errors).toEqual({
      zed: 'Command "ship" is taken by plugin "good"',
      "bad-reload": 'Plugin command "reload" is reserved for a built-in slash command',
      "bad-compact": 'Plugin command "compact" is reserved for a built-in slash command',
      "bad-share": 'Plugin command "share" is reserved for a built-in slash command',
      "bad-skill":
        'Plugin command "skill:release-notes": a name is lowercase letters, digits and "-", starting with a letter',
    });
  });
});
