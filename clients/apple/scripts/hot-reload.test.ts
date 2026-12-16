import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, lstatSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ensureBuildLink } from "./build-root";
import { SUBPROCESS_TEST_TIMEOUT_MS } from "./sim-pool-test-support";

setDefaultTimeout(SUBPROCESS_TEST_TIMEOUT_MS);

describe("hot-reload build root", () => {
  const temps: string[] = [];
  afterEach(() => {
    for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
  });

  test("a fresh checkout's build links .build before writing, so a later simulator claim keeps its output", () => {
    const base = mkdtempSync(join(tmpdir(), "hot-reload-build-"));
    temps.push(base);
    const root = join(base, "checkout");
    const apple = join(root, "clients", "apple");
    const scripts = join(apple, "scripts");
    mkdirSync(join(apple, "Oppi"), { recursive: true });
    for (const dir of ["OppiCore", "Shared", "OppiDebugHarness"]) mkdirSync(join(apple, dir));
    cpSync(import.meta.dir, scripts, { recursive: true });
    writeFileSync(join(scripts, "generate-project.sh"), "#!/bin/bash\nexit 0\n");
    writeFileSync(join(scripts, "ensure-prebuilt-frameworks.sh"), "#!/bin/bash\nexit 0\n");
    writeFileSync(join(apple, "project.yml"), 'options:\n  deploymentTarget:\n    iOS: "18.0"\n');
    mkdirSync(join(root, "server", "scripts"), { recursive: true });
    writeFileSync(join(root, "server", "scripts", "ensure-installed-deps.mjs"), "");
    mkdirSync(join(root, "scripts"), { recursive: true });
    cpSync(join(import.meta.dir, "..", "..", "..", "scripts", "gate-report.ts"), join(root, "scripts", "gate-report.ts"));
    writeFileSync(join(root, "scripts", "heavy.sh"), "#!/bin/bash\nexit 0\n", { mode: 0o755 });
    const bin = join(base, "bin");
    mkdirSync(bin);
    writeFileSync(join(bin, "xcrun"), "#!/bin/bash\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(bin, "node"), "#!/bin/bash\nexit 0\n", { mode: 0o755 });
    const developerDir = join(base, "Xcode.app", "Contents", "Developer");
    mkdirSync(developerDir, { recursive: true });
    const buildRoot = join(base, "ram");
    mkdirSync(buildRoot);
    const env = {
      ...process.env,
      PATH: `${bin}:${process.env.PATH ?? ""}`,
      DEVELOPER_DIR: developerDir,
      OPPI_BUILD_ROOT: buildRoot,
    };

    expect(existsSync(join(apple, ".build"))).toBe(false);
    const result = spawnSync(process.execPath, [join(scripts, "hot-reload.ts"), "build"], { cwd: apple, encoding: "utf8", env });
    expect(result.status, result.stderr).toBe(0);

    const link = join(apple, ".build");
    expect(lstatSync(link).isSymbolicLink()).toBe(true);
    const folder = realpathSync(link);
    expect(folder.startsWith(`${realpathSync(buildRoot)}/`)).toBe(true);
    expect(existsSync(join(folder, "hot-reload", "commands.json"))).toBe(true);
    expect(existsSync(join(folder, "hot-reload", "sources.json"))).toBe(true);

    // sim-pool's loadConfig (the launch claim) calls the same function; the link and build output stay.
    expect(ensureBuildLink(apple, { OPPI_BUILD_ROOT: buildRoot })).toBe(folder);
    expect(lstatSync(link).isSymbolicLink()).toBe(true);
    expect(existsSync(join(link, "hot-reload", "commands.json"))).toBe(true);
  });
});
