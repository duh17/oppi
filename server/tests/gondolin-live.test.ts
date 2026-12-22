/**
 * Live Gondolin VM integration test.
 *
 * Boots a real QEMU micro-VM and verifies:
 * 1. Bash command execution works inside the VM
 * 2. Host filesystem outside /workspace is not accessible
 * 3. Files written to /workspace are visible from host VFS
 * 4. Environment variables are set correctly
 *
 * Requires QEMU installed (brew install qemu).
 * First run downloads ~200MB guest assets (cached).
 * VM boot takes ~5-15s depending on cache state.
 *
 * Skipped automatically if QEMU is not available.
 */
import { describe, it, expect, beforeAll, afterAll } from "vitest";
import { mkdtempSync, rmSync, readFileSync, writeFileSync, mkdirSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createBashTool, createEditTool } from "@earendil-works/pi-coding-agent";
import {
  GondolinManager,
  type VmFactoryOptions,
} from "../src/gondolin-manager.js";
import { realVmSkipReason } from "./helpers/real-vm.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import {
  createGondolinBashOps,
  createGondolinEditOps,
  createGondolinReadOps,
  createGondolinWriteOps,
  toGuestPath,
  GUEST_WORKSPACE,
} from "../src/gondolin-ops.js";

// ─── Skip if this host cannot boot a real VM ───

/** Why this host cannot boot a real VM (QEMU, and a guest image it can have), if it cannot. */
const vmSkipReason = await realVmSkipReason();
if (vmSkipReason) console.log(`[gondolin-live] Skipping: ${vmSkipReason}`);
/** Skips, rather than passes, every test below on such a host. */
const describeVm = describe.skipIf(vmSkipReason !== undefined);

const GROWN = "alpha line\ncharlie line\nLAST\n";

describeVm("Gondolin live VM", { timeout: 120_000 }, () => {
  let hostDir: string;
  let manager: GondolinManager;
  let vm: GondolinVm;

  beforeAll(async () => {
    hostDir = mkdtempSync(join(tmpdir(), "gondolin-live-"));

    // Seed a test file on the host side
    writeFileSync(join(hostDir, "host-file.txt"), "hello from host");
    mkdirSync(join(hostDir, "subdir"));
    writeFileSync(join(hostDir, "subdir", "nested.txt"), "nested content");

    manager = new GondolinManager();

    const workspace = {
      id: "live-test",
      name: "Live Test",
      runtime: "sandbox" as const,
      sandboxConfig: { allowedHosts: [] as string[] },
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };

    vm = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
  }, 90_000); // VM boot can take up to 60s on first run

  afterAll(async () => {
    if (manager) await manager.stopAll();
    if (hostDir) rmSync(hostDir, { recursive: true, force: true });
  }, 30_000);

  // ─── Bash operations ───

  it("executes a simple command", async () => {
    const result = await vm.exec("echo hello-from-vm");
    expect(result.ok).toBe(true);
    expect(result.stdout.trim()).toBe("hello-from-vm");
  });

  it("runs commands in the guest /workspace directory", async () => {
    const result = await vm.exec("pwd", { cwd: GUEST_WORKSPACE });
    expect(result.ok).toBe(true);
    expect(result.stdout.trim()).toBe(GUEST_WORKSPACE);
  });

  it("can see host files mounted at /workspace", async () => {
    const result = await vm.exec(`cat ${GUEST_WORKSPACE}/host-file.txt`);
    expect(result.ok).toBe(true);
    expect(result.stdout.trim()).toBe("hello from host");
  });

  it("can see nested host files", async () => {
    const result = await vm.exec(`cat ${GUEST_WORKSPACE}/subdir/nested.txt`);
    expect(result.ok).toBe(true);
    expect(result.stdout.trim()).toBe("nested content");
  });

  it("cannot access host files outside /workspace", async () => {
    // /etc/hostname exists on host but not relevant — check that host-specific paths fail
    const result = await vm.exec(`cat /Users/test/secret.txt 2>&1 || true`);
    // The path shouldn't exist in the VM
    expect(result.stdout).toContain("No such file");
  });

  it("returns non-zero exit code for failed commands", async () => {
    const result = await vm.exec("exit 42");
    expect(result.ok).toBe(false);
    expect(result.exitCode).toBe(42);
  });

  // ─── Read operations ───

  it("reads files via ReadOperations", async () => {
    const ops = createGondolinReadOps(vm, hostDir);
    const content = await ops.readFile(join(hostDir, "host-file.txt"));
    expect(content.toString()).toBe("hello from host");
  });

  it("access succeeds for existing file", async () => {
    const ops = createGondolinReadOps(vm, hostDir);
    await expect(ops.access(join(hostDir, "host-file.txt"))).resolves.toBeUndefined();
  });

  it("access throws for missing file", async () => {
    const ops = createGondolinReadOps(vm, hostDir);
    await expect(ops.access(join(hostDir, "nonexistent.txt"))).rejects.toThrow(/ENOENT/);
  });

  // ─── Write operations ───

  it("writes files via WriteOperations", async () => {
    const ops = createGondolinWriteOps(vm, hostDir);
    await ops.writeFile(join(hostDir, "vm-created.txt"), "written by VM");

    // Verify via VM read
    const readResult = await vm.exec(`cat ${GUEST_WORKSPACE}/vm-created.txt`);
    expect(readResult.stdout.trim()).toBe("written by VM");
  });

  it("creates directories via mkdir", async () => {
    const ops = createGondolinWriteOps(vm, hostDir);
    await ops.mkdir(join(hostDir, "new", "deep", "dir"));

    const result = await vm.exec(`test -d ${GUEST_WORKSPACE}/new/deep/dir && echo exists`);
    expect(result.stdout.trim()).toBe("exists");
  });

  // ─── Commands right after an edit ───

  it.each([
    ["cat", "cat FILE > FILE.out", "FILE.out", GROWN],
    ["cp", "cp FILE FILE.out", "FILE.out", GROWN],
    ["sed -i", "sed -i s/alpha/ALPHA/ FILE", "FILE", GROWN.replace("alpha", "ALPHA")],
  ])("%s right after an edit that grew the file sees all of it", async (name, script, saved, want) => {
    const file = `grown-${name.replace(/\W+/g, "")}.txt`;
    const bash = createBashTool(hostDir, { operations: createGondolinBashOps(vm, hostDir) });
    const edit = createEditTool(hostDir, { operations: createGondolinEditOps(vm, hostDir) });
    writeFileSync(join(hostDir, file), "alpha line\nbravo line\n");
    await bash.execute("look", { command: `cat ${file} && stat -c %s ${file}` });

    await edit.execute("edit", {
      path: file,
      edits: [{ oldText: "bravo line\n", newText: "charlie line\nLAST\n" }],
    });
    await bash.execute("use", { command: script.replaceAll("FILE", file) });

    expect(readFileSync(join(hostDir, saved.replace("FILE", file)), "utf8")).toBe(want);
  });

  // ─── Bash operations via ops interface ───

  it("bash ops execute and stream output", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    const result = await ops.exec("echo streaming-test", hostDir, {
      onData: (data) => chunks.push(data),
    });

    expect(result.exitCode).toBe(0);
    const output = Buffer.concat(chunks).toString();
    expect(output).toContain("streaming-test");
  });

  // ─── ISOLATION: prove sandbox actually blocks host access ───

  it("ls ~ does NOT return host home directory contents", async () => {
    // This is THE critical test. If this fails, the sandbox is broken.
    // Inside the VM, ~ should resolve to /root (VM's root user home),
    // NOT /Users/<whoever> on the host.
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("ls ~", hostDir, { onData: (d) => chunks.push(d) });
    const output = Buffer.concat(chunks).toString();

    // Host home has Desktop, Documents, Library, Downloads, etc.
    // VM root home should NOT have any of these.
    expect(output).not.toContain("Desktop");
    expect(output).not.toContain("Documents");
    expect(output).not.toContain("Library");
    expect(output).not.toContain("Downloads");
    expect(output).not.toContain("Applications");
  });

  it("HOME env is NOT the host user home", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("echo $HOME", hostDir, { onData: (d) => chunks.push(d) });
    const home = Buffer.concat(chunks).toString().trim();

    // Must NOT be the host user's home
    expect(home).not.toContain("/Users/");
    expect(home).not.toContain("testuser");
  });

  it("whoami is NOT the host user", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("whoami", hostDir, { onData: (d) => chunks.push(d) });
    const user = Buffer.concat(chunks).toString().trim();

    expect(user).not.toBe("testuser");
    // VM typically runs as root
    expect(user).toBe("root");
  });

  it("hostname is NOT the host machine", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("hostname", hostDir, { onData: (d) => chunks.push(d) });
    const hostname = Buffer.concat(chunks).toString().trim();

    expect(hostname).not.toBe("mac-studio");
    expect(hostname).not.toContain("testuser");
  });

  it("cannot read /etc/passwd from host", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("cat /etc/passwd", hostDir, { onData: (d) => chunks.push(d) });
    const passwd = Buffer.concat(chunks).toString();

    // Host /etc/passwd would contain the host username
    expect(passwd).not.toContain("testuser");
    // VM passwd should have root
    expect(passwd).toContain("root");
  });

  it("cannot access host workspace directories", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("ls /Users/testuser/workspace 2>&1 || true", hostDir, {
      onData: (d) => chunks.push(d),
    });
    const output = Buffer.concat(chunks).toString();

    // This path should not exist in the VM
    expect(output).toContain("No such file");
  });

  it("cwd resolves to /workspace inside VM", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("pwd", hostDir, { onData: (d) => chunks.push(d) });
    const pwd = Buffer.concat(chunks).toString().trim();

    expect(pwd).toBe("/workspace");
  });

  it("env vars from host process are stripped", async () => {
    // Simulate what the real session does: pass host env through ops.exec
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("echo HOME=$HOME USER=$USER", hostDir, {
      onData: (d) => chunks.push(d),
      env: {
        HOME: "/Users/testuser",
        USER: "testuser",
        LOGNAME: "testuser",
        PATH: "/usr/local/bin:/usr/bin",
        SOME_SAFE_VAR: "kept",
      } as unknown as NodeJS.ProcessEnv,
    });
    const output = Buffer.concat(chunks).toString().trim();

    // HOME and USER should have been stripped, not forwarded
    expect(output).not.toContain("HOME=/Users/testuser");
    expect(output).not.toContain("USER=testuser");
  });

  // ─── VM reuse ───

  it("reuses existing VM for same workspace", async () => {
    expect(manager.isRunning("live-test")).toBe(true);

    // Getting VM again should return same instance (no new boot)
    const workspace = {
      id: "live-test",
      name: "Live Test",
      runtime: "sandbox" as const,
      sandboxConfig: { allowedHosts: [] as string[] },
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    const vm2 = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
    expect(vm2).toBe(vm);
  });
});

describeVm("Gondolin live skill overlay", { timeout: 120_000 }, () => {
  let hostDir: string;
  let skillDir: string;
  let manager: GondolinManager;
  let vm: GondolinVm;

  beforeAll(async () => {
    hostDir = mkdtempSync(join(tmpdir(), "gondolin-live-skills-ws-"));
    skillDir = mkdtempSync(join(tmpdir(), "gondolin-live-skills-"));
    mkdirSync(join(hostDir, ".pi"), { recursive: true });
    writeFileSync(join(hostDir, ".pi", "settings.json"), '{"secret":true}');
    writeFileSync(join(skillDir, "SKILL.md"), "# live skill");
    // The manager mounts each `.pi/skills` entry; this one links outside the workspace.
    mkdirSync(join(hostDir, ".pi", "skills"), { recursive: true });
    symlinkSync(skillDir, join(hostDir, ".pi", "skills", "review"));

    manager = new GondolinManager();
    vm = await manager.ensureWorkspaceVm(
      {
        id: "live-skills",
        name: "Live Skills",
        runtime: "sandbox",
        sandboxConfig: { allowedHosts: [] },
        createdAt: Date.now(),
        updatedAt: Date.now(),
      },
      hostDir,
      () => [],
      undefined,
      undefined,
      "/workspace/live-skills",
    );
  }, 90_000);

  afterAll(async () => {
    if (manager) await manager.stopAll();
    if (hostDir) rmSync(hostDir, { recursive: true, force: true });
    if (skillDir) rmSync(skillDir, { recursive: true, force: true });
  }, 30_000);

  it("boots with skills under workspace .pi even though .pi is shadowed", async () => {
    const skill = await vm.exec("cat /workspace/live-skills/.pi/skills/review/SKILL.md");
    expect(skill.ok).toBe(true);
    expect(skill.stdout.trim()).toBe("# live skill");
  });

  it("does not expose host workspace .pi settings through the overlay", async () => {
    const settings = await vm.exec("cat /workspace/live-skills/.pi/settings.json 2>&1 || true");
    expect(settings.stdout).not.toContain('"secret":true');
  });
});
