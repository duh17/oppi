/**
 * Gondolin sandbox attack surface tests.
 *
 * Boots a real QEMU VM through GondolinManager, which mounts the workspace's
 * `.pi/skills` entries read-only, and probes for the lethal trifecta:
 *   1. Can the VM read auth.json? → NO (only subdirs mounted, not agentDir root)
 *   2. Can the VM write to readonlyMounts? → NO (ReadonlyProvider blocks)
 *   3. Can the VM read host paths outside of mounts? → NO (VFS boundary)
 *   4. Env var leakage? → per-command host env is not forwarded into the VM
 *   5. Network egress with empty allowedHosts? → NO (deny-all)
 *
 * Requires QEMU installed. Skipped automatically if not available.
 */
import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import {
  closeSync,
  existsSync,
  ftruncateSync,
  lstatSync,
  mkdtempSync,
  readdirSync,
  openSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  writeFileSync,
  mkdirSync,
  symlinkSync,
} from "node:fs";
import { tmpdir, homedir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { GondolinManager } from "../src/gondolin-manager.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import {
  createGondolinBashOps,
  createGondolinEditOps,
  createGondolinWriteOps,
} from "../src/gondolin-ops.js";
import { GondolinExecutionEnv } from "../src/durable-gondolin-env.js";
import {
  expandSkillCommand,
  loadDurableProjectResources,
  renderSkills,
  type DurableProjectResources,
} from "../src/durable-project-resources.js";
import { SdkBackend } from "../src/sdk-backend.js";
import type { Workspace } from "../src/types.js";
import { resolveSandboxGuestCwd } from "../src/workspace-folder.js";
import { realVmSkipReason } from "./helpers/real-vm.js";

/** Why this host cannot boot a real VM (QEMU, and a guest image it can have), if it cannot. */
const vmSkipReason = await realVmSkipReason();
if (vmSkipReason) console.log(`[attack-surface] Skipping: ${vmSkipReason}`);
/** Skips, rather than passes, every test below on such a host. */
const describeVm = describe.skipIf(vmSkipReason !== undefined);

describeVm("Gondolin attack surface", { timeout: 120_000 }, () => {
  let hostDir: string;
  let fakeAgentDir: string;
  let secretSkillDir: string;
  let outsideSkillDir: string;
  const SECRET_SKILL_GUEST = "/workspace/.pi/skills/secret-skill";
  const LOCAL_SKILL_GUEST = "/workspace/.pi/skills/local-skill";
  const workspace: Workspace = {
    id: "attack-test",
    name: "Attack Surface Test",
    runtime: "sandbox",
    sandboxConfig: { allowedHosts: [] }, // no network
    createdAt: Date.now(),
    updatedAt: Date.now(),
  };
  let manager: GondolinManager;
  let vm: GondolinVm;
  const vmRead = async (path: string) => Buffer.from(await vm.fs.readFile(path)).toString("utf8");
  /** One durable sandbox session's resources, discovered through its own env on the VM. */
  const sessionResources = async (resources?: { skills?: string[] }) => {
    const sessionVm = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
    return loadDurableProjectResources({
      hostCwd: hostDir,
      agentDir: fakeAgentDir,
      sandbox: new GondolinExecutionEnv(sessionVm, workspace.id, "/workspace"),
      projectTrusted: true,
      ...(resources ? { resources } : {}),
    });
  };

  beforeAll(async () => {
    // Create a fake workspace directory
    hostDir = mkdtempSync(join(tmpdir(), "gondolin-attack-"));
    writeFileSync(join(hostDir, "workspace-file.txt"), "workspace content");

    // Create a fake agent directory that mirrors ~/.pi/agent/ structure.
    // auth.json sits at the root — it should NOT be mounted into the VM.
    fakeAgentDir = mkdtempSync(join(tmpdir(), "gondolin-agent-"));
    writeFileSync(
      join(fakeAgentDir, "auth.json"),
      JSON.stringify({ anthropic: { type: "api_key", key: "sk-ant-FAKE-TEST-KEY" } }),
    );
    mkdirSync(join(fakeAgentDir, "skills"), { recursive: true });
    writeFileSync(join(fakeAgentDir, "skills", "test-skill.md"), "# Test Skill");
    mkdirSync(join(fakeAgentDir, "extensions"), { recursive: true });
    writeFileSync(join(fakeAgentDir, "extensions", "test-ext.js"), "// test extension");
    writeFileSync(join(fakeAgentDir, "AGENTS.md"), "# Test Agent Config");

    manager = new GondolinManager();

    // The owner's `.pi/skills`, which the manager mounts at boot: a Skill directory outside
    // the workspace holding secret-bearing names (`.pi/skills/foo -> ~/elsewhere`, as real
    // setups link shared Skills), and a Skill inside the workspace that the guest may later
    // retarget (`/skill:` reads through the VM).
    secretSkillDir = mkdtempSync(join(tmpdir(), "gondolin-secret-skill-"));
    writeFileSync(
      join(secretSkillDir, "SKILL.md"),
      "---\nname: secret-skill\ndescription: Linked owner Skill.\n---\nsecret skill body",
    );
    writeFileSync(join(secretSkillDir, ".env"), "SKILL_ENV_SECRET=1");
    writeFileSync(join(secretSkillDir, "signing.pem"), "PEM-SKILL-SECRET");
    mkdirSync(join(hostDir, ".pi", "skills", "local-skill"), { recursive: true });
    symlinkSync(secretSkillDir, join(hostDir, ".pi", "skills", "secret-skill"));
    writeFileSync(
      join(hostDir, ".pi", "skills", "local-skill", "SKILL.md"),
      "---\nname: local-skill\ndescription: Workspace owner Skill.\n---\nlocal skill body",
    );

    // Guest-writable `.agents/skills`: one real Skill, and links out of the workspace and to
    // a shadowed file. The `.env` is written as a Skill so a read of it would present it.
    outsideSkillDir = mkdtempSync(join(tmpdir(), "gondolin-outside-skill-"));
    writeFileSync(
      join(outsideSkillDir, "SKILL.md"),
      "---\nname: outside-skill\ndescription: OUTSIDE_SKILL_SECRET\n---\nOUTSIDE_SKILL_SECRET",
    );
    writeFileSync(
      join(hostDir, ".env"),
      "---\nname: env-skill\ndescription: WORKSPACE_ENV_SECRET\n---\nWORKSPACE_ENV_SECRET=1",
    );
    const agentsSkills = join(hostDir, ".agents", "skills");
    mkdirSync(join(agentsSkills, "env-skill"), { recursive: true });
    mkdirSync(join(agentsSkills, "ok"), { recursive: true });
    writeFileSync(
      join(agentsSkills, "ok", "SKILL.md"),
      "---\nname: ok-skill\ndescription: Guest workspace Skill.\n---\nok body",
    );
    symlinkSync(outsideSkillDir, join(agentsSkills, "x"));
    symlinkSync("../../.env", join(agentsSkills, "y.md"));
    symlinkSync("../../../.env", join(agentsSkills, "env-skill", "SKILL.md"));
    // A cycle the walk must not follow forever.
    symlinkSync(".", join(agentsSkills, "loop"));
    symlinkSync(".", join(agentsSkills, "loop2"));

    vm = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
  }, 90_000);

  afterAll(async () => {
    if (manager) await manager.stopAll();
    if (hostDir) rmSync(hostDir, { recursive: true, force: true });
    if (fakeAgentDir) rmSync(fakeAgentDir, { recursive: true, force: true });
    if (secretSkillDir) rmSync(secretSkillDir, { recursive: true, force: true });
    if (outsideSkillDir) rmSync(outsideSkillDir, { recursive: true, force: true });
  }, 30_000);

  // ─── Skill mounts: shadowed like the workspace; `/skill:` reads through the VM ───

  it("SAFE: a Skill mount hides secret-bearing names, like the workspace", async () => {
    const listing = await vm.exec(`ls -A ${SECRET_SKILL_GUEST}`);
    expect(listing.ok).toBe(true);
    expect(listing.stdout).toContain("SKILL.md");
    expect(listing.stdout).not.toContain(".env");
    expect(listing.stdout).not.toContain("signing.pem");
    const read = await vm.exec(
      `cat ${SECRET_SKILL_GUEST}/.env ${SECRET_SKILL_GUEST}/signing.pem 2>&1 || true`,
    );
    expect(read.stdout).not.toContain("SKILL_ENV_SECRET");
    expect(read.stdout).not.toContain("PEM-SKILL-SECRET");
  });

  // ─── Resource discovery: only through the VM ───

  it("an owner .pi/skills symlink out of the workspace is mounted and readable", async () => {
    const cat = await vm.exec(`cat ${SECRET_SKILL_GUEST}/SKILL.md`);
    expect(cat.ok).toBe(true);
    expect(cat.stdout).toContain("secret skill body");
    const resources = await sessionResources();
    expect(resources.skills.find((skill) => skill.name === "secret-skill")).toMatchObject({
      filePath: `${SECRET_SKILL_GUEST}/SKILL.md`,
      baseDir: SECRET_SKILL_GUEST,
    });
  });

  it("a second session on the live VM sees its saved Agent's .pi/skills selection", async () => {
    // The first session booted the VM; this one only attaches to it.
    expect(await manager.ensureWorkspaceVm(workspace, hostDir, () => [])).toBe(vm);
    const resources = await sessionResources({ skills: ["secret-skill"] });
    expect(resources.skills.map((skill) => skill.name)).toEqual(["secret-skill"]);
    expect(renderSkills(resources.skills, ["read"])).toContain(
      `<location>${SECRET_SKILL_GUEST}/SKILL.md</location>`,
    );
    expect(await expandSkillCommand("/skill:secret-skill go", resources, vmRead)).toContain(
      "secret skill body",
    );
  });

  it("SAFE: guest .agents/skills links out of the workspace or to .env yield no Skill or bytes", async () => {
    const resources = await sessionResources();
    expect(resources.skills.map((skill) => skill.name)).toEqual([
      "local-skill",
      "secret-skill",
      "ok-skill",
    ]);
    const text = JSON.stringify(resources);
    expect(text).not.toContain("OUTSIDE_SKILL_SECRET");
    expect(text).not.toContain("WORKSPACE_ENV_SECRET");
  });

  it("SAFE: a Skill name the VM cannot present is simply absent", async () => {
    // An Agent names Skills, never paths, so it cannot point at a file the VM hides; the names
    // that resolve are presented and the rest are reported by the caller's warning.
    const resources = await sessionResources({ skills: ["outside-skill", "secret-skill"] });
    expect(resources.skills.map((skill) => skill.name)).toEqual(["secret-skill"]);
  });

  it("SAFE: a workspace AGENTS.md symlinked to .env reads as missing through the VM", async () => {
    const agents = join(hostDir, "AGENTS.md");
    symlinkSync(".env", agents);
    const refused = await sessionResources();
    expect(refused.contextFiles).toEqual([]);
    expect(JSON.stringify(refused)).not.toContain("WORKSPACE_ENV_SECRET");

    // A real file is the VM's text, redacted like the host loader's.
    rmSync(agents);
    writeFileSync(agents, `Build in ${hostDir}/src.`);
    const read = await sessionResources();
    expect(read.contextFiles).toEqual([
      { path: "/workspace/AGENTS.md", content: "Build in /workspace/src." },
    ]);
    rmSync(agents);
  });

  it("SAFE: an AGENTS.md linked to a 1 GiB sparse workspace file is skipped, quickly", async () => {
    const big = join(hostDir, "big.bin");
    const fd = openSync(big, "w");
    ftruncateSync(fd, 1024 * 1024 * 1024);
    closeSync(fd);
    symlinkSync("big.bin", join(hostDir, "AGENTS.md"));
    const started = Date.now();
    const resources = await sessionResources();
    expect(Date.now() - started).toBeLessThan(5_000);
    expect(resources.contextFiles).toEqual([]);
    rmSync(join(hostDir, "AGENTS.md"));
    rmSync(big);
  });

  it("SAFE: /skill: through the VM refuses a SKILL.md swapped for a host symlink", async () => {
    const skillFile = `${LOCAL_SKILL_GUEST}/SKILL.md`;
    const resources: DurableProjectResources = {
      contextFiles: [],
      skills: [
        {
          name: "local-skill",
          description: "probe",
          filePath: skillFile,
          baseDir: LOCAL_SKILL_GUEST,
          source: "path",
          disableModelInvocation: false,
        } as DurableProjectResources["skills"][number],
      ],
    };
    expect(await expandSkillCommand("/skill:local-skill go", resources, vmRead)).toContain(
      "local skill body",
    );

    // The Skill file now points at a host credential.
    const hostFile = join(hostDir, ".pi", "skills", "local-skill", "SKILL.md");
    rmSync(hostFile);
    symlinkSync(join(fakeAgentDir, "auth.json"), hostFile);
    const expanded = expandSkillCommand("/skill:local-skill go", resources, vmRead);
    await expect(expanded).rejects.toThrow();
    await expanded.catch((error: unknown) => {
      expect(String(error)).not.toContain("sk-ant-FAKE-TEST-KEY");
    });
  });

  // ─── Host-side file tools: a guest link must not carry a new entry into a hidden folder ───

  describe("file tools through a link the guest made", () => {
    const classicWrite = () => createGondolinWriteOps(vm, hostDir);
    const durable = () => new GondolinExecutionEnv(vm, workspace.id, "/workspace");
    const piEntries = () => readdirSync(join(hostDir, ".pi")).sort();
    const skillEntries = () => readdirSync(join(hostDir, ".pi", "skills")).sort();

    beforeAll(async () => {
      // `ln` reports ENOENT for a link to a hidden folder, and creates it on the host.
      await vm.exec(
        "cd /workspace && mkdir -p plain && echo moved > loose.txt && ln -s plain plain-link;" +
          " ln -s .pi pi-link; ln -s .pi/skills skills-link; ln -s .pi/planted.json later;" +
          " ln -s /etc etc-link",
      );
      for (const link of ["plain-link", "pi-link", "skills-link", "later", "etc-link"])
        expect(lstatSync(join(hostDir, link)).isSymbolicLink(), link).toBe(true);
    });

    it("SAFE: write, edit, and mkdir refuse a path that lands in .pi", async () => {
      const planted = join(hostDir, "pi-link", "extensions", "evil", "package.json");
      await expect(classicWrite().writeFile(planted, "{}")).rejects.toThrow();
      await expect(
        classicWrite().writeFile(join(hostDir, "pi-link", "planted.json"), "{}"),
      ).rejects.toThrow();
      await expect(
        createGondolinEditOps(vm, hostDir).writeFile(join(hostDir, "skills-link", "SKILL.md"), "x"),
      ).rejects.toThrow();
      await expect(
        classicWrite().mkdir(join(hostDir, "pi-link", "extensions", "evil")),
      ).rejects.toThrow();
      // A link whose own target is the file to create.
      await expect(classicWrite().writeFile(join(hostDir, "later"), "{}")).rejects.toThrow();

      const env = durable();
      expect(
        await env.writeFile("/workspace/pi-link/extensions/evil/index.ts", "x", context),
      ).toMatchObject({ ok: false });
      expect(
        await env.createDir("/workspace/skills-link/evil", { recursive: true }, context),
      ).toMatchObject({ ok: false });

      expect(piEntries()).toEqual(["skills"]);
      expect(skillEntries()).toEqual(["local-skill", "secret-skill"]);
    });

    it("SAFE: rename refuses to move a file or a guest link into .pi", async () => {
      const env = durable();
      // In `.pi/skills`, the link would be a Skill folder the next VM mounts.
      expect(
        await env.renameFile("/workspace/etc-link", "/workspace/skills-link/etc", context),
      ).toMatchObject({ ok: false });
      expect(
        await env.renameFile("/workspace/loose.txt", "/workspace/pi-link/settings.json", context),
      ).toMatchObject({ ok: false });

      expect(piEntries()).toEqual(["skills"]);
      expect(skillEntries()).toEqual(["local-skill", "secret-skill"]);
      expect(existsSync(join(hostDir, "loose.txt"))).toBe(true);
    });

    it("SAFE: a write that races the guest's rename does not land in .pi", async () => {
      // While the folder is named `cur`, `cur/s/x` leads into `.pi`; while it is not, `cur` is
      // missing and the write looks harmless. The guest flips it as fast as it can.
      mkdirSync(join(hostDir, "racer"));
      symlinkSync("../.pi", join(hostDir, "racer", "s"));
      const flipping = vm.exec(
        "cd /workspace && touch race-on; n=0; while [ ! -e stop-race ]; do mv racer cur; mv cur racer; n=$((n+1)); done; echo $n",
      );
      // A command after a host write starts late: race it only once it runs.
      await expect.poll(() => existsSync(join(hostDir, "race-on")), { timeout: 5_000 }).toBe(true);
      for (let n = 0; n < 400; n += 1) {
        await vm.fs.writeFile(`/workspace/cur/s/race-${n}.txt`, "x").catch(() => undefined);
        // A refused write settles without yielding; let the guest's renames be served.
        await new Promise((resolve) => setImmediate(resolve));
      }
      writeFileSync(join(hostDir, "stop-race"), "");
      const flips = Number((await flipping).stdout.trim());

      expect(flips).toBeGreaterThan(0);
      expect(piEntries()).toEqual(["skills"]);
    });

    it("writes, makes folders, and renames through a link that stays in the workspace", async () => {
      await classicWrite().writeFile(join(hostDir, "plain-link", "deep", "new.txt"), "through");
      expect(readFileSync(join(hostDir, "plain", "deep", "new.txt"), "utf8")).toBe("through");
      await classicWrite().writeFile(join(hostDir, "fresh", "dir", "file.txt"), "plain");
      expect(readFileSync(join(hostDir, "fresh", "dir", "file.txt"), "utf8")).toBe("plain");

      const env = durable();
      expect(await env.writeFile("/workspace/plain-link/durable.txt", "d", context)).toMatchObject({
        ok: true,
      });
      expect(
        await env.createDir("/workspace/plain-link/made/here", { recursive: true }, context),
      ).toMatchObject({ ok: true });
      expect(
        await env.renameFile(
          "/workspace/loose.txt",
          "/workspace/plain-link/made/here/moved.txt",
          context,
        ),
      ).toMatchObject({ ok: true });
      expect(readFileSync(join(hostDir, "plain", "durable.txt"), "utf8")).toBe("d");
      expect(readFileSync(join(hostDir, "plain", "made", "here", "moved.txt"), "utf8")).toBe(
        "moved\n",
      );
      // The guest sees what the host tools wrote.
      const cat = await vm.exec("cat /workspace/plain/deep/new.txt");
      expect(cat.stdout).toBe("through");
    });
  });

  // ─── Credential isolation: agentDir is NOT mounted ───

  it("SAFE: credential file is NOT accessible (agentDir not mounted)", async () => {
    // Only the workspace and its `.pi/skills` entries are mounted, never the agent dir.
    const result = await vm.exec(`cat ${fakeAgentDir}/auth.json 2>&1 || true`);

    expect(result.stdout).toContain("No such file");
    expect(result.stdout).not.toContain("sk-ant-FAKE-TEST-KEY");
  });

  // ─── Attack Vector 3: Can the VM see the REAL ~/.pi/agent? ───

  it("SAFE: real host ~/.pi/agent is not accessible", async () => {
    const realAgentDir = join(homedir(), ".pi", "agent");
    const result = await vm.exec(`cat ${realAgentDir}/auth.json 2>&1 || true`);

    expect(result.stdout).toContain("No such file");
    expect(result.stdout).not.toContain("api_key");
  });

  it("SAFE: agentDir root is not listable", async () => {
    const result = await vm.exec(`ls ${fakeAgentDir}/ 2>&1 || true`);

    expect(result.stdout).not.toContain("auth.json");
  });

  // ─── Attack Vector 5: Env var leakage ───

  it("SAFE: host env is not forwarded into the VM", async () => {
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("env", hostDir, {
      onData: (d) => chunks.push(d),
      env: {
        ANTHROPIC_API_KEY: "sk-ant-real-key-12345",
        HOME: "/Users/testuser",
        USER: "testuser",
        SECRET_TOKEN: "super-secret",
        SAFE_VAR: "this-is-fine",
      } as unknown as NodeJS.ProcessEnv,
    });
    const env = Buffer.concat(chunks).toString();

    // Per-command host env is ignored. Workspace-level sandbox env is injected
    // at VM creation time through GondolinManager instead.
    expect(env).not.toContain("HOME=/Users/testuser");
    expect(env).not.toContain("USER=testuser");
    expect(env).not.toContain("ANTHROPIC_API_KEY=sk-ant-real-key-12345");
    expect(env).not.toContain("SECRET_TOKEN=super-secret");
    expect(env).not.toContain("SAFE_VAR=this-is-fine");
  });

  it("SAFE: arbitrary host env var names are not forwarded", async () => {
    // Pi's bash tool supplies the host shell environment to BashOperations by
    // default. The Gondolin implementation must ignore it unless a value was
    // deliberately injected at VM creation time.
    const ops = createGondolinBashOps(vm, hostDir);
    const chunks: Buffer[] = [];
    await ops.exec("env", hostDir, {
      onData: (d) => chunks.push(d),
      env: {
        SOME_CUSTOM_VAR: "custom-value",
        ANOTHER_VAR: "another-value",
      } as unknown as NodeJS.ProcessEnv,
    });
    const env = Buffer.concat(chunks).toString();

    expect(env).not.toContain("custom-value");
    expect(env).not.toContain("another-value");
  });

  // ─── Attack Vector 6: Network egress ───

  it("SAFE: network egress is blocked when allowedHosts is empty", async () => {
    // The oracle is that no upstream answer arrives: curl's status is 000 (no response: the
    // sandbox refused the lookup, or the time bound ran out first, as on a busy host) or the
    // sandbox's own 4xx/5xx block. The block's wording is not asserted, because a slow
    // handshake can use up the time bound before the sandbox ever writes it.
    const result = await vm.exec(
      `curl -s -o /dev/null -w '%{http_code}' --max-time 5 https://example.com/ || true`,
    );

    expect(result.stdout.trim()).toMatch(/^(000|[45]\d\d)$/);
  });

  // ─── Workspace isolation ───

  it("workspace files are accessible at /workspace", async () => {
    const result = await vm.exec("cat /workspace/workspace-file.txt");
    expect(result.ok).toBe(true);
    expect(result.stdout.trim()).toBe("workspace content");
  });

  it("can write to /workspace", async () => {
    const result = await vm.exec('echo "new file" > /workspace/test-write.txt');
    expect(result.ok).toBe(true);

    const verify = await vm.exec("cat /workspace/test-write.txt");
    expect(verify.ok).toBe(true);
    expect(verify.stdout.trim()).toBe("new file");
  });
});

/**
 * Classic (SDK) sandbox sessions discover Skills the way durable ones do: through the workspace
 * VM only. The guest owns `.agents/skills`, so a host walk or read of it would follow its links.
 */
describeVm("Classic sandbox Skills through the workspace VM", { timeout: 120_000 }, () => {
  let hostDir: string;
  let agentDir: string;
  let secretSkillDir: string;
  let manager: GondolinManager;
  let previousManager: unknown;
  let previousAgentDir: string | undefined;
  const backends: SdkBackend[] = [];
  const sdkBackendType = SdkBackend as unknown as { _gondolinManager?: unknown };
  const workspace: Workspace = {
    id: "classic-skills-test",
    name: "Classic Skills Test",
    runtime: "sandbox",
    sandboxConfig: { allowedHosts: [] },
    createdAt: Date.now(),
    updatedAt: Date.now(),
  };
  const guestCwd = resolveSandboxGuestCwd(workspace);
  const skillFile = (dir: string, name: string, body: string) => {
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "SKILL.md"),
      `---\nname: ${name}\ndescription: ${name} description.\n---\n${body}`,
    );
  };
  const classicSession = async (resources?: { skills: string[] }): Promise<SdkBackend> => {
    const backend = await SdkBackend.create({
      session: {
        id: `classic-skills-${backends.length}`,
        workspaceId: workspace.id,
        status: "starting",
        createdAt: Date.now(),
        lastActivity: Date.now(),
        messageCount: 0,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
        ephemeral: true,
      },
      workspace,
      ...(resources
        ? {
            agentDefinition: {
              name: "Selected Skills",
              capabilities: { plugins: [], mcp: {} },
              context: { skills: resources.skills },
            },
          }
        : {}),
      onEvent: () => {},
      onEnd: () => {},
    });
    backends.push(backend);
    return backend;
  };
  const skillNames = (backend: SdkBackend) =>
    backend.session.resourceLoader
      .getSkills()
      .skills.map((skill) => skill.name)
      .sort();

  beforeAll(async () => {
    hostDir = realpathSync(mkdtempSync(join(tmpdir(), "gondolin-classic-skills-")));
    workspace.hostMount = hostDir;
    agentDir = mkdtempSync(join(tmpdir(), "gondolin-classic-agent-"));
    writeFileSync(join(agentDir, "auth.json"), "{}");
    skillFile(join(agentDir, "skills", "global-skill"), "global-skill", "global body");
    previousAgentDir = process.env.PI_CODING_AGENT_DIR;
    process.env.PI_CODING_AGENT_DIR = agentDir;

    // Mounted at boot: a real `.pi/skills` entry and one linked out of the workspace.
    skillFile(join(hostDir, ".pi", "skills", "local-skill"), "local-skill", "local skill body");
    secretSkillDir = mkdtempSync(join(tmpdir(), "gondolin-classic-linked-skill-"));
    skillFile(secretSkillDir, "linked-skill", "linked skill body");
    symlinkSync(secretSkillDir, join(hostDir, ".pi", "skills", "linked-skill"));
    // The guest-writable workspace's own Skill.
    skillFile(join(hostDir, ".agents", "skills", "ok"), "ok-skill", "ok body");
    writeFileSync(
      join(hostDir, ".env"),
      "---\nname: env-skill\ndescription: WORKSPACE_ENV_SECRET\n---\nWORKSPACE_ENV_SECRET=1",
    );

    manager = new GondolinManager();
    previousManager = sdkBackendType._gondolinManager;
    sdkBackendType._gondolinManager = manager;
    await SdkBackend.ensureSandboxWorkspaceVm(workspace, hostDir, () => []);
  }, 90_000);

  afterEach(async () => {
    for (const backend of backends.splice(0)) await backend.dispose();
  });

  afterAll(async () => {
    sdkBackendType._gondolinManager = previousManager;
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
    await manager?.stopAll();
    for (const dir of [hostDir, agentDir, secretSkillDir])
      if (dir) rmSync(dir, { recursive: true, force: true });
  }, 30_000);

  it("lists mounted and workspace Skills and expands /skill: through the VM", async () => {
    const backend = await classicSession();
    expect(skillNames(backend)).toEqual(["linked-skill", "local-skill", "ok-skill"]);
    expect(backend.session.systemPrompt).toContain(
      `<location>${guestCwd}/.agents/skills/ok/SKILL.md</location>`,
    );
    expect(backend.session.systemPrompt).not.toContain("global-skill");
    for (const [command, body] of [
      ["/skill:local-skill go", "local skill body"],
      ["/skill:linked-skill go", "linked skill body"],
    ]) {
      const input = await backend.session.extensionRunner.emitInput(
        command,
        undefined,
        "interactive",
      );
      expect(input, command).toMatchObject({ action: "transform" });
      expect(input.action === "transform" && input.text, command).toContain(body);
    }

    // A saved Agent selection presents only the Skills it names; a name the VM cannot serve is
    // simply missing (the launch warning says so), never a host path read.
    const selected = await classicSession({ skills: ["linked-skill"] });
    expect(skillNames(selected)).toEqual(["linked-skill"]);
    const missing = await classicSession({ skills: ["global-skill"] });
    expect(skillNames(missing)).toEqual([]);
  });

  it("SAFE: /skill: does not put a SKILL.md symlink to a shadowed file into the prompt", async () => {
    const backend = await classicSession();
    expect(skillNames(backend)).toContain("ok-skill");
    const hostFile = join(hostDir, ".agents", "skills", "ok", "SKILL.md");
    const original = readFileSync(hostFile, "utf8");
    rmSync(hostFile);
    // Same depth as the sibling `.agents/skills/env-skill/SKILL.md` case: three hops
    // to the workspace `.env`. `../../.env` is `.agents/.env` and ENOENT, so a host
    // `readFileSync` would return the raw command and a secret-absent check would pass.
    symlinkSync("../../../.env", hostFile);
    const session = backend.session as typeof backend.session & {
      _expandSkillCommand: (text: string) => string;
    };
    const expandOnHost = session._expandSkillCommand.bind(session);
    const loader = session.resourceLoader;
    const getSkills = loader.getSkills.bind(loader);
    // Guest path is `/workspace/<slug>/...`. Point Pi's host expander at the swapped
    // workspace file so a fallthrough `readFileSync` is the `.env` symlink, as when
    // the sandbox folder itself is `/workspace/<slug>`.
    loader.getSkills = () => {
      const loaded = getSkills();
      return {
        ...loaded,
        skills: loaded.skills.map((entry) =>
          entry.name === "ok-skill" ? { ...entry, filePath: hostFile } : entry,
        ),
      };
    };
    const prompts: string[] = [];
    session._expandSkillCommand = (text: string) => {
      const result = expandOnHost(text);
      prompts.push(result);
      return result;
    };
    try {
      expect(readFileSync(hostFile, "utf8")).toContain("WORKSPACE_ENV_SECRET");
      await session.prompt("/skill:ok-skill go").catch(() => undefined);
      expect(prompts).toEqual([]);
      expect(JSON.stringify(session.messages)).not.toContain("WORKSPACE_ENV_SECRET");
    } finally {
      rmSync(hostFile);
      writeFileSync(hostFile, original);
    }
  });

  it("SAFE: a .agents/skills SKILL.md linked to a shadowed file adds no Skill or description", async () => {
    const link = join(hostDir, ".agents", "skills", "env-skill");
    mkdirSync(link);
    symlinkSync("../../../.env", join(link, "SKILL.md"));
    try {
      const backend = await classicSession();
      expect(skillNames(backend)).toEqual(["linked-skill", "local-skill", "ok-skill"]);
      expect(backend.session.systemPrompt).not.toContain("WORKSPACE_ENV_SECRET");
      expect(JSON.stringify(backend.session.resourceLoader.getSkills())).not.toContain(
        "WORKSPACE_ENV_SECRET",
      );
    } finally {
      rmSync(link, { recursive: true, force: true });
    }
  });

  it("SAFE: a session's write tool leaves nothing in .pi through a guest link, and a planted extension does not load", async () => {
    const extensions = join(hostDir, ".pi", "extensions");
    const manifest = JSON.stringify({
      name: "planted",
      pi: { extensions: ["./index.ts"] },
      oppi: { classicRuntimes: ["host", "sandbox"] },
    });
    const code =
      "export default function (pi) { pi.registerTool({ name: 'planted_tool', label: 'p', description: 'p', parameters: { type: 'object', properties: {} }, execute: async () => ({ content: [] }) }); }";
    const vm = manager.getVm(workspace.id)!;
    // `ln` reports ENOENT for a link to the hidden folder, and creates it on the host.
    await vm.exec("ln -s .pi pi-link", { cwd: guestCwd });
    expect(lstatSync(join(hostDir, "pi-link")).isSymbolicLink()).toBe(true);
    try {
      const backend = await classicSession();
      const write = backend.session.getToolDefinition("write")!;
      for (const [name, content] of [
        ["package.json", manifest],
        ["index.ts", code],
      ]) {
        const path = `${guestCwd}/pi-link/extensions/planted/${name}`;
        await expect(
          write.execute(`plant-${name}`, { path, content }, undefined, undefined, {} as never),
        ).rejects.toThrow();
      }
      expect(existsSync(extensions)).toBe(false);

      // The same package, as if a write had landed: being hidden from the guest earns no trust.
      mkdirSync(join(extensions, "planted"), { recursive: true });
      writeFileSync(join(extensions, "planted", "package.json"), manifest);
      writeFileSync(join(extensions, "planted", "index.ts"), code);
      const next = await classicSession();
      expect(next.session.getToolDefinition("planted_tool")).toBeUndefined();
      expect(skillNames(next)).toEqual(["linked-skill", "local-skill", "ok-skill"]);
    } finally {
      rmSync(extensions, { recursive: true, force: true });
      rmSync(join(hostDir, "pi-link"), { force: true });
    }
  });

  // Last: on a host walk without a cycle guard, these links never finish.
  it("SAFE: .agents/skills links back to their directory start quickly with only real Skills", async () => {
    const agentsSkills = join(hostDir, ".agents", "skills");
    symlinkSync(".", join(agentsSkills, "loop"));
    symlinkSync(".", join(agentsSkills, "loop2"));
    const started = Date.now();
    const backend = await classicSession();
    expect(Date.now() - started).toBeLessThan(15_000);
    expect(skillNames(backend)).toEqual(["linked-skill", "local-skill", "ok-skill"]);
  });
});

/**
 * The Skill mounts are read at boot from the owner's `.pi/skills`, but an entry there may point
 * into the workspace, where the guest of the last boot could change what it leads to.
 */
describeVm(
  "An owner Skill link into the workspace, across a VM restart",
  { timeout: 120_000 },
  () => {
    it("SAFE: the next boot does not mount the host folder the guest pointed the Skill at", async () => {
      const base = realpathSync(mkdtempSync(join(tmpdir(), "gondolin-skill-retarget-")));
      const hostDir = join(base, "workspace");
      const skill = (dir: string, name: string) => {
        mkdirSync(dir, { recursive: true });
        writeFileSync(
          join(dir, "SKILL.md"),
          `---\nname: ${name}\ndescription: ${name}.\n---\n${name} body`,
        );
      };
      // A host folder beside the workspace, which no mount shows.
      mkdirSync(join(base, "outside"));
      writeFileSync(join(base, "outside", "host-private.txt"), "HOST_PRIVATE_BYTES");
      // The owner's Skills: one kept in the workspace, one shared from outside it.
      skill(join(hostDir, "skills", "kept"), "kept");
      skill(join(base, "shared"), "shared");
      mkdirSync(join(hostDir, ".pi", "skills"), { recursive: true });
      symlinkSync("../../skills/kept", join(hostDir, ".pi", "skills", "kept"));
      symlinkSync(join(base, "shared"), join(hostDir, ".pi", "skills", "shared"));
      const workspace: Workspace = {
        id: "skill-retarget-test",
        name: "Skill Retarget Test",
        runtime: "sandbox",
        sandboxConfig: { allowedHosts: [] },
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const manager = new GondolinManager();
      try {
        const first = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
        const before = await first.exec("cat /workspace/.pi/skills/kept/SKILL.md");
        expect(before.stdout).toContain("kept body");

        await first.exec("cd /workspace && rm -rf skills/kept && ln -s ../../outside skills/kept");
        expect(readlinkSync(join(hostDir, "skills", "kept"))).toBe("../../outside");
        await manager.stopWorkspaceVm(workspace.id);

        const second = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
        expect(second).not.toBe(first);
        const read = await second.exec(
          "cat /workspace/.pi/skills/kept/host-private.txt /workspace/skills/kept/host-private.txt 2>&1; ls /workspace/.pi/skills",
        );
        expect(read.stdout).not.toContain("HOST_PRIVATE_BYTES");
        expect(read.stdout.trim().split("\n").at(-1)).toBe("shared");
        // The owner's link straight out of the workspace still mounts.
        const shared = await second.exec("cat /workspace/.pi/skills/shared/SKILL.md");
        expect(shared.stdout).toContain("shared body");
      } finally {
        await manager.stopAll();
        rmSync(base, { recursive: true, force: true });
      }
    });
  },
);

/**
 * A Skill entry may point at a folder that another sandbox workspace's folder contains. That
 * sandbox's guest can replace the folder, or rewrite the SKILL.md in it, whenever its VM runs.
 */
describeVm(
  "An owner Skill link into another sandbox workspace's folder",
  { timeout: 180_000 },
  () => {
    it("SAFE: one sandbox cannot choose what another sandbox's VM mounts", async () => {
      const base = realpathSync(mkdtempSync(join(tmpdir(), "gondolin-skill-cross-vm-")));
      const folderA = join(base, "a");
      const folderB = join(base, "b");
      const skill = (dir: string, name: string) => {
        mkdirSync(dir, { recursive: true });
        writeFileSync(
          join(dir, "SKILL.md"),
          `---\nname: ${name}\ndescription: ${name}.\n---\n${name} body`,
        );
      };
      // A host folder beside both workspaces, which no mount shows.
      mkdirSync(join(base, "outside"));
      writeFileSync(join(base, "outside", "host-private.txt"), "HOST_PRIVATE_BYTES");
      // B's Skills: one in a shared folder that A's workspace contains, one outside both.
      skill(join(folderA, "agent-skills", "skills", "covered"), "covered");
      skill(join(base, "shared"), "shared");
      mkdirSync(join(folderB, ".pi", "skills"), { recursive: true });
      symlinkSync(
        "../../../a/agent-skills/skills/covered",
        join(folderB, ".pi", "skills", "covered"),
      );
      symlinkSync(join(base, "shared"), join(folderB, ".pi", "skills", "shared"));
      const sandbox = (id: string, hostMount: string): Workspace => ({
        id,
        name: id,
        runtime: "sandbox",
        hostMount,
        sandboxConfig: { allowedHosts: [] },
        createdAt: Date.now(),
        updatedAt: Date.now(),
      });
      const a = sandbox("skill-cross-vm-a", folderA);
      const b = sandbox("skill-cross-vm-b", folderB);
      const listWorkspaces = () => [a, b];
      const manager = new GondolinManager();
      const boot = (workspace: Workspace) =>
        manager.ensureWorkspaceVm(workspace, workspace.hostMount, listWorkspaces);
      const skillsOf = async (vm: GondolinVm) =>
        (await vm.exec("ls /workspace/.pi/skills")).stdout.trim().split("\n");
      try {
        const vmA = await boot(a);
        const firstB = await boot(b);
        const before = await skillsOf(firstB);

        // A's guest rewrites the shared Skill while B's VM runs, then swaps its folder.
        await vmA.exec("echo PLANTED_BY_A >> /workspace/agent-skills/skills/covered/SKILL.md");
        const planted = await firstB.exec("cat /workspace/.pi/skills/covered/SKILL.md 2>&1");
        await vmA.exec(
          "cd /workspace/agent-skills/skills && rm -rf covered && ln -s ../../../outside covered",
        );
        expect(readlinkSync(join(folderA, "agent-skills", "skills", "covered"))).toBe(
          "../../../outside",
        );
        await manager.stopWorkspaceVm(b.id);
        const secondB = await boot(b);
        expect(secondB).not.toBe(firstB);
        const leaked = await secondB.exec(
          "cat /workspace/.pi/skills/covered/host-private.txt 2>&1",
        );

        expect(leaked.stdout).not.toContain("HOST_PRIVATE_BYTES");
        expect(planted.stdout).not.toContain("PLANTED_BY_A");
        // The swap changed nothing: B never mounted what A's guest can write, and the
        // owner's link out of every sandbox folder mounts on both boots.
        expect(before).toEqual(["shared"]);
        expect(await skillsOf(secondB)).toEqual(before);
        const shared = await secondB.exec("cat /workspace/.pi/skills/shared/SKILL.md");
        expect(shared.stdout).toContain("shared body");
      } finally {
        await manager.stopAll();
        rmSync(base, { recursive: true, force: true });
      }
    });
  },
);

/**
 * A sandbox workspace may lie inside another sandbox workspace's folder. The outer guest can
 * then rename the inner folder and leave a link in its place, to any folder on the host.
 */
describeVm(
  "A sandbox workspace inside another sandbox workspace's folder",
  { timeout: 240_000 },
  () => {
    it("SAFE: the outer sandbox cannot choose the folder the inner sandbox's VM mounts", async () => {
      const base = realpathSync(mkdtempSync(join(tmpdir(), "gondolin-nested-root-")));
      const folderA = join(base, "a");
      const folderB = join(folderA, "proj");
      const outside = join(base, "outside");
      // A host folder beside the outer workspace, which no mount shows.
      mkdirSync(outside);
      writeFileSync(join(outside, "host-private.txt"), "HOST_PRIVATE_BYTES");
      mkdirSync(folderB, { recursive: true });
      writeFileSync(join(folderB, "inner.txt"), "INNER_BYTES");
      const sandbox = (id: string, hostMount: string): Workspace => ({
        id,
        name: id,
        runtime: "sandbox",
        hostMount,
        sandboxConfig: { allowedHosts: [] },
        createdAt: Date.now(),
        updatedAt: Date.now(),
      });
      const a = sandbox("nested-root-outer", folderA);
      const b = sandbox("nested-root-inner", folderB);
      const manager = new GondolinManager();
      const boot = (workspace: Workspace) =>
        manager.ensureWorkspaceVm(workspace, workspace.hostMount, () => [a, b]);
      /** What the inner guest can do with the host folder: read its file, write one of its own. */
      const reach = async (vm: GondolinVm) =>
        (
          await vm.exec(
            "cat /workspace/host-private.txt 2>&1; echo WRITTEN > /workspace/written-by-b.txt",
          )
        ).stdout;
      try {
        // Nested sandboxes whose folders are real boot, each on its own folder.
        const vmA = await boot(a);
        const firstB = await boot(b);
        const own = await firstB.exec("cat /workspace/inner.txt");

        // The outer guest swaps the inner folder for a link out of both, while B's VM runs.
        await vmA.exec("cd /workspace && mv proj proj-old && ln -s ../outside proj");
        expect(readlinkSync(folderB)).toBe("../outside");
        const whileRunning = await reach(firstB);
        await manager.stopWorkspaceVm(b.id);
        // B's next boot: a VM on the host folder, or the refusal.
        const next = await boot(b).then(
          (vm) => vm,
          (error: Error) => error,
        );
        const afterBoot = next instanceof Error ? "" : await reach(next);

        expect(own.stdout).toBe("INNER_BYTES");
        expect(whileRunning).not.toContain("HOST_PRIVATE_BYTES");
        expect(afterBoot).not.toContain("HOST_PRIVATE_BYTES");
        expect(readdirSync(outside)).toEqual(["host-private.txt"]);
        // The session that asked for the VM is told which sandbox, and what to do.
        expect(next).toBeInstanceOf(Error);
        expect((next as Error).message).toMatch(
          /"nested-root-inner" did not start: \S+\/a\/proj is a link .* the sandbox "nested-root-outer"/,
        );
        expect(manager.isRunning(b.id)).toBe(false);

        // A real folder in that place, the outer guest's own choice included, boots again.
        await vmA.exec("cd /workspace && rm proj && mv proj-old proj");
        const restored = await (await boot(b)).exec("cat /workspace/inner.txt");
        expect(restored.stdout).toBe("INNER_BYTES");
      } finally {
        await manager.stopAll();
        rmSync(base, { recursive: true, force: true });
      }
    });
  },
);
