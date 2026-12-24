import { cpSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { DurableHarness } from "../src/durable-harness.js";
import { BUILT_IN_PLUGINS_DIR } from "../src/durable-plugin-catalog.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";

// The first durable runtime in a worker imports every built-in plugin and what they share; boot
// that once here, on its own budget, instead of inside the first test.
beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

/** A copy of Oppi's built-in plugins, with the shared code `subagents` imports beside it as in a build. */
function copyBuiltIns(dir: string): string {
  const bundled = join(dir, "plugins");
  cpSync(BUILT_IN_PLUGINS_DIR, bundled, { recursive: true, dereference: true });
  cpSync(join(BUILT_IN_PLUGINS_DIR, "../src/shared"), join(dir, "src/shared"), { recursive: true });
  return bundled;
}

const runtimes: DurableHarness[] = [];
const dirs: string[] = [];
afterEach(async () => {
  await Promise.all(runtimes.splice(0).map((runtime) => runtime.closeAll()));
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe("built-in plugins", () => {
  // The runtime boots from a fresh copy of the built-ins, so it imports every plugin again from
  // a new path (the shared boot above cannot warm that): that plugin-host boot, not the reload,
  // is most of this test, and a busy host stretches it past the default budget.
  it(
    "reloads a built-in in place, and keeps its running code when the reload fails",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "oppi-durable-builtin-reload-"));
      dirs.push(dir);
      // A copy, so one can change under the runtime.
      const bundled = copyBuiltIns(dir);
      const entry = join(bundled, "notify", "server.ts");
      const original = readFileSync(entry, "utf8");

      const runtime = new DurableHarness(join(dir, "data"), bundled);
      runtimes.push(runtime);
      const { registry } = await runtime.ensureShared();
      const installed = () =>
        registry
          .snapshot()
          .installed()
          .map((extension) => extension.name);
      const order = installed();
      const host = await runtime.openHost("reload", { cwd: dir });
      const { harness } = await host.open();
      const conversation = await harness.createConversation(
        { ownership: { kind: "ownerless" }, agent: { extensions: runtime.builtInsFor("host") } },
        context,
      );
      const sections = async () =>
        (await conversation.agent(context)).sections.map((section) => section.key);
      expect(await sections()).not.toContain("reload_probe");

      writeFileSync(
        entry,
        original.replace("sections: [", 'sections: [section("reload_probe", () => "v2"),'),
      );
      const reloaded = await runtime.reloadExtensions();
      expect(reloaded.errors).toEqual([]);
      expect(reloaded.loaded).toContainEqual(
        expect.objectContaining({ name: "oppi-notify", builtIn: true }),
      );
      // Replaced under its name: the next resolution uses the new code, in the same place.
      expect(await sections()).toContain("reload_probe");
      expect(installed()).toEqual(order);

      writeFileSync(entry, "export default {\n");
      const broken = await runtime.reloadExtensions();
      expect(broken.errors).toEqual([
        expect.objectContaining({ plugin: "oppi-notify", entry: realpathSync(entry) }),
      ]);
      expect(broken.kept).toEqual([
        expect.objectContaining({ name: "oppi-notify", builtIn: true }),
      ]);
      expect(await sections()).toContain("reload_probe");
      expect(installed()).toEqual(order);
    },
    DURABLE_BOOT_TIMEOUT_MS,
  );

  it(
    "refuses to open the runtime when a core built-in fails its first load, and opens without a feature one",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "oppi-durable-builtin-broken-"));
      dirs.push(dir);
      const bundled = copyBuiltIns(dir);
      writeFileSync(join(bundled, "file-tools", "server.ts"), "export default 42;\n");
      const runtime = new DurableHarness(join(dir, "data"), bundled);
      runtimes.push(runtime);
      await expect(runtime.ensureShared()).rejects.toThrow(
        /built-in plugins failed to load: oppi-file-tools .*The default export must be definePlugin/,
      );

      // `subagent` is a feature: the runtime opens without it, and nothing offers the tool.
      cpSync(BUILT_IN_PLUGINS_DIR, bundled, { recursive: true, dereference: true });
      writeFileSync(join(bundled, "subagents", "server.ts"), "export default 42;\n");
      const feature = new DurableHarness(join(dir, "data-feature"), bundled);
      runtimes.push(feature);
      await feature.ensureShared();
      expect(feature.sessionsExtension).toBeUndefined();
      expect(feature.listPlugins().plugins).toContainEqual(
        expect.objectContaining({ name: "subagents", loadError: expect.any(String) }),
      );
    },
    DURABLE_BOOT_TIMEOUT_MS,
  );
});
