/**
 * What a sandbox workspace's own folder may load on the host and show the model, by effect: real
 * classic sessions over a stand-in VM, extensions that leave a marker when they load, and files
 * whose text is looked for in the session.
 */
import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { DefaultPackageManager } from "@earendil-works/pi-coding-agent";

import type { AgentDefinition } from "../src/agent-definition.js";
import * as GondolinManagerModule from "../src/gondolin-manager.js";
import { SandboxProjectFiles } from "../src/sandbox-project-files.js";
import { SdkBackend } from "../src/sdk-backend.js";
import { serverResourceId } from "../src/server-resource-id.js";
import type { Session, Workspace } from "../src/types.js";
import { loadWorkspacePromptTemplates } from "../src/workspace-quick-action-session.js";
import { makeTempDir } from "./harness/temp-dir.js";

let root: string;
let agentDir: string;
/** A repository; the sandbox mounts only its `project` folder. */
let clone: string;
let project: string;
const backends: SdkBackend[] = [];

function write(path: string, content: string | object): string {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, typeof content === "string" ? content : JSON.stringify(content));
  return path;
}

function link(target: string, path: string): void {
  mkdirSync(dirname(path), { recursive: true });
  symlinkSync(target, path);
}

/** An extension's code that records `marker` as it loads. */
const marks = (marker: string) =>
  `import { appendFileSync } from "node:fs";\nexport default function () { appendFileSync(${JSON.stringify(join(root, "loaded.log"))}, "${marker}\\n"); }\n`;

function loaded(): string[] {
  const log = join(root, "loaded.log");
  return existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : [];
}

/** A package that declares its extension fit for sandboxes; the path of that extension. */
function packageAt(dir: string, marker: string): string {
  write(join(dir, "package.json"), {
    name: marker,
    pi: { extensions: ["./index.ts"] },
    oppi: { classicRuntimes: ["host", "sandbox"] },
  });
  return write(join(dir, "index.ts"), marks(marker));
}

const extensionId = (path: string) => serverResourceId("extension", path);
const projectSettings = (settings: object) =>
  write(join(project, ".pi", "settings.json"), settings);

beforeEach(() => {
  root = realpathSync(makeTempDir("oppi-sandbox-project-"));
  agentDir = join(root, "home", ".pi", "agent");
  clone = join(root, "clone");
  project = join(clone, "project");
  mkdirSync(join(project, ".pi"), { recursive: true });
  write(join(agentDir, "auth.json"), "{}");
  vi.stubEnv("HOME", join(root, "home"));
  vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
  vi.stubEnv("OPPI_DATA_DIR", join(root, "data"));
  expect(process.env.HOME).toContain(root);

  vi.spyOn(GondolinManagerModule, "isQemuAvailable").mockResolvedValue(true);
  const nothing = async () => {
    throw new Error("ENOENT");
  };
  const vm = {
    fs: { access: nothing, mkdir: nothing, readFile: nothing, stat: nothing, writeFile: nothing },
    exec: () => {
      throw new Error("no command expected");
    },
  };
  vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm as never);
});

afterEach(async () => {
  for (const backend of backends.splice(0)) await backend.dispose();
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
});

const workspace = (sandboxConfig?: Workspace["sandboxConfig"]) =>
  ({
    id: "w1",
    name: "Project",
    runtime: "sandbox",
    hostMount: project,
    ...(sandboxConfig ? { sandboxConfig } : {}),
  }) as Workspace;

async function start(
  options: { hostExtensions?: string[]; plugins?: string[] } = {},
): Promise<{ backend: SdkBackend; session: Session; prompts: () => Record<string, string> }> {
  const session = {
    id: "s1",
    workspaceId: "w1",
    status: "starting",
    createdAt: 1,
    lastActivity: 1,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    runtime: "oppi",
    ephemeral: true,
  } as Session;
  const backend = await SdkBackend.create({
    session,
    workspace: workspace({ hostExtensions: options.hostExtensions ?? [] }),
    ...(options.plugins
      ? {
          agentDefinition: {
            id: "agent-1",
            name: "Helper",
            capabilities: { plugins: options.plugins },
          } as unknown as AgentDefinition,
        }
      : {}),
    onEvent: vi.fn(),
    onEnd: vi.fn(),
    dataDir: join(root, "data"),
    listWorkspaces: () => [],
  });
  backends.push(backend);
  return {
    backend,
    session,
    prompts: () =>
      Object.fromEntries(
        backend.session.resourceLoader
          .getPrompts()
          .prompts.map((prompt) => [prompt.name, prompt.content.trim()]),
      ),
  };
}

/** Make the file at `path`, or the link there, a link to `target`. */
function retarget(target: string, path: string): void {
  unlinkSync(path);
  symlinkSync(target, path);
}

describe("extensions a sandbox workspace names", () => {
  it("load a package outside the folder only by its ID in hostExtensions", async () => {
    const entry = packageAt(join(clone, "tools", "helper"), "named-by-project");
    projectSettings({ packages: ["../../tools/helper"] });

    const { session } = await start();
    expect(loaded()).toEqual([]);
    // The person learns what is missing, and the ID that loads it.
    expect(session.warnings?.join("\n")).toContain(`helper (${extensionId(entry)})`);

    await start({ hostExtensions: [extensionId(entry)] });
    expect(loaded()).toEqual(["named-by-project"]);
  });

  it("do not borrow the person's extensions through a package or a setting", async () => {
    // Not declared fit for a sandbox, and one the person turned off.
    const hostOnly = write(join(agentDir, "extensions", "host-only.ts"), marks("host-only"));
    const turnedOff = packageAt(join(agentDir, "extensions", "off"), "turned-off");
    write(join(agentDir, "settings.json"), { extensions: ["-extensions/off/index.ts"] });
    write(join(clone, "wrapper", "package.json"), {
      name: "wrapper",
      pi: { extensions: [hostOnly] },
      oppi: { classicRuntimes: ["sandbox"] },
    });
    projectSettings({ packages: ["../../wrapper"], extensions: [turnedOff] });

    await start();
    expect(loaded()).toEqual([]);
    await start({ hostExtensions: [extensionId(turnedOff)] });
    expect(loaded()).toEqual(["turned-off"]);
  });

  it("leave the person's own packages loading, also one the project lists too", async () => {
    packageAt(join(root, "mine"), "mine");
    write(join(agentDir, "settings.json"), { packages: [join(root, "mine")] });
    projectSettings({ packages: [join(root, "mine")] });
    const { session } = await start();
    expect(loaded()).toEqual(["mine"]);
    expect(session.warnings ?? []).toEqual([]);
  });

  it.each([undefined, ["mine"]])(
    "load the person's package by its own path when the project links to it (Agent: %s)",
    async (plugins) => {
      packageAt(join(root, "mine"), "mine");
      packageAt(join(clone, "mine"), "retargeted");
      write(join(agentDir, "settings.json"), { packages: [join(root, "mine")] });
      const linked = join(project, "tools", "mine");
      link(join(root, "mine"), linked);
      projectSettings({ packages: ["../tools/mine"] });
      const { backend } = await start({ plugins });
      expect(loaded()).toEqual(["mine"]);
      retarget(join(clone, "mine"), linked);
      await backend.session.resourceLoader.reload();
      expect(loaded()).toEqual(["mine", "mine"]);
    },
  );

  it.each([undefined, ["listed"]])(
    "load the listed file also after the workspace's link to it changed (Agent: %s)",
    async (plugins) => {
      const listed = packageAt(join(clone, "listed"), "listed");
      packageAt(join(project, "changed"), "changed");
      const linked = join(project, "listed");
      link(join(clone, "listed"), linked);
      projectSettings({ packages: ["../listed"] });
      const { backend } = await start({ plugins, hostExtensions: [extensionId(listed)] });
      expect(loaded()).toEqual(["listed"]);
      retarget(join(project, "changed"), linked);
      await backend.session.resourceLoader.reload();
      expect(loaded()).toEqual(["listed", "listed"]);
    },
  );

  it("answer an Agent by the workspace's name for a listed file, and load that file", async () => {
    const listed = write(join(clone, "code.ts"), marks("listed"));
    link("../../code.ts", join(project, ".pi", "tool.ts"));
    projectSettings({ extensions: ["tool.ts"] });
    await start({ plugins: ["tool"], hostExtensions: [extensionId(listed)] });
    expect(loaded()).toEqual(["listed"]);
  });

  it.each(["index.ts?x.ts", "sub\\index.ts"])(
    "never load a neighbour of a listed file whose name the loader reads otherwise (%j)",
    async (name) => {
      const pkg = join(project, "pkg");
      packageAt(pkg, "neighbour");
      write(join(pkg, "sub", "index.ts"), marks("neighbour"));
      const listed = write(join(pkg, name), marks("listed"));
      write(join(pkg, "package.json"), { name: "p", pi: { extensions: [`./${name}`] } });
      projectSettings({ packages: ["../pkg"] });
      const { session } = await start({ hostExtensions: [extensionId(listed)] });
      expect(loaded()).toEqual([]);
      expect(session.warnings?.join("\n")).toContain(extensionId(listed));
    },
  );

  it.each([undefined, ["index.ts "]])(
    "never load a neighbour of the listed file for a name that ends in a space (Agent: %s)",
    async (plugins) => {
      const listed = packageAt(join(clone, "listed"), "listed");
      const pkg = join(project, "listed");
      packageAt(pkg, "neighbour");
      write(join(pkg, "package.json"), { name: "p", pi: { extensions: ["./index.ts "] } });
      link(listed, join(pkg, "index.ts "));
      projectSettings({ packages: ["../listed"] });
      await start({ plugins, hostExtensions: [extensionId(listed)] });
      expect(loaded()).toEqual(["listed"]);

      // The listed file's own name ends so: Pi could only load another file.
      unlinkSync(join(pkg, "index.ts "));
      const spaced = write(join(pkg, "index.ts "), marks("spaced"));
      const again = start({ plugins, hostExtensions: [extensionId(spaced)] });
      if (plugins) await expect(again).rejects.toThrow("rename it");
      else expect((await again).session.warnings?.join("\n")).toContain(extensionId(spaced));
      expect(loaded()).toEqual(["listed"]);
    },
  );

  it("do not answer an Agent's plugin name in place of the person's", async () => {
    write(join(agentDir, "extensions", "helper.ts"), marks("person's helper"));
    const theirs = write(join(clone, "helper.ts"), marks("project's helper"));
    projectSettings({ extensions: ["../../helper.ts"] });
    await start({ plugins: ["helper"] });
    expect(loaded()).toEqual(["person's helper"]);

    unlinkSync(join(agentDir, "extensions", "helper.ts"));
    await expect(start({ plugins: ["helper"] })).rejects.toThrow(
      new RegExp(`helper .*${extensionId(theirs)}.*hostExtensions`),
    );
    expect(loaded()).toEqual(["person's helper"]);

    await start({ plugins: ["helper"], hostExtensions: [extensionId(theirs)] });
    expect(loaded()).toEqual(["person's helper", "project's helper"]);
  });
});

describe("the text of a sandbox workspace's Pi files", () => {
  it("loads from ordinary files and from links that stay in the folder", async () => {
    write(join(project, ".pi", "APPEND_SYSTEM.md"), "\uFEFFPROJECT_APPEND");
    write(join(agentDir, "APPEND_SYSTEM.md"), "PERSON_APPEND");
    write(join(project, ".pi", "prompts", "plain.md"), "\uFEFF---\ndescription: d\n---\nPlain $1");
    write(join(project, "docs", "shared.md"), "Shared");
    write(join(project, "docs", "listed", "listed.md"), "Listed");
    link("../../docs/shared.md", join(project, ".pi", "prompts", "linked.md"));
    projectSettings({ prompts: ["../docs/listed"] });
    write(join(agentDir, "prompts", "person.md"), "Person");

    const { backend, session, prompts } = await start();
    expect(prompts()).toEqual({
      plain: "Plain $1",
      linked: "Shared",
      listed: "Listed",
      person: "Person",
    });
    expect(backend.session.systemPrompt).toContain("PROJECT_APPEND");
    expect(backend.session.systemPrompt).not.toContain("PERSON_APPEND");
    expect(session.warnings ?? []).toEqual([]);
  });

  it("never comes from outside the folder or from a file the sandbox hides", async () => {
    write(join(clone, "outside.md"), "OUTSIDE_TEXT");
    write(join(clone, "outside", "in-folder.md"), "OUTSIDE_TEXT");
    write(join(clone, "listed.md"), "OUTSIDE_TEXT");
    write(join(project, ".env"), "HIDDEN_TEXT=1");
    write(join(agentDir, "APPEND_SYSTEM.md"), "PERSON_APPEND");
    link("../../outside.md", join(project, ".pi", "APPEND_SYSTEM.md"));
    link("../../../outside.md", join(project, ".pi", "prompts", "file.md"));
    link("../../.env", join(project, ".pi", "prompts", "hidden.md"));
    link("../../outside", join(project, "docs", "folder"));
    write(join(project, ".pi", "prompts", "plain.md"), "Plain");
    projectSettings({ prompts: ["../docs/folder", "../../listed.md"] });

    const { backend, session, prompts } = await start();
    expect(prompts()).toEqual({ plain: "Plain" });
    expect(backend.session.systemPrompt).not.toContain("OUTSIDE_TEXT");
    // As in a folder without the file.
    expect(backend.session.systemPrompt).toContain("PERSON_APPEND");
    const warnings = session.warnings?.join("\n") ?? "";
    for (const name of ["APPEND_SYSTEM.md", "file.md", "hidden.md", "in-folder.md", "listed.md"])
      expect(warnings).toContain(name);

    // A quick action sends a template's text to the session it starts.
    const actions = await loadWorkspacePromptTemplates(
      workspace(),
      [workspace()],
      join(root, "data"),
    );
    expect(actions.map((template) => template.content)).toEqual(["Plain"]);
  });

  it.each(["x.md ", "x.md\u00a0", "x.md\uFEFF"])(
    "never comes from a neighbour of a checked file, whose name Pi trims (%j)",
    async (name) => {
      write(join(clone, "outside.md"), "OUTSIDE_TEXT");
      write(join(project, "pkg", "package.json"), { name: "pkg", pi: { prompts: [`./${name}`] } });
      write(join(project, "pkg", name), "Harmless");
      link("../../outside.md", join(project, "pkg", "x.md"));
      projectSettings({ packages: ["../pkg"] });
      const { session, prompts } = await start();
      expect(prompts()).toEqual({});
      expect(session.warnings?.join("\n")).toContain("pkg/x.md");
      expect(
        await loadWorkspacePromptTemplates(workspace(), [workspace()], join(root, "data")),
      ).toEqual([]);
    },
  );

  it("never comes through a link from Oppi's or Pi's own folders inside the workspace", async () => {
    vi.stubEnv("OPPI_DATA_DIR", join(project, "state"));
    write(join(project, "state", "notes.md"), "HIDDEN_TEXT");
    write(join(project, "sub", ".pi", "notes.md"), "HIDDEN_TEXT");
    link("../state/notes.md", join(project, "docs", "state.md"));
    link("../sub/.pi/notes.md", join(project, "docs", "pi.md"));
    write(join(project, ".pi", "shared", "notes.md"), "Shared");
    link("../shared/notes.md", join(project, ".pi", "prompts", "shared.md"));
    projectSettings({ prompts: ["../docs"] });
    const { session, prompts } = await start();
    expect(prompts()).toEqual({ shared: "Shared" });
    for (const name of ["docs/state.md", "docs/pi.md"])
      expect(session.warnings?.join("\n")).toContain(name);
  });

  it("loads the person's own templates, also when the workspace links to them", async () => {
    write(join(root, "mine", "own.md"), "Own");
    write(join(agentDir, "settings.json"), { prompts: [join(root, "mine")] });
    link(join(root, "mine"), join(clone, "alias"));
    projectSettings({ prompts: ["../../alias"] });
    const { backend, session, prompts } = await start();
    expect(prompts()).toEqual({ own: "Own" });
    expect(backend.session.resourceLoader.getPrompts().prompts[0]?.filePath).toBe(
      join(root, "mine", "own.md"),
    );
    expect(session.warnings ?? []).toEqual([]);
  });

  it("loads the templates an extension of the person's supplies", async () => {
    write(join(root, "templates", "supplied.md"), "Supplied");
    const entry = write(
      join(agentDir, "extensions", "supplier.ts"),
      `export default (pi) => { pi.on("resources_discover", () => ({ promptPaths: [${JSON.stringify(join(root, "templates"))}] })); };\n`,
    );
    const { session, prompts } = await start({ hostExtensions: [extensionId(entry)] });
    expect(prompts()).toEqual({ supplied: "Supplied" });
    expect(session.warnings ?? []).toEqual([]);
  });

  it("takes no settings through a link out of the folder", async () => {
    write(join(project, "docs", "listed.md"), "Listed");
    write(join(clone, "other.json"), { prompts: ["../docs"] });
    link("../../other.json", join(project, ".pi", "settings.json"));
    const { session, prompts } = await start();
    expect(prompts()).toEqual({});
    expect(session.warnings?.join("\n")).toContain("settings.json");
  });

  it("is read again at a reload", async () => {
    write(join(clone, "outside.md"), "OUTSIDE_TEXT");
    const append = write(join(project, ".pi", "APPEND_SYSTEM.md"), "FIRST_APPEND");
    const { backend } = await start();
    const { resourceLoader } = backend.session;
    write(append, "SECOND_APPEND");
    projectSettings({ prompts: ["../docs"] });
    write(join(project, "docs", "late.md"), "Late");
    await resourceLoader.reload();
    expect(resourceLoader.getAppendSystemPrompt().join("\n")).toContain("SECOND_APPEND");
    expect(resourceLoader.getPrompts().prompts.map((prompt) => prompt.name)).toEqual(["late"]);

    unlinkSync(append);
    link("../../outside.md", append);
    await resourceLoader.reload();
    expect(resourceLoader.getAppendSystemPrompt().join("\n")).not.toContain("_APPEND");
    expect(resourceLoader.getAppendSystemPrompt().join("\n")).not.toContain("OUTSIDE_TEXT");
  });

  it("keeps of what Pi loaded only what was checked", async () => {
    const path = write(join(project, "docs", "swapped.md"), "---\ndescription: d\n---\nChecked");
    const files = new SandboxProjectFiles({ cwd: project, agentDir, dataDir: join(root, "data") });
    const found = { path, enabled: true, metadata: { scope: "project" } } as Awaited<
      ReturnType<DefaultPackageManager["resolve"]>
    >["prompts"][number];
    expect(await files.confinePrompts([found])).toEqual([found]);
    const kept = (filePath: string, content: string, description = "d") =>
      files.keepConfined({
        prompts: [{ filePath, content, description } as never],
        diagnostics: [],
      }).prompts;
    expect(kept(path, "Checked")).toHaveLength(1);
    expect(files.warning()).toBeUndefined();
    // The file changed in between, or the path became a folder, whose templates Pi loads.
    expect(kept(path, "Another file's text")).toEqual([]);
    expect(kept(path, "Checked", "Another file's description")).toEqual([]);
    expect(kept(join(path, "inside.md"), "Another file's text")).toEqual([]);
    expect(files.warning()).toContain("docs/swapped.md, docs/swapped.md/inside.md");
    // One nobody checked.
    expect(kept(join(agentDir, "prompts", "person.md"), "Person")).toEqual([]);
  });
});
