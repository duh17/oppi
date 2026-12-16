import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const script = join(dirname(fileURLToPath(import.meta.url)), "generate-project.sh");

describe("generate-project.sh", () => {
  const temps: string[] = [];
  afterEach(() => {
    for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
  });

  /** A checkout with the real script, a fake xcodegen that writes a project, and tracked pins. */
  function checkout(fakeVersion = "2.46.0") {
    const root = mkdtempSync(join(tmpdir(), "oppi-generate-project-"));
    temps.push(root);
    const apple = join(root, "apple");
    mkdirSync(join(apple, "scripts"), { recursive: true });
    copyFileSync(script, join(apple, "scripts", "generate-project.sh"));
    writeFileSync(join(apple, "scripts", "xcodegen-version.txt"), "2.46.0\n");
    writeFileSync(
      join(apple, "project.yml"),
      "name: Oppi\npackages:\n  YuwpKit:\n    url: https://github.com/duh17/yuwp-kit\n    exactVersion: \"0.1.0\"\n  Other:\n    path: Packages/Other\n",
    );
    writeFileSync(join(apple, "Package.resolved"), "pins-v1\n");
    const bin = join(root, "bin");
    mkdirSync(bin);
    writeFileSync(
      join(bin, "xcodegen"),
      `#!/bin/bash
if [[ "$1" == "--version" ]]; then echo "Version: ${fakeVersion}"; exit 0; fi
echo "$*" >> "${root}/xcodegen.calls"
while [[ $# -gt 0 ]]; do [[ "$1" == --spec ]] && cp "$2" "${root}/spec.used"; shift; done
mkdir -p "${apple}/Oppi.xcodeproj"
echo generated > "${apple}/Oppi.xcodeproj/project.pbxproj"
`,
      { mode: 0o755 },
    );
    const run = (env: Record<string, string> = {}) =>
      spawnSync("/bin/bash", [join(apple, "scripts", "generate-project.sh")], {
        encoding: "utf8",
        env: { ...process.env, YUWPKIT_PATH: "", PATH: `${bin}:/usr/bin:/bin`, ...env },
      });
    const tracked = join(apple, "Package.resolved");
    const copy = join(apple, "Oppi.xcodeproj", "project.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved");
    return { root, apple, run, tracked, copy };
  }

  test("another xcodegen version fails naming both versions, before generating anything", () => {
    const fx = checkout("2.45.1");
    const result = fx.run();
    expect(result.status).toBe(1);
    expect(result.stderr).toContain("xcodegen 2.45.1");
    expect(result.stderr).toContain("pins 2.46.0");
    expect(existsSync(join(fx.root, "xcodegen.calls"))).toBe(false);
    expect(existsSync(fx.copy)).toBe(false);
  });

  test("a fresh checkout gets the project and the tracked pins copied in", () => {
    const fx = checkout();
    const result = fx.run();
    expect(result.status).toBe(0);
    expect(readFileSync(join(fx.apple, "Oppi.xcodeproj", "project.pbxproj"), "utf8")).toBe("generated\n");
    expect(readFileSync(fx.copy, "utf8")).toBe("pins-v1\n");
  });

  test("pins that package resolution changed in the project are copied back to the tracked file", () => {
    const fx = checkout();
    expect(fx.run().status).toBe(0);
    writeFileSync(fx.copy, "pins-resolved\n");
    const result = fx.run();
    expect(result.status).toBe(0);
    expect(result.stderr).toContain("copied them to clients/apple/Package.resolved");
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-resolved\n");
    expect(readFileSync(fx.copy, "utf8")).toBe("pins-resolved\n");
    // Copied back once: the next run leaves both alone.
    const again = fx.run();
    expect(again.stderr).toBe("");
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-resolved\n");
  });

  test("new tracked pins (a pull or branch switch) replace the project's copy, not the other way round", () => {
    const fx = checkout();
    expect(fx.run().status).toBe(0);
    writeFileSync(fx.tracked, "pins-v2\n");
    expect(fx.run().status).toBe(0);
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-v2\n");
    expect(readFileSync(fx.copy, "utf8")).toBe("pins-v2\n");
  });

  test("YUWPKIT_PATH builds against the local kit and never writes its pins back", () => {
    const fx = checkout();
    const kit = join(fx.root, "yuwp-kit");
    mkdirSync(kit);
    writeFileSync(join(kit, "Package.swift"), "");
    expect(fx.run().status).toBe(0);

    expect(fx.run({ YUWPKIT_PATH: kit }).status).toBe(0);
    expect(readFileSync(join(fx.root, "spec.used"), "utf8")).toBe(
      `name: Oppi\npackages:\n  YuwpKit:\n    path: "${kit}"\n  Other:\n    path: Packages/Other\n`,
    );
    // Resolution against the local kit rewrites the project's pins; they stay out of the tracked file.
    writeFileSync(fx.copy, "pins-local\n");
    const local = fx.run({ YUWPKIT_PATH: kit });
    expect(local.status).toBe(0);
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-v1\n");

    // Back on the tagged URL, the tracked pins replace the local ones.
    writeFileSync(fx.copy, "pins-local\n");
    const tagged = fx.run();
    expect(tagged.status).toBe(0);
    expect(tagged.stderr).toBe("");
    expect(readFileSync(join(fx.root, "spec.used"), "utf8")).toContain("url: https://github.com/duh17/yuwp-kit");
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-v1\n");
    expect(readFileSync(fx.copy, "utf8")).toBe("pins-v1\n");
  });

  test("pins changed on both sides fail and overwrite neither", () => {
    const fx = checkout();
    expect(fx.run().status).toBe(0);
    writeFileSync(fx.tracked, "pins-v2\n");
    writeFileSync(fx.copy, "pins-resolved\n");
    const result = fx.run();
    expect(result.status).toBe(1);
    expect(result.stderr).toContain("changed in both");
    expect(readFileSync(fx.tracked, "utf8")).toBe("pins-v2\n");
    expect(readFileSync(fx.copy, "utf8")).toBe("pins-resolved\n");
  });
});
