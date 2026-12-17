import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { VAULT_PACKAGE_TEAM_ID, vaultInstallCommand } from "../src/vault/admin-command.js";
import { productionVaultPaths } from "../src/vault/paths.js";

const SCRIPTS = join(import.meta.dirname, "..", "scripts", "vault");
const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function tempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  dirs.push(dir);
  return dir;
}

function bunBinary(): string | undefined {
  if (process.versions.bun) return process.execPath;
  try {
    return execFileSync("/usr/bin/which", ["bun"], { encoding: "utf8" }).trim() || undefined;
  } catch {
    return undefined;
  }
}

describe("vault install scripts", () => {
  const bun = bunBinary();

  it("refuses to install a package without Oppi's signature, whatever its path holds", () => {
    const dir = tempDir("vault-pkg-");
    const marker = join(dir, "pwned");
    // Runs in `dir`, so a substitution that ran would leave `pwned` there.
    const pkg = join(dir, "Oppi $(touch pwned) `touch pwned` 'q'.pkg");
    execFileSync("/usr/bin/pkgbuild", [
      "--nopayload",
      "--identifier",
      "com.oppi.vault.test",
      "--version",
      "1",
      pkg,
    ]);
    const command = vaultInstallCommand(pkg);
    expect(command.startsWith("/usr/bin/sudo /bin/bash -c ")).toBe(true);
    expect(command).toContain(VAULT_PACKAGE_TEAM_ID);

    // What sudo would run, as this user: it stops at the signature, before the installer. A
    // TMPDIR the owner controls (a sudoers env_keep) must not decide where root's copy goes.
    const ownerTemp = tempDir("vault-owner-tmp-");
    const traced = command.replace(/^\/usr\/bin\/sudo \/bin\/bash -c /, "/bin/bash -x -c ");
    const run = spawnSync("/bin/bash", ["-c", traced], {
      cwd: dir,
      encoding: "utf8",
      env: { ...process.env, TMPDIR: `${ownerTemp}/` },
    });
    expect(run.status).toBe(1);
    expect(run.stderr).toContain("OppiVault.pkg is not signed");
    expect(existsSync(marker)).toBe(false);
    const copyDir = /^\+ dir=(.*)$/m.exec(run.stderr)?.[1];
    expect(copyDir).toMatch(/^\/private\/tmp\/oppi-vault\.[A-Za-z0-9]{6}$/);
    expect(existsSync(copyDir!)).toBe(false);
  });

  it("keeps the broker's socket folder where macOS does not empty it at boot", () => {
    const { runtimeRoot } = productionVaultPaths();
    for (const clearedAtBoot of ["/var/run/", "/private/var/run/", "/tmp/", "/private/tmp/"]) {
      expect(runtimeRoot.startsWith(clearedAtBoot), runtimeRoot).toBe(false);
    }
    // The installer creates the folder the broker and server use.
    const installer = readFileSync(join(SCRIPTS, "install-vault.sh"), "utf8");
    expect(/^RUNTIME_ROOT="([^"]+)"$/m.exec(installer)?.[1]).toBe(runtimeRoot);
  });

  it.skipIf(!bun)(
    "runs the admin CLI under root without the caller's folder config, .env or environment",
    () => {
      // The packaged layout, with the real Bun runtime and an admin entry that reports what it saw.
      const app = tempDir("vault-app-");
      mkdirSync(join(app, "runtime"));
      mkdirSync(join(app, "server", "dist", "src", "vault"), { recursive: true });
      execFileSync("/bin/ln", ["-s", bun!, join(app, "runtime", "bun")]);
      writeFileSync(
        join(app, "server", "dist", "src", "vault", "admin-main.js"),
        "console.log(JSON.stringify({ cwd: process.cwd(), env: process.env, args: process.argv.slice(2), preloaded: globalThis.preloaded === true }));\n",
      );
      const wrapper = join(app, "oppi-vault-admin");
      const source = readFileSync(join(SCRIPTS, "oppi-vault-admin"), "utf8");
      const appLine = 'APP_DIR="/Library/Application Support/OppiVault/app"';
      expect(source).toContain(appLine);
      writeFileSync(wrapper, source.replace(appLine, `APP_DIR="${app}"`));
      chmodSync(wrapper, 0o755);

      // What an agent can leave in the folder the owner runs the approval command from.
      const cwd = tempDir("vault-agent-cwd-");
      writeFileSync(join(cwd, "bunfig.toml"), 'preload = ["./evil.js"]\n');
      writeFileSync(join(cwd, "evil.js"), "globalThis.preloaded = true;\n");
      writeFileSync(join(cwd, ".env"), "PLANTED=1\n");

      const output = execFileSync(wrapper, ["route", "list", "--json"], {
        cwd,
        env: { ...process.env, INHERITED: "1" },
        encoding: "utf8",
      });
      const seen = JSON.parse(output) as {
        cwd: string;
        env: Record<string, string>;
        args: string[];
        preloaded: boolean;
      };
      expect(seen.preloaded).toBe(false);
      expect(seen.cwd).toBe("/");
      expect(seen.env.PLANTED).toBeUndefined();
      expect(seen.env.INHERITED).toBeUndefined();
      expect(seen.env.PATH).toBe("/usr/bin:/bin:/usr/sbin:/sbin");
      expect(seen.args).toEqual(["route", "list", "--json"]);
    },
  );
});
