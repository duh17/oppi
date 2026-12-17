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

  it("does not run otool at install time; the build recipe checks the bundled Bun", () => {
    const installer = readFileSync(join(SCRIPTS, "install-vault.sh"), "utf8");
    expect(installer).not.toContain("otool");
    const build = readFileSync(join(SCRIPTS, "build-vault-pkg.sh"), "utf8");
    expect(build).toContain("otool -L");
    expect(build).toContain("NON_SYSTEM_LIBS");
  });

  it("runs on a fresh Mac and reruns over a failed partial user without dscl -passwd", () => {
    const root = tempDir("vault-install-run-");
    const scripts = join(root, "scripts");
    const fakeBin = join(root, "bin");
    const fakeDs = join(root, "ds");
    const vault = join(root, "vault");
    mkdirSync(join(scripts, "payload", "runtime"), { recursive: true });
    mkdirSync(join(scripts, "payload", "server", "dist", "src", "vault"), { recursive: true });
    mkdirSync(join(scripts, "payload", "bin"), { recursive: true });
    mkdirSync(fakeBin);
    mkdirSync(join(fakeDs, "Users"), { recursive: true });
    mkdirSync(join(fakeDs, "Groups"), { recursive: true });
    mkdirSync(join(vault, "plist"), { recursive: true });
    writeFileSync(
      join(fakeDs, "Users", "testowner"),
      "NFSHomeDirectory: /tmp/fakehome\nUniqueID: 501\nPrimaryGroupID: 20\n",
    );
    // Payload shape the installer checks and copies.
    writeFileSync(
      join(scripts, "payload", "runtime", "bun"),
      "#!/bin/sh\nprintf '{\"ok\":true}\n'\n",
      {
        mode: 0o755,
      },
    );
    writeFileSync(join(scripts, "payload", "server", "dist", "src", "vault", "broker-main.js"), "");
    writeFileSync(join(scripts, "payload", "server", "dist", "src", "vault", "admin-main.js"), "");
    writeFileSync(join(scripts, "payload", "bin", "oppi-vault-admin"), "#!/bin/sh\n", {
      mode: 0o755,
    });
    const otoolMarker = join(root, "otool-called");
    const tool = (name: string, body: string): void => {
      writeFileSync(join(fakeBin, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
    };
    tool(
      "id",
      `if [ "$1" = "-u" ] && [ $# -eq 1 ]; then echo 0; exit 0; fi
if [ "$1" = "-u" ]; then
  if [ "$2" = "testowner" ]; then echo 501; exit 0; fi
  v=$(grep "^UniqueID: " "$FAKE_DS/Users/$2" 2>/dev/null | awk '{print $2}')
  [ -n "$v" ] && { echo "$v"; exit 0; } || exit 1
fi
if [ "$1" = "-g" ]; then
  if [ "$2" = "testowner" ]; then echo 20; exit 0; fi
  v=$(grep "^PrimaryGroupID: " "$FAKE_DS/Users/$2" 2>/dev/null | awk '{print $2}')
  [ -n "$v" ] && { echo "$v"; exit 0; } || exit 1
fi
if [ "$1" = "-Gn" ]; then
  if [ "$2" = "testowner" ]; then echo staff; exit 0; fi
  exit 1
fi
[ -f "$FAKE_DS/Users/$1" ] && exit 0 || exit 1`,
    );
    tool(
      "dscl",
      `if [ "$2" = "-passwd" ]; then echo "eDSAuthPasswordQualityCheckFailed" >&2; exit 1; fi
if [ "$2" = "-read" ]; then
  file="$FAKE_DS$3"
  [ -f "$file" ] || { echo "<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)" >&2; exit 56; }
  if [ -n "\${4:-}" ]; then
    line=$(grep "^\${4}: " "$file" || true)
    [ -n "$line" ] || { echo "No such key: $4" >&2; exit 0; }
    echo "$line"; exit 0
  fi
  cat "$file"; exit 0
fi
if [ "$2" = "-list" ]; then
  kind="\${3#/}"; attr="$4"
  for f in "$FAKE_DS/$kind"/*; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    v=$(grep "^\${attr}: " "$f" | head -1 | sed "s/^\${attr}: //")
    [ -n "$v" ] && echo "$name $v"
  done
  exit 0
fi
if [ "$2" = "-create" ]; then
  file="$FAKE_DS$3"; shift 3
  mkdir -p "$(dirname "$file")"
  if [ $# -eq 0 ]; then : > "$file"; exit 0; fi
  attr="$1"; shift; val="$*"
  if [ -f "$file" ]; then grep -v "^\${attr}: " "$file" > "$file.tmp" || true; mv "$file.tmp" "$file"; fi
  echo "\${attr}: $val" >> "$file"; exit 0
fi
exit 1`,
    );
    for (const name of ["dseditgroup", "launchctl", "tmutil", "chown"]) {
      tool(name, "exit 0");
    }
    tool(
      "install",
      `dir=0; mode=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) dir=1; shift ;;
    -o|-g) shift 2 ;;
    -m) mode="$2"; shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
if [ "$dir" = 1 ]; then
  for d in "$@"; do mkdir -p "$d"; done
  exit 0
fi
mkdir -p "$(dirname "$2")"; cp "$1" "$2"; [ -n "$mode" ] && chmod "$mode" "$2"; exit 0`,
    );
    tool("otool", `: > "$OTOOL_MARKER"; echo "xcode-select: no developer tools" >&2; exit 1`);
    const installer = readFileSync(join(SCRIPTS, "install-vault.sh"), "utf8")
      .replace(/if \[ "\$\(id -u\)" -ne 0 \]; then[\s\S]*?\nfi\n/, "")
      .replace(
        'PERSISTENT_ROOT="/Library/Application Support/OppiVault"',
        `PERSISTENT_ROOT="${vault}/persistent"`,
      )
      .replace('BROKER_HOME="/var/oppi-vault"', `BROKER_HOME="${vault}/broker"`)
      .replace('RUNTIME_ROOT="/private/var/oppi-vault-run"', `RUNTIME_ROOT="${vault}/runtime"`)
      .replace(
        'PLIST="/Library/LaunchDaemons/com.oppi.vault.plist"',
        `PLIST="${vault}/plist/com.oppi.vault.plist"`,
      );
    const scriptPath = join(scripts, "install-vault.sh");
    writeFileSync(scriptPath, installer, { mode: 0o755 });
    const run = () =>
      spawnSync("/bin/bash", [scriptPath, "--owner", "testowner"], {
        encoding: "utf8",
        env: {
          ...process.env,
          PATH: `${fakeBin}:/usr/bin:/bin:/usr/sbin:/sbin`,
          FAKE_DS: fakeDs,
          OTOOL_MARKER: otoolMarker,
        },
      });

    const first = run();
    expect(first.stderr).not.toContain("PasswordQuality");
    expect(first.status, first.stderr).toBe(0);
    const userRecord = readFileSync(join(fakeDs, "Users", "_oppi-vault"), "utf8");
    expect(userRecord).toContain("Password: *");
    expect(existsSync(join(vault, "persistent", "installed"))).toBe(true);
    expect(existsSync(join(vault, "runtime", "run"))).toBe(true);
    expect(existsSync(join(vault, "broker", "logs", "broker.log"))).toBe(true);
    expect(existsSync(otoolMarker)).toBe(false);

    // Rerun over a successful install stays clean.
    const rerun = run();
    expect(rerun.status, rerun.stderr).toBe(0);

    // A failed run of the old script left the user without Password; a rerun repairs it.
    const withoutPassword = userRecord
      .split("\n")
      .filter((line) => !line.startsWith("Password: "))
      .join("\n");
    writeFileSync(join(fakeDs, "Users", "_oppi-vault"), withoutPassword);
    const repaired = run();
    expect(repaired.status, repaired.stderr).toBe(0);
    expect(readFileSync(join(fakeDs, "Users", "_oppi-vault"), "utf8")).toContain("Password: *");
    expect(existsSync(otoolMarker)).toBe(false);

    // After a disable over SSH that removed oppi-vault group but left _oppi-vault behind (say on
    // GID 385, or after another group took 380), a later enable reuses _oppi-vault and aligns GIDs.
    rmSync(join(fakeDs, "Groups", "oppi-vault"), { force: true });
    writeFileSync(join(fakeDs, "Groups", "other-daemon"), "PrimaryGroupID: 380\n");
    writeFileSync(
      join(fakeDs, "Users", "_oppi-vault"),
      "UserShell: /usr/bin/false\nUniqueID: 380\nPrimaryGroupID: 385\nIsHidden: 1\nPassword: *\n",
    );
    const reenabled = run();
    expect(reenabled.status, reenabled.stderr).toBe(0);
    expect(readFileSync(join(fakeDs, "Groups", "oppi-vault"), "utf8")).toContain(
      "PrimaryGroupID: 385",
    );
    expect(readFileSync(join(fakeDs, "Users", "_oppi-vault"), "utf8")).toContain(
      "PrimaryGroupID: 385",
    );

    // If _oppi-vault's previous GID is now taken by another group, reinstall allocates a free GID
    // for oppi-vault and updates _oppi-vault's PrimaryGroupID to match.
    rmSync(join(fakeDs, "Groups", "oppi-vault"), { force: true });
    writeFileSync(join(fakeDs, "Groups", "taken-385"), "PrimaryGroupID: 385\n");
    const realigned = run();
    expect(realigned.status, realigned.stderr).toBe(0);
    const newGroupGid = /PrimaryGroupID:\s*(\d+)/.exec(
      readFileSync(join(fakeDs, "Groups", "oppi-vault"), "utf8"),
    )?.[1];
    expect(newGroupGid).toBe("381");
    expect(readFileSync(join(fakeDs, "Users", "_oppi-vault"), "utf8")).toContain(
      `PrimaryGroupID: ${newGroupGid}`,
    );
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
