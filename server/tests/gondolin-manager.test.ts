import { afterEach, beforeEach, describe, it, expect, vi } from "vitest";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { constants, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { BACKGROUND_CONTEXT, withAbortSignal } from "@earendil-works/chord/context";
import { createHttpHooks, VM } from "@earendil-works/gondolin";
import {
  buildVmHttpHooks,
  defaultVmFactory,
  GondolinManager,
  isQemuAvailable,
  sandboxMountShadow,
  withSandboxPiOverlayMounts,
  WORKSPACE_VM_IDLE_TEARDOWN_MS,
  type IdleTeardownScheduler,
  type VmFactory,
  type VmFactoryOptions,
} from "../src/gondolin-manager.js";
import { GondolinExecutionEnv } from "../src/durable-gondolin-env.js";
import { createGondolinBashOps, type GondolinVm } from "../src/gondolin-ops.js";
import { isCredentialPath } from "../src/shared/credential-paths.js";
import type { Workspace } from "../src/types.js";

const SANDBOX_PI_OVERLAY_HOST_DIR = join(tmpdir(), "oppi-sandbox-pi-overlay");

vi.mock("@earendil-works/gondolin", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@earendil-works/gondolin")>();
  return {
    ...actual,
    VM: {
      ...actual.VM,
      create: vi.fn(),
    },
  };
});

// ─── Helpers ───

function makeWorkspace(overrides: Partial<Workspace> & { id: string } = { id: "w1" }): Workspace {
  const now = Date.now();
  return {
    name: "test",
    systemPromptMode: "append" as const,
    createdAt: now,
    updatedAt: now,
    ...overrides,
  };
}

function makeMockVm(): GondolinVm & { close: ReturnType<typeof vi.fn>; stopped: boolean } {
  const vm = {
    stopped: false,
    fs: {
      access: vi.fn(async () => undefined),
      mkdir: vi.fn(async () => undefined),
      readFile: vi.fn(async () => Buffer.alloc(0)),
      writeFile: vi.fn(async () => undefined),
    },
    exec: vi.fn(() => ({
      exitCode: Promise.resolve(0),
      stdout: Buffer.alloc(0),
      stderr: Buffer.alloc(0),
      stdoutBuffer: Promise.resolve(Buffer.alloc(0)),
      ok: Promise.resolve(true),
      output: () => ({
        async *[Symbol.asyncIterator]() {
          /* empty */
        },
      }),
    })),
    close: vi.fn(async () => {
      vm.stopped = true;
    }),
  };
  return vm;
}

function makeFactory(): {
  factory: VmFactory;
  calls: VmFactoryOptions[];
  vms: Array<GondolinVm & { close(): Promise<void> }>;
} {
  const calls: VmFactoryOptions[] = [];
  const vms: Array<GondolinVm & { close(): Promise<void> }> = [];
  const factory: VmFactory = async (options) => {
    calls.push(options);
    const vm = makeMockVm();
    vms.push(vm);
    return vm;
  };
  return { factory, calls, vms };
}

describe("withSandboxPiOverlayMounts", () => {
  it("prepends a .pi overlay when skill mounts sit under workspace .pi", () => {
    const guestWorkspacePath = "/workspace/slug";
    const workspaceHostPi = join("/tmp/oppi-sandbox-ws", ".pi");
    const mounts = withSandboxPiOverlayMounts(guestWorkspacePath, [
      {
        hostPath: "/host/skills/review",
        guestPath: "/workspace/slug/.pi/skills/review",
      },
    ]);

    expect(mounts[0]).toEqual({
      hostPath: SANDBOX_PI_OVERLAY_HOST_DIR,
      guestPath: `${guestWorkspacePath}/.pi`,
    });
    expect(mounts[0]).not.toEqual(expect.objectContaining({ hostPath: workspaceHostPi }));
    expect(mounts).toEqual([
      {
        hostPath: SANDBOX_PI_OVERLAY_HOST_DIR,
        guestPath: `${guestWorkspacePath}/.pi`,
      },
      {
        hostPath: "/host/skills/review",
        guestPath: "/workspace/slug/.pi/skills/review",
      },
    ]);

    const overlay = lstatSync(SANDBOX_PI_OVERLAY_HOST_DIR);
    expect(overlay.isSymbolicLink()).toBe(false);
    expect(overlay.isDirectory()).toBe(true);
    expect(overlay.mode & 0o777).toBe(0o700);
    const uid = process.getuid?.();
    if (uid !== undefined) expect(overlay.uid).toBe(uid);
  });
});

// ─── defaultVmFactory ───

describe("defaultVmFactory", () => {
  describe("a command after a host-side write", () => {
    /** Past gondolin's 1,000 ms guest cache, with room for the margin. */
    const SETTLED_MS = 1_200;

    async function bootVm(writeFile = async (): Promise<void> => undefined) {
      const guest = {
        fs: {
          mkdir: vi.fn(async () => undefined),
          writeFile,
          rename: vi.fn(async () => undefined),
          deleteFile: vi.fn(async () => undefined),
        },
        close: vi.fn(async () => undefined),
        stdin: [] as string[],
        exec: vi.fn(() =>
          Object.assign(Promise.resolve({ exitCode: 0, ok: true, stdout: "ran" }), {
            async *output() {
              yield { stream: "stdout" as const, data: Buffer.from("ran") };
            },
            write: (data: string) => void guest.stdin.push(data),
            end: () => void guest.stdin.push("<end>"),
          }),
        ),
      };
      vi.mocked(VM.create).mockResolvedValue(guest as never);
      const vm = await defaultVmFactory({
        hostCwd: "/nonexistent/oppi-sandbox-write",
        resolvedHostCwd: "/nonexistent/oppi-sandbox-write",
      });
      guest.exec.mockClear();
      return { vm, guest };
    }

    beforeEach(() => {
      vi.useFakeTimers();
    });
    afterEach(() => {
      vi.useRealTimers();
    });

    it("starts at once when nothing was written in the last second", async () => {
      const { vm, guest } = await bootVm();
      const first = vm.exec("true");
      expect(guest.exec).toHaveBeenCalledTimes(1);
      expect(first).toBe(guest.exec.mock.results[0]?.value);

      await vm.fs.writeFile("/workspace/a", "a");
      await vi.advanceTimersByTimeAsync(SETTLED_MS);
      vm.exec("true");
      expect(guest.exec).toHaveBeenCalledTimes(2);
    });

    it.each<[string, (vm: GondolinVm) => Promise<void> | undefined]>([
      ["writeFile", (vm) => vm.fs.writeFile("/workspace/a", "a")],
      ["rename", (vm) => vm.fs.rename?.("/workspace/a", "/workspace/b")],
      ["deleteFile", (vm) => vm.fs.deleteFile?.("/workspace/a")],
    ])("waits out the guest cache after %s, keeping its streams", async (_name, write) => {
      const { vm, guest } = await bootVm();
      await write(vm);
      await vi.advanceTimersByTimeAsync(400);

      const proc = vm.exec(["/bin/cat"], { stdin: true, stdout: "pipe", stderr: "pipe" });
      proc.write("one");
      proc.end();
      const output = (async () => {
        let text = "";
        for await (const chunk of proc.output()) text += chunk.data.toString();
        return text;
      })();
      await vi.advanceTimersByTimeAsync(600);
      expect(guest.exec).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(SETTLED_MS - 1_000);
      expect(guest.exec).toHaveBeenCalledTimes(1);
      expect(guest.stdin).toEqual(["one", "<end>"]);
      expect(await output).toBe("ran");
      expect((await proc).exitCode).toBe(0);
    });

    it("counts from the end of a write in flight, also one that fails", async () => {
      let failWrite!: (error: Error) => void;
      const { vm, guest } = await bootVm(
        () => new Promise((_resolve, reject) => (failWrite = reject)),
      );
      const write = vm.fs.writeFile("/workspace/a", "a");
      vm.exec("true");
      await vi.advanceTimersByTimeAsync(5_000);
      expect(guest.exec).not.toHaveBeenCalled();

      failWrite(new Error("short write"));
      await expect(write).rejects.toThrow("short write");
      await vi.advanceTimersByTimeAsync(1_000);
      expect(guest.exec).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(SETTLED_MS - 1_000);
      expect(guest.exec).toHaveBeenCalledTimes(1);
    });

    it("Stop during the wait ends a classic command at once, and nothing runs", async () => {
      const { vm, guest } = await bootVm();
      await vm.fs.writeFile("/workspace/a", "a");
      const stop = new AbortController();
      const run = createGondolinBashOps(vm, "/host").exec("true", "/host", {
        onData: () => undefined,
        signal: stop.signal,
      });
      stop.abort();
      await expect(run).rejects.toThrow("exec aborted");
      await vi.advanceTimersByTimeAsync(SETTLED_MS);
      expect(guest.exec).not.toHaveBeenCalled();
    });

    it("Stop, a timeout and cleanup during the wait end a durable command, and nothing runs", async () => {
      const { vm, guest } = await bootVm();
      await vm.fs.writeFile("/workspace/a", "a");
      const env = new GondolinExecutionEnv(vm, "w1", "/workspace");
      const stop = new AbortController();
      const stopped = env.exec("true", undefined, withAbortSignal(stop.signal, BACKGROUND_CONTEXT));
      stop.abort();
      expect(await stopped).toMatchObject({ ok: false, error: { code: "aborted" } });

      const timedOut = env.exec("true", { timeout: 0.1 }, BACKGROUND_CONTEXT);
      await vi.advanceTimersByTimeAsync(100);
      expect(await timedOut).toMatchObject({ ok: false, error: { code: "timeout" } });

      const cleaned = env.exec("true", undefined, BACKGROUND_CONTEXT);
      await env.cleanup(BACKGROUND_CONTEXT);
      expect(await cleaned).toMatchObject({ ok: false, error: { code: "aborted" } });

      await vi.advanceTimersByTimeAsync(SETTLED_MS);
      expect(guest.exec).not.toHaveBeenCalled();
    });

    it("Stop kills a running durable command at once, also right after a write", async () => {
      const { vm, guest } = await bootVm();
      let exit!: () => void;
      const exited = new Promise<void>((resolve) => (exit = resolve));
      guest.exec.mockImplementationOnce(
        () =>
          Object.assign(
            exited.then(() => ({ exitCode: 137, ok: false, stdout: "" })),
            {
              async *output() {
                yield { stream: "stdout" as const, data: Buffer.from("42 7\n") };
                await exited;
              },
              write: () => undefined,
              end: () => undefined,
            },
          ) as never,
      );
      const stop = new AbortController();
      const run = new GondolinExecutionEnv(vm, "w1", "/workspace").exec(
        "yes",
        undefined,
        withAbortSignal(stop.signal, BACKGROUND_CONTEXT),
      );
      await vi.advanceTimersByTimeAsync(0);
      expect(guest.exec).toHaveBeenCalledTimes(1);

      await vm.fs.writeFile("/workspace/a", "a");
      stop.abort();
      await vi.advanceTimersByTimeAsync(0);
      expect(guest.exec).toHaveBeenLastCalledWith(
        expect.arrayContaining(["oppi-kill", "42", "7"]),
        expect.anything(),
      );
      exit();
      expect(await run).toMatchObject({ ok: false, error: { code: "aborted" } });
    });
  });

  it("passes allowWebSockets: false into VM.create", async () => {
    const vm = {
      fs: {},
      exec: vi.fn(async () => ({ stdout: "/bin/bash\n" })),
    };
    vi.mocked(VM.create).mockResolvedValue(vm as never);

    await defaultVmFactory({
      hostCwd: "/nonexistent/oppi-sandbox-f6",
      resolvedHostCwd: "/nonexistent/oppi-sandbox-f6",
    });

    expect(VM.create).toHaveBeenCalledWith(
      expect.objectContaining({
        allowWebSockets: false,
        maxHttpBodyBytes: 64 * 1024 * 1024,
        maxHttpResponseBodyBytes: 64 * 1024 * 1024,
      }),
    );
  });

  it("overlays guest .pi so shadowed workspace .pi still exposes skill mounts", async () => {
    const vm = {
      fs: {},
      exec: vi.fn(async () => ({ stdout: "/bin/bash\n" })),
    };
    vi.mocked(VM.create).mockResolvedValue(vm as never);

    const guestWorkspacePath = "/workspace/deep-research";
    const overlayGuestPath = `${guestWorkspacePath}/.pi`;
    const skillMount = {
      hostPath: "/tmp/oppi-skill-deep-research",
      guestPath: `${overlayGuestPath}/skills/deep-research`,
      resolvedPath: "/tmp/oppi-skill-deep-research",
    };

    await defaultVmFactory({
      hostCwd: "/nonexistent/oppi-sandbox-ws",
      resolvedHostCwd: "/nonexistent/oppi-sandbox-ws",
      guestWorkspacePath,
      readonlyMounts: [skillMount],
    });

    const mounts = vi.mocked(VM.create).mock.calls.at(-1)?.[0]?.vfs?.mounts ?? {};
    expect(Object.keys(mounts)).toEqual(
      expect.arrayContaining([guestWorkspacePath, overlayGuestPath, skillMount.guestPath]),
    );
    expect(overlayGuestPath).toBe("/workspace/deep-research/.pi");
    // Read-only, and shadowed like the workspace (the class is an implementation detail).
    const overlay = mounts[overlayGuestPath] as { readonly: boolean };
    expect(overlay.readonly).toBe(true);
  });

  it("does not invent a .pi overlay when there are no skill mounts", async () => {
    const vm = {
      fs: {},
      exec: vi.fn(async () => ({ stdout: "/bin/bash\n" })),
    };
    vi.mocked(VM.create).mockResolvedValue(vm as never);

    const guestWorkspacePath = "/workspace/deep-research";
    await defaultVmFactory({
      hostCwd: "/nonexistent/oppi-sandbox-ws",
      resolvedHostCwd: "/nonexistent/oppi-sandbox-ws",
      guestWorkspacePath,
      readonlyMounts: [],
    });

    const mounts = vi.mocked(VM.create).mock.calls.at(-1)?.[0]?.vfs?.mounts ?? {};
    expect(Object.keys(mounts)).toEqual([guestWorkspacePath]);
  });

  it("mounts a Skill where its links led, and not one retargeted before the VM is built", async () => {
    vi.mocked(VM.create).mockResolvedValue({
      fs: {},
      exec: vi.fn(async () => ({ stdout: "/bin/bash\n" })),
      close: vi.fn(async () => undefined),
    } as never);
    // Not canonical on macOS (`/var` is a link), as a typed workspace folder may not be.
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-root-"));
    try {
      const hostCwd = join(root, "workspace");
      const skills = join(hostCwd, ".pi", "skills");
      mkdirSync(skills, { recursive: true });
      for (const name of ["direct", "chained", "racing", "raced"]) {
        mkdirSync(join(root, "shared", name), { recursive: true });
      }
      mkdirSync(join(root, "lib"));
      symlinkSync(join(root, "shared", "direct"), join(skills, "direct"));
      // A link whose text enters a folder and leaves it again, then a second link.
      symlinkSync("../../../lib/../alias", join(skills, "chained"));
      symlinkSync("shared/chained", join(root, "alias"));
      symlinkSync(join(root, "shared", "racing"), join(skills, "racing"));
      const local = new GondolinManager(async (options) => {
        // Between the manager's walk and the mount, as a second VM or a host process could.
        rmSync(join(skills, "racing"));
        symlinkSync(join(root, "shared", "raced"), join(skills, "racing"));
        return defaultVmFactory(options);
      });

      await local.ensureWorkspaceVm(
        makeWorkspace({ id: "w1" }),
        hostCwd,
        () => [],
        undefined,
        undefined,
        "/g",
      );

      const mounts = vi.mocked(VM.create).mock.calls.at(-1)?.[0]?.vfs?.mounts ?? {};
      expect(Object.keys(mounts).sort()).toEqual([
        "/g",
        "/g/.pi",
        "/g/.pi/skills/chained",
        "/g/.pi/skills/direct",
      ]);
      await local.stopAll();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  describe("host folders a mount contains", () => {
    let root: string;
    const previousHome = process.env.HOME;
    const previousDataDir = process.env.OPPI_DATA_DIR;

    beforeEach(() => {
      root = mkdtempSync(join(tmpdir(), "oppi-sandbox-hidden-"));
      vi.mocked(VM.create).mockResolvedValue({
        fs: {},
        exec: vi.fn(async () => ({ stdout: "/bin/bash\n" })),
      } as never);
    });

    afterEach(() => {
      process.env.HOME = previousHome;
      if (previousDataDir === undefined) delete process.env.OPPI_DATA_DIR;
      else process.env.OPPI_DATA_DIR = previousDataDir;
      rmSync(root, { recursive: true, force: true });
    });

    // Gondolin's shadow answers ENOENT by errno; its `code` string is not Node's.
    const missing = { errno: constants.errno.ENOENT };

    function writeFixture(path: string): void {
      mkdirSync(join(path, ".."), { recursive: true });
      writeFileSync(path, "secret");
    }

    async function workspaceMount(hostCwd: string) {
      await defaultVmFactory({ hostCwd, resolvedHostCwd: realpathSync(hostCwd) });
      const mounts = vi.mocked(VM.create).mock.calls.at(-1)?.[0]?.vfs?.mounts ?? {};
      return mounts["/workspace"] as {
        readdir(path: string): Promise<string[]>;
        stat(path: string): Promise<unknown>;
        open(path: string, flags: string): Promise<{ close(): Promise<void> }>;
        mkdir(path: string, options?: { recursive?: boolean }): Promise<unknown>;
        rename(from: string, to: string): Promise<void>;
        unlink(path: string): Promise<void>;
      };
    }

    it("hides ~/.config/oppi and ~/.config/gh from a workspace at ~/.config", async () => {
      const home = join(root, "home");
      process.env.HOME = home;
      delete process.env.OPPI_DATA_DIR;
      writeFixture(join(home, ".config", "oppi", "config.json"));
      writeFixture(join(home, ".config", "gh", "hosts.yml"));
      writeFixture(join(home, ".config", "gcloud", "credentials.db"));
      writeFixture(join(home, ".config", "git", "config"));

      const mount = await workspaceMount(join(home, ".config"));

      expect(await mount.readdir("/")).toEqual(["git"]);
      await expect(mount.stat("/oppi/config.json")).rejects.toMatchObject(missing);
      await expect(mount.stat("/OPPI/config.json")).rejects.toMatchObject(missing);
      await expect(mount.stat("/gh/hosts.yml")).rejects.toMatchObject(missing);
      await expect(mount.stat("/git/config")).resolves.toBeDefined();
    });

    it("gives the VM's ls filter the mount's own shadow", async () => {
      const home = join(root, "home");
      process.env.HOME = home;
      delete process.env.OPPI_DATA_DIR;
      writeFixture(join(home, ".config", "op", "config"));
      writeFixture(join(home, ".config", "git", "config"));

      const hostCwd = join(home, ".config");
      const vm = await defaultVmFactory({ hostCwd, resolvedHostCwd: realpathSync(hostCwd) });

      expect(vm.hidesWorkspacePath?.("/op/config")).toBe(true);
      expect(vm.hidesWorkspacePath?.("/git/config")).toBe(false);
    });

    it("hides an OPPI_DATA_DIR inside the mount but not a mount inside it", async () => {
      process.env.HOME = join(root, "home");
      const dataDir = join(root, "srv", "oppi-data");
      process.env.OPPI_DATA_DIR = dataDir;
      writeFixture(join(dataDir, "config.json"));
      writeFixture(join(dataDir, "worktrees", "w1", "wt", "README.md"));
      writeFixture(join(root, "srv", "app", "README.md"));

      const covering = await workspaceMount(join(root, "srv"));
      expect(await covering.readdir("/")).toEqual(["app"]);
      await expect(covering.stat("/oppi-data/config.json")).rejects.toMatchObject(missing);

      const worktree = await workspaceMount(join(dataDir, "worktrees", "w1", "wt"));
      expect(await worktree.readdir("/")).toEqual(["README.md"]);
    });

    describe("entries created through a link", () => {
      let srv: string;
      let dataDir: string;
      const denied = { errno: constants.errno.EACCES };

      // The links are what a guest's `ln -s` leaves on the host: it reports ENOENT for a link to
      // a hidden folder, and creates it.
      beforeEach(() => {
        process.env.HOME = join(root, "home");
        srv = join(root, "srv");
        dataDir = join(srv, "oppi-data");
        process.env.OPPI_DATA_DIR = dataDir;
        writeFixture(join(dataDir, "config.json"));
        writeFixture(join(srv, ".pi", "settings.json"));
        writeFixture(join(srv, "app", "README.md"));
      });

      it("refuses to create a file or folder in a hidden folder", async () => {
        symlinkSync("oppi-data", join(srv, "data"));
        symlinkSync(".pi", join(srv, "app", "pi"));
        // A hidden folder named only from the mount root is reached through a link to the root.
        symlinkSync(".", join(srv, "here"));
        const mount = await workspaceMount(srv);

        await expect(mount.open("/data/planted", "w")).rejects.toMatchObject(denied);
        await expect(mount.open("/DATA/planted", "a")).rejects.toMatchObject(denied);
        await expect(mount.open("/here/oppi-data/planted", "w")).rejects.toMatchObject(denied);
        await expect(mount.open("/app/pi/extensions/evil/package.json", "w")).rejects.toMatchObject(
          denied,
        );
        await expect(mount.mkdir("/data/a/b", { recursive: true })).rejects.toMatchObject(denied);
        await expect(mount.mkdir("/app/pi/extensions")).rejects.toMatchObject(denied);

        expect(readdirSync(dataDir)).toEqual(["config.json"]);
        expect(readdirSync(join(srv, ".pi"))).toEqual(["settings.json"]);
      });

      it("refuses to move an entry into a hidden folder", async () => {
        symlinkSync(".pi", join(srv, "pi"));
        symlinkSync("/etc", join(srv, "app", "etc"));
        const mount = await workspaceMount(srv);

        // A link the guest made would otherwise become a Skill folder the next VM mounts.
        await expect(mount.rename("/app/etc", "/pi/skills")).rejects.toMatchObject({
          errno: constants.errno.EXDEV,
        });
        await expect(mount.rename("/app/README.md", "/pi/README.md")).rejects.toMatchObject({
          errno: constants.errno.EXDEV,
        });

        expect(readdirSync(join(srv, ".pi"))).toEqual(["settings.json"]);
        expect(existsSync(join(srv, "app", "README.md"))).toBe(true);
      });

      it("refuses to write through a link whose target does not exist yet", async () => {
        symlinkSync("oppi-data/planted", join(srv, "file"));
        symlinkSync(".pi/extensions", join(srv, "folder"));
        const mount = await workspaceMount(srv);

        await expect(mount.open("/file", "w")).rejects.toThrow();
        await expect(mount.open("/folder/evil.ts", "w")).rejects.toThrow();
        await expect(mount.mkdir("/folder/evil", { recursive: true })).rejects.toThrow();

        expect(readdirSync(dataDir)).toEqual(["config.json"]);
        expect(readdirSync(join(srv, ".pi"))).toEqual(["settings.json"]);
      });

      it("does not let a rename land between a write's check and its open", async () => {
        // Once `a` is named `cur`, `cur/s/x` leads into `.pi`. Before that, `cur` is missing
        // and a write to it looks harmless.
        mkdirSync(join(srv, "a"));
        symlinkSync("../.pi", join(srv, "a", "s"));
        const mount = await workspaceMount(srv);

        const rename = mount.rename("/a", "/cur");
        const writes: Promise<string>[] = [];
        for (let n = 0; n < 50; n += 1) {
          writes.push(
            mount.open(`/cur/s/planted-${n}`, "w").then(
              async (handle) => {
                await handle.close();
                return "written";
              },
              () => "refused",
            ),
          );
          // One write per turn of the event loop, while the rename is on its way.
          await new Promise((resolve) => setImmediate(resolve));
        }
        await rename;

        expect(new Set(await Promise.all(writes))).toEqual(new Set(["refused"]));
        expect(readdirSync(join(srv, ".pi"))).toEqual(["settings.json"]);
      });

      it("creates, moves, and removes entries through a link that stays in view", async () => {
        symlinkSync("app", join(srv, "link"));
        symlinkSync("nowhere", join(srv, "app", "broken"));
        const mount = await workspaceMount(srv);

        await (await mount.open("/link/new.txt", "w")).close();
        await mount.mkdir("/link/sub/deep", { recursive: true });
        await (await mount.open("/fresh.txt", "w")).close();
        await mount.rename("/fresh.txt", "/link/sub/deep/moved.txt");
        await mount.unlink("/link/broken");

        expect(readdirSync(join(srv, "app")).sort()).toEqual(["README.md", "new.txt", "sub"]);
        expect(readFileSync(join(srv, "app", "sub", "deep", "moved.txt"), "utf8")).toBe("");
      });
    });
  });
});

// ─── GondolinManager ───

describe("GondolinManager", () => {
  let manager: GondolinManager;

  afterEach(async () => {
    if (manager) await manager.stopAll();
  });

  it("creates VM on first ensureWorkspaceVm call", async () => {
    const { factory, calls, vms } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    const vm = await manager.ensureWorkspaceVm(ws, "/home/user/project", () => []);

    expect(calls).toHaveLength(1);
    expect(calls[0].hostCwd).toBe("/home/user/project");
    expect(calls[0].allowedHosts).toBeUndefined();
    expect(vm).toBe(vms[0]);
  });

  it("returns same VM for repeated calls with same workspace", async () => {
    const { factory, calls } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    const vm1 = await manager.ensureWorkspaceVm(ws, "/home/user/project", () => []);
    const vm2 = await manager.ensureWorkspaceVm(ws, "/home/user/project", () => []);

    expect(vm1).toBe(vm2);
    expect(calls).toHaveLength(1);
  });

  it("creates separate VMs for different workspaces", async () => {
    const { factory, calls, vms } = makeFactory();
    manager = new GondolinManager(factory);

    const ws1 = makeWorkspace({ id: "w1" });
    const ws2 = makeWorkspace({ id: "w2" });
    const vm1 = await manager.ensureWorkspaceVm(ws1, "/path/a", () => []);
    const vm2 = await manager.ensureWorkspaceVm(ws2, "/path/b", () => []);

    expect(vm1).not.toBe(vm2);
    expect(calls).toHaveLength(2);
    expect(vms).toHaveLength(2);
  });

  it("coalesces concurrent startup calls for same workspace", async () => {
    const { factory, calls } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    const [vm1, vm2, vm3] = await Promise.all([
      manager.ensureWorkspaceVm(ws, "/path", () => []),
      manager.ensureWorkspaceVm(ws, "/path", () => []),
      manager.ensureWorkspaceVm(ws, "/path", () => []),
    ]);

    expect(vm1).toBe(vm2);
    expect(vm2).toBe(vm3);
    expect(calls).toHaveLength(1);
  });

  it("passes allowedHosts from sandboxConfig", async () => {
    const { factory, calls } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({
      id: "w1",
      sandboxConfig: { allowedHosts: ["api.example.com", "cdn.example.com"] },
    });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(calls[0].allowedHosts).toEqual(["api.example.com", "cdn.example.com"]);
  });

  it("leaves allowedHosts undefined by default to follow Gondolin", async () => {
    const { factory, calls } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(calls[0].allowedHosts).toBeUndefined();
  });

  it("labels the VM with the workspace id for gondolin list", async () => {
    const { factory, calls } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "ws-label" });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(calls[0].sessionLabel).toBe("ws-label");
  });
});

describe("workspace VM fingerprint reuse", () => {
  let manager: GondolinManager;

  afterEach(async () => {
    if (manager) await manager.stopAll();
  });

  it.each([
    {
      name: "allowedHosts",
      first: { sandboxConfig: { allowedHosts: ["api.example.com"] } },
      firstCwd: "/path",
      second: { sandboxConfig: { allowedHosts: ["cdn.example.com"] } },
      secondCwd: "/path",
    },
    {
      name: "hostCwd",
      first: {},
      firstCwd: "/path/a",
      second: {},
      secondCwd: "/path/b",
    },
  ])(
    "closes the old VM and boots a new one when $name changes",
    async ({ first, firstCwd, second, secondCwd }) => {
      const { factory, calls, vms } = makeFactory();
      manager = new GondolinManager(factory);

      const firstWs = makeWorkspace({ id: "w1", ...first });
      const firstVm = await manager.ensureWorkspaceVm(firstWs, firstCwd, () => []);
      const secondWs = makeWorkspace({ id: "w1", ...second });
      const secondVm = await manager.ensureWorkspaceVm(secondWs, secondCwd, () => []);

      expect(firstVm).toBe(vms[0]);
      expect(secondVm).toBe(vms[1]);
      expect(secondVm).not.toBe(firstVm);
      expect(vms[0].close).toHaveBeenCalledOnce();
      expect(calls).toHaveLength(2);
      expect(manager.getVm("w1")).toBe(vms[1]);
    },
  );

  it.each(["hostCwd", "allowedHosts", "extraEnv"])(
    "refuses a %s recycle while another conversation is busy",
    async (changed) => {
      const { factory, calls, vms } = makeFactory();
      manager = new GondolinManager(factory);
      const ws = makeWorkspace({ id: "w1", sandboxConfig: { allowedHosts: [] } });
      const vm = await manager.ensureWorkspaceVm(ws, "/path", () => [], {}, { LANG: "C" });
      manager.noteWorkspaceBusy("w1", "conversation-a");
      manager.noteWorkspaceBusy("w1", "conversation-b");
      manager.noteWorkspaceIdle("w1", "conversation-a");
      await expect(
        manager.ensureWorkspaceVm(
          changed === "allowedHosts"
            ? { ...ws, sandboxConfig: { allowedHosts: ["example.com"] } }
            : ws,
          changed === "hostCwd" ? "/different" : "/path",
          () => [],
          {},
          changed === "extraEnv" ? { LANG: "en_US" } : { LANG: "C" },
        ),
      ).rejects.toThrow(/Cannot recycle.*busy/i);
      expect(manager.getVm("w1")).toBe(vm);
      expect(vms[0].close).not.toHaveBeenCalled();
      expect(calls).toHaveLength(1);
    },
  );

  it("reuses the VM when the fingerprint is unchanged", async () => {
    const { factory, calls, vms } = makeFactory();
    manager = new GondolinManager(factory);

    const firstWs = makeWorkspace({
      id: "w1",
      sandboxConfig: { allowedHosts: ["api.example.com"], env: { FOO: "1" } },
    });
    const firstVm = await manager.ensureWorkspaceVm(
      firstWs,
      "/path",
      () => [],
      undefined,
      { FOO: "1" },
      "/workspace/slug",
    );

    const secondWs = makeWorkspace({
      id: "w1",
      sandboxConfig: { allowedHosts: ["api.example.com"], env: { FOO: "1" } },
    });
    const secondVm = await manager.ensureWorkspaceVm(
      secondWs,
      "/path",
      () => [],
      undefined,
      { FOO: "1" },
      "/workspace/slug",
    );

    expect(secondVm).toBe(firstVm);
    expect(vms[0].close).not.toHaveBeenCalled();
    expect(calls).toHaveLength(1);
  });

  it("closes the old VM when extraEnv changes", async () => {
    const { factory, vms } = makeFactory();
    manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    const firstVm = await manager.ensureWorkspaceVm(ws, "/path", () => [], undefined, { FOO: "1" });
    const afterEnv = await manager.ensureWorkspaceVm(ws, "/path", () => [], undefined, {
      FOO: "2",
    });

    expect(afterEnv).not.toBe(firstVm);
    expect(vms[0].close).toHaveBeenCalledOnce();
    expect(manager.getVm("w1")).toBe(vms[1]);
  });

  it("mounts the workspace .pi/skills entries at boot and keeps them for the VM's life", async () => {
    const { factory, calls, vms } = makeFactory();
    manager = new GondolinManager(factory);
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-"));
    try {
      const hostCwd = join(root, "workspace");
      const skills = join(hostCwd, ".pi", "skills");
      const elsewhere = join(root, "elsewhere", "linked");
      mkdirSync(join(skills, "alpha"), { recursive: true });
      mkdirSync(join(skills, ".hidden"), { recursive: true });
      mkdirSync(elsewhere, { recursive: true });
      symlinkSync(elsewhere, join(skills, "linked"));
      symlinkSync(join(root, "missing"), join(skills, "broken"));
      writeFileSync(join(skills, "loose.md"), "loose");
      const ws = makeWorkspace({ id: "w1" });

      const first = await manager.ensureWorkspaceVm(
        ws,
        hostCwd,
        () => [],
        undefined,
        undefined,
        "/g",
      );
      const expected = ["alpha", "linked"].map((name) => ({
        hostPath: join(skills, name),
        guestPath: `/g/.pi/skills/${name}`,
        resolvedPath: realpathSync(join(skills, name)),
      }));
      expect(calls[0]?.readonlyMounts).toEqual(expected);
      expect(first.skillMounts).toEqual(expected);

      // Mounts are not part of the VM's identity: a Skill added later waits for the next boot.
      mkdirSync(join(skills, "gamma"));
      const second = await manager.ensureWorkspaceVm(
        ws,
        hostCwd,
        () => [],
        undefined,
        undefined,
        "/g",
      );
      expect(second).toBe(first);
      expect(second.skillMounts).toEqual(expected);
      expect(calls).toHaveLength(1);
      expect(vms[0].close).not.toHaveBeenCalled();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("mounts nothing when .pi or .pi/skills is a symlink into the writable workspace", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-link-"));
    try {
      for (const linked of [".pi", ".pi/skills"]) {
        const { factory, calls } = makeFactory();
        const local = new GondolinManager(factory);
        const hostCwd = join(root, linked.replace("/", "-"), "workspace");
        // The guest can write this target, and plants an entry pointing at a host secret dir.
        const planted = join(hostCwd, "skill-src");
        mkdirSync(join(planted, "skills"), { recursive: true });
        symlinkSync(join(root, "secrets"), join(planted, "skills", "pwn"));
        symlinkSync(join(root, "secrets"), join(planted, "pwn"));
        mkdirSync(join(root, "secrets"), { recursive: true });
        if (linked === ".pi") symlinkSync(planted, join(hostCwd, ".pi"));
        else {
          mkdirSync(join(hostCwd, ".pi"), { recursive: true });
          symlinkSync(planted, join(hostCwd, ".pi", "skills"));
        }
        const vm = await local.ensureWorkspaceVm(
          makeWorkspace({ id: `w-${linked}` }),
          hostCwd,
          () => [],
          undefined,
          undefined,
          "/g",
        );
        expect(calls[0]?.readonlyMounts ?? []).toEqual([]);
        expect(vm.skillMounts).toEqual([]);
        await local.stopAll();
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("does not mount a .pi/skills entry that leads through a link in the writable workspace", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-chain-"));
    try {
      const hostCwd = join(root, "workspace");
      const skills = join(hostCwd, ".pi", "skills");
      const outside = join(root, "outside");
      mkdirSync(skills, { recursive: true });
      mkdirSync(join(outside, "real", "deep"), { recursive: true });
      mkdirSync(join(hostCwd, "skills", "kept"), { recursive: true });
      mkdirSync(join(hostCwd, "lib"));
      // The owner's links: into the workspace, straight out of it, out through a second link
      // out there, and out to a link that comes back into the workspace.
      symlinkSync("../../skills/kept", join(skills, "kept"));
      symlinkSync("../../lib/nested/skill", join(skills, "nested"));
      symlinkSync(join(outside, "real"), join(skills, "out"));
      symlinkSync(join(outside, "alias"), join(skills, "out-twice"));
      symlinkSync("real/deep", join(outside, "alias"));
      symlinkSync(join(outside, "back"), join(skills, "back"));
      symlinkSync(join(hostCwd, "skills", "kept"), join(outside, "back"));
      const mounted = async (): Promise<string[]> => {
        const { factory, calls } = makeFactory();
        const local = new GondolinManager(factory);
        await local.ensureWorkspaceVm(makeWorkspace({ id: "w1" }), hostCwd, () => []);
        await local.stopAll();
        return (calls[0]?.readonlyMounts ?? []).map((mount) => mount.hostPath);
      };

      // While the workspace folders are real, every entry that resolves is the owner's.
      expect(await mounted()).toEqual(
        ["back", "kept", "out", "out-twice"].map((name) => join(skills, name)),
      );

      // What the guest can do: swap the Skill's folder, or a folder above it, for a link.
      rmSync(join(hostCwd, "skills", "kept"), { recursive: true });
      symlinkSync("../../outside/real", join(hostCwd, "skills", "kept"));
      mkdirSync(join(outside, "skill"));
      symlinkSync(outside, join(hostCwd, "lib", "nested"));
      expect(await mounted()).toEqual(["out", "out-twice"].map((name) => join(skills, name)));
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("does not mount a .pi/skills entry that another sandbox's guest can change", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-cross-"));
    try {
      // Sandbox B shares Skills from a folder that sandbox A's workspace contains.
      const a = join(root, "a");
      const b = join(root, "b");
      const skills = join(b, ".pi", "skills");
      const outside = join(root, "outside");
      for (const dir of [
        join(skills, "local"),
        join(b, "skills", "kept"),
        join(a, "agent-skills", "skills", "covered"),
        join(a, ".pi", "skills", "hidden"),
        join(a, "sub", ".pi", "skills", "nested"),
        join(outside, "skill"),
        join(outside, "private"),
      ]) {
        mkdirSync(dir, { recursive: true });
      }
      symlinkSync("../../skills/kept", join(skills, "kept"));
      symlinkSync(join(outside, "skill"), join(skills, "out"));
      // Into A's folder: straight, through the owner's own link outside, into the `.pi` that
      // A's guest cannot touch, and into a `.pi` below a folder that it can rename.
      symlinkSync("../../../a/agent-skills/skills/covered", join(skills, "covered"));
      symlinkSync(join(outside, "alias"), join(skills, "covered-twice"));
      symlinkSync(join(a, "agent-skills", "skills", "covered"), join(outside, "alias"));
      symlinkSync(join(a, ".pi", "skills", "hidden"), join(skills, "a-hidden"));
      symlinkSync(join(a, "sub", ".pi", "skills", "nested"), join(skills, "a-nested"));
      const wsB = makeWorkspace({ id: "b", runtime: "sandbox", hostMount: b });
      const mounted = async (others: Workspace[]): Promise<string[]> => {
        const { factory, calls } = makeFactory();
        const local = new GondolinManager(factory);
        await local.ensureWorkspaceVm(wsB, b, () => [...others, wsB], undefined, undefined, "/g");
        await local.stopAll();
        return (calls[0]?.readonlyMounts ?? []).map((mount) => basename(mount.guestPath));
      };
      const sandboxA = makeWorkspace({ id: "a", runtime: "sandbox", hostMount: a });
      const owners = ["a-hidden", "kept", "local", "out"];
      const all = [...owners, "a-nested", "covered", "covered-twice"].sort();

      expect(await mounted([sandboxA])).toEqual(owners);
      // A host workspace on the same folder has no guest.
      expect(await mounted([{ ...sandboxA, runtime: "host" }])).toEqual(all);
      // Nor does a sandbox on B's own folder, or inside it, write what B's guest cannot.
      expect(await mounted([{ ...sandboxA, id: "twin", hostMount: b }])).toEqual(all);
      expect(await mounted([{ ...sandboxA, id: "inner", hostMount: join(b, "skills") }])).toEqual(
        all,
      );
      // One inside B's hidden `.pi` does: it can replace `.pi/skills` itself.
      expect(await mounted([{ ...sandboxA, id: "in-pi", hostMount: join(b, ".pi") }])).toEqual([]);

      // What A's guest can do: swap the shared Skill for a link to any host folder.
      rmSync(join(a, "agent-skills", "skills", "covered"), { recursive: true });
      symlinkSync(join(outside, "private"), join(a, "agent-skills", "skills", "covered"));
      expect(await mounted([sandboxA])).toEqual(owners);

      // A sandbox whose folder holds B's whole workspace can replace that too.
      const around = makeWorkspace({ id: "around", runtime: "sandbox", hostMount: root });
      expect(await mounted([around])).toEqual([]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("a .pi/skills entry that is another sandbox workspace's own folder", () => {
  it("is not mounted: that sandbox's guest writes the SKILL.md in it", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-skill-mounts-root-of-"));
    try {
      const a = join(root, "a");
      const b = join(root, "b");
      mkdirSync(a);
      mkdirSync(join(b, ".pi", "skills"), { recursive: true });
      symlinkSync(a, join(b, ".pi", "skills", "shared"));
      const wsB = makeWorkspace({ id: "b", runtime: "sandbox", hostMount: b });
      const mounted = async (runtime: Workspace["runtime"]): Promise<string[]> => {
        const { factory, calls } = makeFactory();
        const local = new GondolinManager(factory);
        const wsA = makeWorkspace({ id: "a", runtime, hostMount: a });
        await local.ensureWorkspaceVm(wsB, b, () => [wsA, wsB]);
        await local.stopAll();
        return (calls[0]?.readonlyMounts ?? []).map((mount) => mount.guestPath);
      };

      expect(await mounted("sandbox")).toEqual([]);
      // With no guest in that folder, the Skill is the owner's.
      expect(await mounted("host")).toEqual(["/workspace/.pi/skills/shared"]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("a sandbox workspace inside another sandbox workspace's folder", () => {
  let root: string;
  let outer: string;
  let inner: string;

  beforeEach(() => {
    // Not canonical on macOS (`/var` is a link), as a typed workspace folder may not be.
    root = mkdtempSync(join(tmpdir(), "oppi-nested-sandbox-"));
    outer = join(root, "a");
    inner = join(outer, "proj");
    mkdirSync(inner, { recursive: true });
    mkdirSync(join(root, "outside", "proj"), { recursive: true });
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  const sandbox = (id: string, name: string, hostMount: string): Workspace =>
    makeWorkspace({ id, name, runtime: "sandbox", hostMount });
  /** What the outer guest can do to the inner folder: `mv proj proj-old && ln -s ../outside proj`. */
  const swapInnerForLink = (): void => {
    renameSync(inner, join(outer, "proj-old"));
    symlinkSync("../outside", inner);
  };

  /** The folder the inner sandbox's VM mounts as its workspace, when it boots at `hostCwd`. */
  async function bootedOn(hostCwd: string, outerWorkspace: Workspace): Promise<string> {
    const { factory, calls } = makeFactory();
    const local = new GondolinManager(factory);
    const innerWorkspace = sandbox("b", "Inner", hostCwd);
    await local.ensureWorkspaceVm(innerWorkspace, hostCwd, () => [outerWorkspace, innerWorkspace]);
    await local.stopAll();
    return calls[0].resolvedHostCwd;
  }

  it("boots on real folders, and refuses a link the outer sandbox's guest can retarget", async () => {
    const outerSandbox = sandbox("a", "Outer", outer);
    expect(await bootedOn(inner, outerSandbox)).toBe(realpathSync(inner));

    swapInnerForLink();
    await expect(bootedOn(inner, outerSandbox)).rejects.toThrow(
      /"Inner" did not start: \S+\/a\/proj is a link .* the sandbox "Outer"/,
    );
    // A link earlier on the way is as good as the last name.
    symlinkSync(join(root, "outside"), join(outer, "via"));
    await expect(bootedOn(join(outer, "via", "proj"), outerSandbox)).rejects.toThrow(
      /\S+\/a\/via is a link .* the sandbox "Outer"/,
    );

    // The owner's links stay: one outside every sandbox folder, one in the outer sandbox's
    // hidden `.pi`, and any link while the outer workspace runs on the host, with no guest.
    symlinkSync(join(outer, "proj-old"), join(root, "alias"));
    expect(await bootedOn(join(root, "alias"), outerSandbox)).toBe(
      realpathSync(join(outer, "proj-old")),
    );
    mkdirSync(join(outer, ".pi"));
    symlinkSync(join(root, "outside"), join(outer, ".pi", "linked"));
    expect(await bootedOn(join(outer, ".pi", "linked"), outerSandbox)).toBe(
      realpathSync(join(root, "outside")),
    );
    expect(await bootedOn(inner, { ...outerSandbox, runtime: "host" })).toBe(
      realpathSync(join(root, "outside")),
    );
  });

  it("refuses a workspace folder swapped for a link while the VM is built", async () => {
    vi.mocked(VM.create).mockClear();
    const local = new GondolinManager(async (options) => {
      // Between the manager's walk and the mount, as the outer sandbox's running guest could.
      swapInnerForLink();
      return defaultVmFactory(options);
    });
    const innerWorkspace = sandbox("b", "Inner", inner);

    await expect(
      local.ensureWorkspaceVm(innerWorkspace, inner, () => [
        sandbox("a", "Outer", outer),
        innerWorkspace,
      ]),
    ).rejects.toThrow(/moved while its VM was starting/);

    expect(VM.create).not.toHaveBeenCalled();
    expect(local.isRunning("b")).toBe(false);
  });
});

describe("stopWorkspaceVm", () => {
  it("stops and removes VM", async () => {
    const { factory, vms } = makeFactory();
    const manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(manager.isRunning("w1")).toBe(true);
    await manager.stopWorkspaceVm("w1");

    expect(manager.isRunning("w1")).toBe(false);
    expect(manager.getVm("w1")).toBeUndefined();
    expect(vms[0].close).toHaveBeenCalledOnce();
  });

  it("is a no-op for unknown workspace", async () => {
    const { factory } = makeFactory();
    const manager = new GondolinManager(factory);

    // Should not throw
    await expect(manager.stopWorkspaceVm("nonexistent")).resolves.toBeUndefined();
  });

  it("closes a VM that is still booting when its workspace is stopped", async () => {
    const vm = makeMockVm();
    let finishBoot: () => void = () => {};
    const factory: VmFactory = () =>
      new Promise((resolve) => {
        finishBoot = () => resolve(vm);
      });
    const manager = new GondolinManager(factory);

    const booting = manager.ensureWorkspaceVm(makeWorkspace({ id: "w1" }), "/path", () => []);
    const stopped = manager.stopWorkspaceVm("w1");
    finishBoot();
    await booting;
    await stopped;

    expect(vm.close).toHaveBeenCalledOnce();
    expect(manager.isRunning("w1")).toBe(false);
  });

  it("stopAll closes a VM that is still booting", async () => {
    const vm = makeMockVm();
    let finishBoot: () => void = () => {};
    const factory: VmFactory = () =>
      new Promise((resolve) => {
        finishBoot = () => resolve(vm);
      });
    const manager = new GondolinManager(factory);

    const booting = manager.ensureWorkspaceVm(makeWorkspace({ id: "w1" }), "/path", () => []);
    const stopped = manager.stopAll();
    finishBoot();
    await booting;
    await stopped;

    expect(vm.close).toHaveBeenCalledOnce();
    expect(manager.isRunning("w1")).toBe(false);
  });

  it("stopping a workspace whose boot failed rejects only the booting caller", async () => {
    const factory: VmFactory = async () => {
      throw new Error("boot failed");
    };
    const manager = new GondolinManager(factory);

    const booting = manager.ensureWorkspaceVm(makeWorkspace({ id: "w1" }), "/path", () => []);
    const stopped = manager.stopWorkspaceVm("w1");

    await expect(booting).rejects.toThrow("boot failed");
    await expect(stopped).resolves.toBeUndefined();
  });

  it("allows re-creating VM after stop", async () => {
    const { factory, calls } = makeFactory();
    const manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    const vm1 = await manager.ensureWorkspaceVm(ws, "/path", () => []);
    await manager.stopWorkspaceVm("w1");
    const vm2 = await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(vm1).not.toBe(vm2);
    expect(calls).toHaveLength(2);

    await manager.stopAll();
  });
});

function makeIdleScheduler(): {
  schedule: IdleTeardownScheduler;
  fire: (index?: number) => Promise<void>;
  delays: number[];
  cancelled: boolean[];
} {
  const callbacks: Array<() => void | Promise<void>> = [];
  const delays: number[] = [];
  const cancelled: boolean[] = [];
  const schedule: IdleTeardownScheduler = (callback, delayMs) => {
    const index = callbacks.length;
    callbacks.push(callback);
    delays.push(delayMs);
    cancelled.push(false);
    return {
      cancel: () => {
        cancelled[index] = true;
      },
    };
  };
  return {
    schedule,
    fire: async (index = callbacks.length - 1) => {
      const callback = callbacks[index];
      if (!callback || cancelled[index]) return;
      await callback();
    },
    delays,
    cancelled,
  };
}

describe("workspace VM idle teardown", () => {
  it("closes the VM 15 minutes after the last busy session goes idle", async () => {
    const { factory, vms } = makeFactory();
    const scheduler = makeIdleScheduler();
    const manager = new GondolinManager(factory, {
      idleTeardownMs: WORKSPACE_VM_IDLE_TEARDOWN_MS,
      scheduleIdleTeardown: scheduler.schedule,
    });
    const ws = makeWorkspace({ id: "w1" });

    await manager.ensureWorkspaceVm(ws, "/path", () => []);
    manager.noteWorkspaceBusy("w1", "s1");
    manager.noteWorkspaceIdle("w1", "s1");

    expect(scheduler.delays).toEqual([WORKSPACE_VM_IDLE_TEARDOWN_MS]);
    expect(vms[0].close).not.toHaveBeenCalled();

    await scheduler.fire();

    expect(vms[0].close).toHaveBeenCalledOnce();
    expect(manager.isRunning("w1")).toBe(false);
  });

  it("cancels teardown when a session becomes busy before 15 minutes", async () => {
    const { factory, vms } = makeFactory();
    const scheduler = makeIdleScheduler();
    const manager = new GondolinManager(factory, {
      idleTeardownMs: WORKSPACE_VM_IDLE_TEARDOWN_MS,
      scheduleIdleTeardown: scheduler.schedule,
    });
    const ws = makeWorkspace({ id: "w1" });

    await manager.ensureWorkspaceVm(ws, "/path", () => []);
    manager.noteWorkspaceBusy("w1", "s1");
    manager.noteWorkspaceIdle("w1", "s1");
    manager.noteWorkspaceBusy("w1", "s1");

    await scheduler.fire();

    expect(scheduler.cancelled[0]).toBe(true);
    expect(vms[0].close).not.toHaveBeenCalled();
    expect(manager.isRunning("w1")).toBe(true);

    await manager.stopAll();
  });

  it("does not stop the VM when one session goes idle while another stays busy", async () => {
    const { factory, vms } = makeFactory();
    const scheduler = makeIdleScheduler();
    const manager = new GondolinManager(factory, {
      idleTeardownMs: WORKSPACE_VM_IDLE_TEARDOWN_MS,
      scheduleIdleTeardown: scheduler.schedule,
    });
    const ws = makeWorkspace({ id: "w1" });

    await manager.ensureWorkspaceVm(ws, "/path", () => []);
    manager.noteWorkspaceBusy("w1", "s1");
    manager.noteWorkspaceBusy("w1", "s2");
    manager.noteWorkspaceIdle("w1", "s1");

    expect(scheduler.delays).toEqual([]);
    await scheduler.fire();
    expect(vms[0].close).not.toHaveBeenCalled();
    expect(manager.isRunning("w1")).toBe(true);

    await manager.stopAll();
  });

  it("creates a new VM when ensureWorkspaceVm runs after idle teardown", async () => {
    const { factory, calls, vms } = makeFactory();
    const scheduler = makeIdleScheduler();
    const manager = new GondolinManager(factory, {
      idleTeardownMs: WORKSPACE_VM_IDLE_TEARDOWN_MS,
      scheduleIdleTeardown: scheduler.schedule,
    });
    const ws = makeWorkspace({ id: "w1" });

    const first = await manager.ensureWorkspaceVm(ws, "/path", () => []);
    manager.noteWorkspaceBusy("w1", "s1");
    manager.noteWorkspaceIdle("w1", "s1");
    await scheduler.fire();
    const second = await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(first).toBe(vms[0]);
    expect(second).toBe(vms[1]);
    expect(second).not.toBe(first);
    expect(calls).toHaveLength(2);
    expect(manager.getVm("w1")).toBe(vms[1]);

    await manager.stopAll();
  });
});

describe("stopAll", () => {
  it("stops all running VMs", async () => {
    const { factory, vms } = makeFactory();
    const manager = new GondolinManager(factory);

    const ws1 = makeWorkspace({ id: "w1" });
    const ws2 = makeWorkspace({ id: "w2" });
    await manager.ensureWorkspaceVm(ws1, "/a", () => []);
    await manager.ensureWorkspaceVm(ws2, "/b", () => []);

    expect(manager.isRunning("w1")).toBe(true);
    expect(manager.isRunning("w2")).toBe(true);

    await manager.stopAll();

    expect(manager.isRunning("w1")).toBe(false);
    expect(manager.isRunning("w2")).toBe(false);
    expect(vms[0].close).toHaveBeenCalledOnce();
    expect(vms[1].close).toHaveBeenCalledOnce();
  });

  it("handles stop errors gracefully", async () => {
    const factory: VmFactory = async () => ({
      fs: {
        access: vi.fn(async () => undefined),
        mkdir: vi.fn(async () => undefined),
        readFile: vi.fn(async () => Buffer.alloc(0)),
        writeFile: vi.fn(async () => undefined),
      },
      exec: vi.fn() as unknown as GondolinVm["exec"],
      close: vi.fn(async () => {
        throw new Error("boom");
      }),
    });
    const manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    // Should not throw despite stop() error
    await expect(manager.stopAll()).resolves.toBeUndefined();
    expect(manager.isRunning("w1")).toBe(false);
  });
});

describe("isRunning / getVm", () => {
  it("returns false / undefined before VM is created", () => {
    const { factory } = makeFactory();
    const manager = new GondolinManager(factory);

    expect(manager.isRunning("w1")).toBe(false);
    expect(manager.getVm("w1")).toBeUndefined();
  });

  it("returns true / VM after creation", async () => {
    const { factory, vms } = makeFactory();
    const manager = new GondolinManager(factory);

    const ws = makeWorkspace({ id: "w1" });
    await manager.ensureWorkspaceVm(ws, "/path", () => []);

    expect(manager.isRunning("w1")).toBe(true);
    expect(manager.getVm("w1")).toBe(vms[0]);

    await manager.stopAll();
  });
});

describe("sandboxMountShadow", () => {
  let root: string;
  const previousHome = process.env.HOME;
  const previousDataDir = process.env.OPPI_DATA_DIR;
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;

  beforeEach(() => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "oppi-sandbox-shadow-")));
    process.env.HOME = join(root, "home");
    mkdirSync(process.env.HOME, { recursive: true });
    delete process.env.OPPI_DATA_DIR;
    process.env.PI_CODING_AGENT_DIR = join(root, "home", ".pi", "agent");
  });

  afterEach(() => {
    process.env.HOME = previousHome;
    for (const [key, value] of [
      ["OPPI_DATA_DIR", previousDataDir],
      ["PI_CODING_AGENT_DIR", previousAgentDir],
    ] as const) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    rmSync(root, { recursive: true, force: true });
  });

  function repo(): string {
    const dir = join(root, "repo");
    mkdirSync(dir, { recursive: true });
    return dir;
  }

  it.each([
    [".env"],
    ["app/.env.local"],
    ["repo/.ssh/config"],
    ["repo/.SSH/config"],
    ["repo/.aws/credentials"],
    ["repo/.azure/msal_token_cache.json"],
    ["repo/private.pem"],
    ["repo/service.key"],
    ["certs/client.p12"],
    ["certs/client.pfx"],
    [".git-credentials"],
    ["app/.kube/config"],
    ["app/.docker/config.json"],
    ["home/.pgpass"],
    ["repo/.pypirc"],
    ["tools/auth.json"],
    ["tools/mcp-auth.json"],
    [".pi/settings.json"],
    ["packages/x/.pi/extensions/tool.ts"],
  ] as const)("hides %s anywhere in a project mount", (path) => {
    expect(sandboxMountShadow(repo())({ path: `/${path}` })).toBe(true);
  });

  it("shows ordinary project files, committed env templates, and a project .docker folder", () => {
    const hides = sandboxMountShadow(repo());
    for (const path of [
      "/README.md",
      "/src/config.ts",
      "/pem-notes.txt",
      "/.env.example",
      "/.env.template",
      "/.config/git/config",
      "/.docker/daemon.json",
      "/src/credentials.ts",
      "/design/tokens.json",
    ]) {
      expect(hides({ path }), path).toBe(false);
    }
  });

  // The sandbox asks the editor's own rule (`isCredentialPath`) about each path's host location,
  // so this table only has to show that the anchoring holds for every home credential store.
  it.each([
    [".docker/config.json"],
    [".password-store/github.gpg"],
    [".config/op/config"],
    [".config/gh/hosts.yml"],
    [".config/gcloud/application_default_credentials.json"],
    [".local/share/keyrings/login.keyring"],
    [".codex/auth.json"],
    [".claude/.credentials.json"],
    [".cargo/credentials.toml"],
    [".gem/credentials"],
    [".terraform.d/credentials.tfrc.json"],
    [".vault-token"],
    [".pi/agent/models.json"],
    [".config/oppi/config.json"],
  ] as const)("hides ~/%s, which the editor refuses, from a mount of the home", (path) => {
    const home = realpathSync(process.env.HOME!);
    const roots = {
      home,
      dataDir: join(home, ".config", "oppi"),
      agentDir: join(home, ".pi", "agent"),
    };
    expect(isCredentialPath(join(home, path), roots)).toBe(true);
    expect(sandboxMountShadow(home)({ path: `/${path}` })).toBe(true);
  });

  it("hides a credential store's contents from a mount at or inside it", () => {
    const cargo = join(process.env.HOME!, ".cargo");
    mkdirSync(join(cargo, "registry"), { recursive: true });
    expect(sandboxMountShadow(cargo)({ path: "/credentials.toml" })).toBe(true);
    expect(sandboxMountShadow(cargo)({ path: "/config.toml" })).toBe(false);
    const ssh = join(process.env.HOME!, ".ssh");
    mkdirSync(ssh, { recursive: true });
    expect(sandboxMountShadow(ssh)({ path: "/id_ed25519" })).toBe(true);
  });

  it("hides a PI_CODING_AGENT_DIR not named .pi whole, but not a mount inside it", () => {
    const agentDir = join(root, "srv", "pi-config");
    process.env.PI_CODING_AGENT_DIR = agentDir;
    mkdirSync(join(agentDir, "skills", "notes"), { recursive: true });

    const covering = sandboxMountShadow(join(root, "srv"));
    expect(covering({ path: "/pi-config" })).toBe(true);
    expect(covering({ path: "/pi-config/extensions/tool.ts" })).toBe(true);
    expect(covering({ path: "/Pi-Config/auth.json" })).toBe(true);
    expect(covering({ path: "/app/README.md" })).toBe(false);

    expect(sandboxMountShadow(join(agentDir, "skills", "notes"))({ path: "/SKILL.md" })).toBe(
      false,
    );
  });
});

describe("buildVmHttpHooks", () => {
  const publicHttpsProbe = {
    hostname: "example.com",
    ip: "93.184.216.34",
    family: 4 as const,
    port: 443,
    protocol: "https" as const,
  };

  it("passes omitted allowedHosts through to Gondolin's allow-all default", () => {
    const createHttpHooksSpy = vi.fn(createHttpHooks);

    buildVmHttpHooks(createHttpHooksSpy, {});

    expect(createHttpHooksSpy).toHaveBeenCalledWith({
      allowedHosts: undefined,
      secrets: undefined,
    });
  });

  it("passes an explicit empty allowedHosts list to Gondolin and denies all egress", async () => {
    const createHttpHooksSpy = vi.fn(createHttpHooks);

    const { httpHooks } = buildVmHttpHooks(createHttpHooksSpy, {
      allowedHosts: [],
    });

    expect(createHttpHooksSpy).toHaveBeenCalledWith({ allowedHosts: [], secrets: undefined });
    await expect(httpHooks.isIpAllowed?.(publicHttpsProbe)).resolves.toBe(false);
  });

  it("treats an empty allowedHosts list as deny-all via real createHttpHooks", async () => {
    const { httpHooks } = buildVmHttpHooks(createHttpHooks, {
      allowedHosts: [],
    });

    await expect(httpHooks.isIpAllowed?.(publicHttpsProbe)).resolves.toBe(false);
  });

  it("refuses a request before Gondolin resolves its hostname on the host", async () => {
    const { httpHooks } = buildVmHttpHooks(createHttpHooks, { allowedHosts: [] });

    // Gondolin checks the request policy before it resolves the guest's hostname on the host. A
    // deny-all workspace must answer there: its block then cannot become a 5 s stall (a slow host
    // resolver) or a 502 Bad Gateway (an offline host) instead of the refusal it owes the guest.
    for (const url of ["https://example.com/", "http://example.com/", "https://93.184.216.34/"]) {
      await expect(httpHooks.isRequestAllowed?.(new Request(url)), url).resolves.toBe(false);
    }
  });

  it("does not refuse requests when allowedHosts names hosts", async () => {
    const { httpHooks } = buildVmHttpHooks(createHttpHooks, { allowedHosts: ["api.example.com"] });

    await expect(
      httpHooks.isRequestAllowed?.(new Request("https://api.example.com/")),
    ).resolves.toBe(true);
  });

  it("preserves Gondolin host allowlists when allowedHosts is non-empty", async () => {
    const { httpHooks } = buildVmHttpHooks(createHttpHooks, {
      allowedHosts: ["api.example.com"],
    });

    await expect(
      httpHooks.isIpAllowed?.({
        hostname: "api.example.com",
        ip: "93.184.216.34",
        family: 4,
        port: 443,
        protocol: "https",
      }),
    ).resolves.toBe(true);
    await expect(httpHooks.isIpAllowed?.(publicHttpsProbe)).resolves.toBe(false);
  });

  it.each([
    {
      name: "omitted hosts",
      secret: { value: "sk-test" },
    },
    {
      name: "empty hosts",
      secret: { value: "sk-test", hosts: [] },
    },
    {
      name: "wildcard hosts",
      secret: { value: "sk-test", hosts: ["*"] },
    },
    {
      name: "mixed wildcard hosts",
      secret: { value: "sk-test", hosts: ["api.example.com", "*"] },
    },
    {
      name: "whitespace-padded wildcard hosts",
      secret: { value: "sk-test", hosts: [" * "] },
    },
    {
      name: "blank hosts",
      secret: { value: "sk-test", hosts: ["  "] },
    },
  ])("fails closed for a secret with $name", ({ secret }) => {
    const createHttpHooksSpy = vi.fn(createHttpHooks);

    expect(() =>
      buildVmHttpHooks(createHttpHooksSpy, {
        secrets: {
          API_KEY: secret as { value: string; hosts: string[] },
        },
      }),
    ).toThrow(/explicit non-wildcard host list/);
    expect(createHttpHooksSpy).not.toHaveBeenCalled();
  });

  it("passes an empty secrets object through without inventing hosts", () => {
    const createHttpHooksSpy = vi.fn(createHttpHooks);

    buildVmHttpHooks(createHttpHooksSpy, { secrets: {} });

    expect(createHttpHooksSpy).toHaveBeenCalledWith({
      allowedHosts: undefined,
      secrets: {},
    });
  });

  it("forwards an explicit secret host list as-is", () => {
    const createHttpHooksSpy = vi.fn(createHttpHooks);

    buildVmHttpHooks(createHttpHooksSpy, {
      allowedHosts: ["other.example.com"],
      secrets: {
        API_KEY: { value: "sk-test", hosts: ["api.example.com"] },
      },
    });

    expect(createHttpHooksSpy).toHaveBeenCalledWith({
      allowedHosts: ["other.example.com"],
      secrets: {
        API_KEY: { hosts: ["api.example.com"], value: "sk-test" },
      },
    });
  });
});

describe("isQemuAvailable", () => {
  it("returns a boolean", async () => {
    const result = await isQemuAvailable();
    expect(typeof result).toBe("boolean");
  });
});
