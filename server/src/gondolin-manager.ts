/**
 * Gondolin micro-VM lifecycle manager.
 *
 * One VM per workspace, shared across all sessions in that workspace.
 * VMs are lazily created on first access and stopped after 15 minutes
 * with no busy session, or on workspace teardown / server shutdown.
 */

import { chmodSync, lstatSync, mkdirSync, readdirSync, readlinkSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join, posix, relative, resolve, sep } from "node:path";
import type {
  CreateHttpHooksOptions,
  CreateHttpHooksResult,
  VM as SdkVm,
} from "@earendil-works/gondolin";
import { getAgentDir } from "@earendil-works/pi-coding-agent";
import { isCredentialPath, type ProtectedRoots } from "./shared/credential-paths.js";
import type { Workspace } from "./types.js";
import {
  GUEST_WORKSPACE,
  type GondolinProcess,
  type GondolinVm,
  type ReadonlyMount,
  type SkillMount,
} from "./gondolin-ops.js";
import { probeQemu } from "./host-facilities.js";
import { resolveHostPath } from "./host.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import { canonicalRealPath, isPathWithinRoot } from "./shared/path-utils.js";

/** Stop an idle sandbox workspace VM after 15 minutes with no busy session. */
export const WORKSPACE_VM_IDLE_TEARDOWN_MS = 15 * 60 * 1000;

export interface IdleTeardownHandle {
  cancel(): void;
}

export type IdleTeardownScheduler = (
  callback: () => void | Promise<void>,
  delayMs: number,
) => IdleTeardownHandle;

export interface GondolinManagerOptions {
  idleTeardownMs?: number;
  scheduleIdleTeardown?: IdleTeardownScheduler;
}

/**
 * Factory function that creates a Gondolin VM.
 *
 * Injected at construction so tests can substitute a mock without
 * importing the real gondolin SDK.
 */
export type VmFactory = (
  options: VmFactoryOptions,
) => Promise<GondolinVm & { close(): Promise<void> }>;

/**
 * Whether a mount hides a path, given relative to the mount root (`/`, `/src/a.ts`). Gondolin's
 * file layer also names its operation (`op`, and an open's `flags`): one that changes the mount
 * is asked about where its entry would land as well (`entryLanding`).
 */
export type SandboxMountShadow = (ctx: { path: string; op?: string; flags?: string }) => boolean;

/** Gondolin `ShadowProvider` operations that change nothing. Any other may create an entry. */
const READ_OPS = new Set(["stat", "lstat", "readdir", "access", "realpath", "readlink"]);

function readsOnly(op: string, flags: string | undefined): boolean {
  return READ_OPS.has(op) || (op === "open" && !/[wa+]/.test(flags ?? ""));
}

/** Whether nothing is at `path`, not even a link that does not resolve. */
function isMissing(path: string): boolean {
  try {
    lstatSync(path);
    return false;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    return code === "ENOENT" || code === "ENOTDIR";
  }
}

/**
 * Where an operation on the mount path `path` would put its entry, relative to the mount `root`
 * (canonical): the entry's folder with its symlinks resolved as far as the folder exists, then
 * the names not made yet. Null when that leaves the mount or a link on the way does not resolve.
 *
 * Gondolin rechecks a path after symlinks only when the path exists, and a file about to be
 * created does not. A guest can make `x -> .pi` (its `ln` fails, the link stays), and the host's
 * write of `x/extensions/evil/package.json` then lands in the hidden folder. The entry's own name
 * is not followed here: Gondolin refuses to create through a link with no target and rechecks
 * one that resolves, and a rename or unlink acts on the link itself.
 */
function entryLanding(root: string, path: string): string | null {
  const folder = posix.normalize(`/${path}`).split("/").filter(Boolean);
  const unmade = folder.splice(-1);
  for (;;) {
    const host = join(root, ...folder);
    const real = canonicalRealPath(host);
    if (real !== null) {
      if (!isPathWithinRoot(real, root)) return null;
      return [...relative(root, real).split(sep).filter(Boolean), ...unmade].join("/");
    }
    const name = folder.pop();
    if (name === undefined || !isMissing(host)) return null;
    unmade.unshift(name);
  }
}

/**
 * The shadow of a mount rooted at `hostRoot`, which hides from the guest:
 *
 * - every credential the file editor refuses (`isCredentialPath`), asked about the path's host
 *   location, so a workspace at `~/.config` hides `/gh` and `/gcloud`;
 * - every `.pi` folder: a project's Pi resources load on the host;
 * - Oppi's data directory (`~/.config/oppi`, or `OPPI_DATA_DIR`) and Pi's agent directory
 *   (`~/.pi`, or `PI_CODING_AGENT_DIR`), whole, when the mount contains them. Besides their
 *   credentials they hold the config, extensions, and Skills the host loads. A mount inside one
 *   (a managed worktree or sandbox folder in the data directory) gets nothing extra.
 *
 * The VM's mounts and the sandbox `ls` filter (`GondolinVm.hidesWorkspacePath`) use this one
 * rule. Roots resolve once, when the shadow is made; case is folded, as macOS volumes usually
 * are case-insensitive. The check runs before the operation. The VM's own operations cannot
 * swap a folder for a link between the two (`serializedProvider`); another host process can.
 * So code the host runs is never trusted for being hidden (`inSandboxMount`,
 * `sandbox-host-extensions.ts`).
 */
export function sandboxMountShadow(hostRoot: string): SandboxMountShadow {
  const root = canonicalRealPath(hostRoot) ?? resolve(hostRoot);
  const home = canonicalRealPath(homedir()) ?? homedir();
  const dataDir = resolve(process.env.OPPI_DATA_DIR?.trim() || join(home, ".config", "oppi"));
  const agentDir = resolve(getAgentDir());
  const roots: ProtectedRoots = {
    home,
    dataDir: canonicalRealPath(dataDir),
    agentDir: canonicalRealPath(agentDir),
  };
  const stateFolders = new Set<string>();
  for (const folder of [join(home, ".config", "oppi"), join(home, ".pi"), dataDir, agentDir]) {
    // Both where the folder sits and where a symlink there points.
    for (const candidate of [folder, canonicalRealPath(folder)]) {
      if (!candidate || !isPathWithinRoot(candidate, root)) continue;
      stateFolders.add(relative(root, candidate).split(sep).join("/").toLowerCase());
    }
  }
  const hides = (path: string): boolean => {
    const rel = posix.normalize(`/${path}`).slice(1);
    const folded = rel.toLowerCase();
    for (const folder of stateFolders) {
      if (folder === "" || folded === folder || folded.startsWith(`${folder}/`)) return true;
    }
    if (folded.split("/").includes(".pi")) return true;
    return isCredentialPath(join(root, rel), roots);
  };
  return ({ path, op, flags }) => {
    if (hides(path)) return true;
    if (op === undefined || readsOnly(op, flags)) return false;
    const landing = entryLanding(root, path);
    return landing === null || hides(landing);
  };
}

/** Guest path where Pi discovers selected skills. Must stay under workspace `.pi/skills`. */
function sandboxPiOverlayGuestPath(guestWorkspacePath: string): string {
  return posix.join(guestWorkspacePath, ".pi");
}

/** `$TMPDIR/oppi-sandbox-pi-overlay` is well-known; refuse planted symlinks or foreign owners. */
function ensureOwnerOnlyRealDirectory(path: string, errorMessage: string): void {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  const stat = lstatSync(path);
  if (stat.isSymbolicLink() || !stat.isDirectory()) {
    throw new Error(errorMessage);
  }
  const uid = process.getuid?.();
  if (uid !== undefined && stat.uid !== uid) {
    throw new Error(`${errorMessage}: owned by uid ${stat.uid}`);
  }
  chmodSync(path, 0o700);
}

/** Empty host `.pi/skills` tree so Gondolin can traverse to per-skill mounts. */
function sandboxPiOverlayHostDir(): string {
  const dir = join(tmpdir(), "oppi-sandbox-pi-overlay");
  ensureOwnerOnlyRealDirectory(
    dir,
    `Sandbox .pi overlay must be a real owner-only directory: ${dir}`,
  );
  ensureOwnerOnlyRealDirectory(
    join(dir, "skills"),
    `Sandbox .pi overlay skills dir must be a real owner-only directory: ${join(dir, "skills")}`,
  );
  return dir;
}

/**
 * Workspace ShadowProvider hides every `.pi` path. Skill mounts live under
 * `/workspace/<slug>/.pi/skills/<name>`, so guest bind-setup cannot traverse
 * `.pi` unless that exact prefix is a separate mount.
 */
export function withSandboxPiOverlayMounts(
  guestWorkspacePath: string,
  skillMounts: readonly SkillMount[],
): readonly (ReadonlyMount & Partial<SkillMount>)[] {
  if (skillMounts.length === 0) return skillMounts;
  const piGuestPath = sandboxPiOverlayGuestPath(guestWorkspacePath);
  return [{ hostPath: sandboxPiOverlayHostDir(), guestPath: piGuestPath }, ...skillMounts];
}

/** More symlinks than a real Skill path crosses; a longer chain is a loop. */
const MAX_SKILL_LINK_HOPS = 40;

/** A sandbox workspace's folder, canonical, with what its mount hides from its guest. */
interface GuestMount {
  /** The workspace's name, for a refusal the owner reads. */
  name: string;
  root: string;
  shadow: SandboxMountShadow;
}

function guestMount(name: string, hostCwd: string): GuestMount {
  return {
    name,
    root: canonicalRealPath(hostCwd) ?? resolve(hostCwd),
    shadow: sandboxMountShadow(hostCwd),
  };
}

/** Whether the guest of `mount` can replace the entry at `place`: below its root, not hidden. */
function guestCanReplace(place: string, { root, shadow }: GuestMount): boolean {
  return (
    place !== root && isPathWithinRoot(place, root) && !shadow({ path: relative(root, place) })
  );
}

/** The sandboxes whose guests must have no say in where a path leads (`ownerResolvedPath`). */
interface GuestSay {
  /** A symlink one of these guests can make or retarget stops the walk. */
  links: readonly GuestMount[];
  /** Any entry, link or folder, one of these guests can replace stops the walk. */
  entries: readonly GuestMount[];
}

/**
 * Where `ownerResolvedPath` ended: the link-free folder, or no path. `guest` is then the
 * sandbox that can replace the entry at `place`, and is absent when the path does not resolve.
 */
type OwnerPath = { path: string } | { path: null; place?: string; guest?: GuestMount };

/**
 * The folder `path` leads to, link-free, or none when a sandbox guest has a say in that. Each
 * name is checked in turn, the folders on the way included, against the two lists of `say`:
 *
 * - `links`: a symlink the guest can make or retarget, since it can swap a folder for a link
 *   as easily as the last name. A real folder there is fine: it lies inside that guest's
 *   workspace, and what the folder holds is the guest's to write anyway;
 * - `entries`: any entry, link or folder, the guest can replace. For a path whose content
 *   must be the owner's too, where the guest could rewrite the files of a real folder. So the
 *   folder reached must not be that guest's own workspace folder either: no guest can replace
 *   its root, but every guest writes the files in it.
 *
 * The walk must resolve as Gondolin resolves a mount root, which is Node's JS `realpathSync`:
 * a link's text is joined to the link's folder by name, so `lib/../skills/k` never visits
 * `lib`, and the walk starts over from `/`. `defaultVmFactory` compares the two results. A
 * runtime whose `realpathSync` is native (bun) follows `lib` first and would disagree.
 */
function ownerResolvedPath(path: string, say: GuestSay): OwnerPath {
  const names = (place: string): string[] => place.split(sep).filter(Boolean);
  let pending = names(resolve(path));
  // Always link-free, so a link's `..` can be resolved against it by name.
  let current: string = sep;
  for (let hops = 0; ;) {
    const name = pending.shift();
    if (name === undefined) {
      const place = canonicalRealPath(current) ?? current;
      const guest = say.entries.find((mount) => mount.root === place);
      return guest ? { path: null, place, guest } : { path: current };
    }
    const entry = join(current, name);
    try {
      const isLink = lstatSync(entry).isSymbolicLink();
      // Compared as the volume spells its folders: `hostCwd` may be typed in another case.
      const place = join(canonicalRealPath(current) ?? current, name);
      const guest =
        say.entries.find((mount) => guestCanReplace(place, mount)) ??
        (isLink ? say.links.find((mount) => guestCanReplace(place, mount)) : undefined);
      if (guest) return { path: null, place, guest };
      if (!isLink) {
        current = entry;
        continue;
      }
      if (++hops > MAX_SKILL_LINK_HOPS) return { path: null };
      pending = [...names(resolve(current, readlinkSync(entry))), ...pending];
      current = sep;
    } catch {
      return { path: null };
    }
  }
}

/**
 * The folder a sandbox's VM mounts as its workspace: `hostCwd`, link-free. Throws when a
 * symlink on the way sits where another sandbox's guest can replace it.
 *
 * A sandbox may lie inside another sandbox's folder. The outer guest can then rename the
 * inner folder and leave a link in its place (`mv proj old && ln -s ../../.. proj`), and the
 * inner VM's next boot would mount whatever the link names, read-write: `/`, the home folder.
 * A real folder on the way is fine. The outer guest can put one there too, but it lies inside
 * the outer folder, so the inner VM reaches nothing the outer guest does not already write.
 *
 * A folder that does not exist has no links to follow: Gondolin mounts the path as written,
 * and so does this.
 */
function sandboxWorkspaceRoot(
  hostCwd: string,
  own: GuestMount,
  others: readonly GuestMount[],
): string {
  const walked = ownerResolvedPath(hostCwd, { links: others, entries: [] });
  if (walked.path !== null) return walked.path;
  if (!walked.guest) return resolve(hostCwd);
  throw new Error(
    `Sandbox "${own.name}" did not start: ${walked.place} is a link on the way to its folder, ` +
      `and it lies in the folder of the sandbox "${walked.guest.name}", whose agent can point ` +
      `it at any folder on this computer. Replace the link with a real folder, or move ` +
      `"${own.name}" out of that folder.`,
  );
}

/** `workspace`'s mount at `hostCwd`, and every other sandbox workspace's, as storage lists them. */
function sandboxGuestMounts(
  workspace: Workspace,
  hostCwd: string,
  listWorkspaces: () => readonly Workspace[],
): { own: GuestMount; others: GuestMount[] } {
  return {
    own: guestMount(workspace.name, hostCwd),
    others: listWorkspaces()
      .filter((other) => other.runtime === "sandbox" && other.id !== workspace.id)
      .map((other) => guestMount(other.name, resolveHostPath(other.hostMount))),
  };
}

/**
 * Throws `sandboxWorkspaceRoot`'s refusal for a sandbox workspace about to start, before
 * anything makes its folder at `hostCwd`. A `mkdir` through an outer guest's link makes the
 * folder wherever the link points, and fails on a link to nothing with an error that names
 * no sandbox. The VM boot checks again, since the outer guest may be running in between.
 */
export function assertSandboxWorkspaceFolder(
  workspace: Workspace,
  hostCwd: string,
  listWorkspaces: () => readonly Workspace[],
): void {
  const { own, others } = sandboxGuestMounts(workspace, hostCwd, listWorkspaces);
  sandboxWorkspaceRoot(hostCwd, own, others);
}

/**
 * One read-only mount per entry of the workspace's `.pi/skills` that is a directory or a
 * symlink to one, at `<guest workspace>/.pi/skills/<entry>`. The guest cannot write `.pi` (the
 * workspace shadow hides it), so this listing is the owner's. Gondolin realpaths a mount root,
 * so a symlinked Skill directory (`.pi/skills/x -> ~/elsewhere/x`) mounts its target. Dot
 * entries and `node_modules` are skipped, as Pi's Skill walk skips them. Read once at VM boot.
 *
 * Where an entry leads is the owner's only while every link on the way is. An entry that
 * points into the workspace (`.pi/skills/x -> ../../skills/x`) mounts while `skills/x` is a
 * real folder there. Once the guest has made `skills` or `skills/x` a link, to `/` or anywhere
 * else, the entry is not mounted (`ownerResolvedPath`): the mount would show the guest whatever
 * host folder it named.
 *
 * The same holds across VMs. `others` are every other sandbox workspace, running or not: an
 * entry that is one's folder, lies in it, or is reached through it is not mounted, because that
 * guest could point it at any host folder or write the SKILL.md this VM's model reads. Not
 * covered: a sandbox workspace created, or moved onto a mounted Skill, after this VM booted,
 * until the next boot; and other host processes.
 *
 * A sandbox on this workspace's folder, or inside it where this guest writes too, is not one
 * of those: its guest writes nothing this VM's guest cannot. A link it plants is refused as
 * this workspace's own, and a swap while this VM boots by `defaultVmFactory`'s root check.
 * One inside this workspace's hidden `.pi` still counts.
 */
function sandboxSkillMounts(
  hostCwd: string,
  guestWorkspacePath: string,
  own: GuestMount,
  others: readonly GuestMount[],
): SkillMount[] {
  const piDir = join(hostCwd, ".pi");
  const skillsDir = join(piDir, "skills");
  const say: GuestSay = {
    // This guest is stopped while its VM boots, so its real folders stay what they are.
    links: [own],
    entries: others.filter((other) => other.root !== own.root && !guestCanReplace(other.root, own)),
  };
  let names: string[];
  try {
    // The listing is the owner's only while `.pi` and `.pi/skills` are real directories. A
    // symlink could point into the writable workspace, where the guest would plant entries
    // (`pwn -> ~/.ssh`) that the next boot mounts, outside the shadow's names.
    if (!lstatSync(piDir).isDirectory() || !lstatSync(skillsDir).isDirectory()) return [];
    names = readdirSync(skillsDir).sort();
  } catch {
    return [];
  }
  return names.flatMap((name) => {
    if (name.startsWith(".") || name === "node_modules") return [];
    const hostPath = join(skillsDir, name);
    try {
      if (!statSync(hostPath).isDirectory()) return [];
    } catch {
      // A broken symlink.
      return [];
    }
    const resolvedPath = ownerResolvedPath(hostPath, say).path;
    if (resolvedPath === null) {
      log.warn("gondolin.skill_mount.guest_link", { skill: name });
      return [];
    }
    const guestPath = posix.join(guestWorkspacePath, ".pi", "skills", name);
    return [{ hostPath, guestPath, resolvedPath }];
  });
}

export interface VmSecretDefinition {
  value: string;
  /** Explicit non-wildcard hosts this secret may be injected to. */
  hosts: string[];
}

export interface VmFactoryOptions {
  hostCwd: string;
  /**
   * `hostCwd` link-free, as `GondolinManager`'s walk left it (`sandboxWorkspaceRoot`). The
   * factory refuses to boot on a workspace mount whose root resolves elsewhere.
   */
  resolvedHostCwd: string;
  /** Guest path where hostCwd is mounted. Defaults to /workspace. */
  guestWorkspacePath?: string;
  allowedHosts?: string[];
  /** Secret definitions for host-mediated HTTP injection. Keys are env var names. */
  secrets?: Record<string, VmSecretDefinition>;
  /** Host paths to mount read-only at their guest paths: the workspace `.pi/skills` entries. */
  readonlyMounts?: readonly SkillMount[];
  /** Non-secret guest env such as PATH or LANG. Do not put provider credentials here. */
  extraEnv?: Record<string, string>;
  /** Shown by `gondolin list`. Prefer the workspace id. */
  sessionLabel?: string;
}

interface WorkspaceVmEntry {
  vm: GondolinVm & { close(): Promise<void> };
  fingerprint: string;
}

/** Canonical VM identity so workspace cwd/host/env changes recycle a stale VM. */
export function workspaceVmFingerprint(options: {
  hostCwd: string;
  guestWorkspacePath?: string;
  allowedHosts?: string[];
  extraEnv?: Record<string, string>;
}): string {
  const extraEnv = Object.fromEntries(
    Object.entries(options.extraEnv ?? {}).sort(([left], [right]) => left.localeCompare(right)),
  );

  return JSON.stringify({
    hostCwd: options.hostCwd,
    guestWorkspacePath: options.guestWorkspacePath ?? GUEST_WORKSPACE,
    allowedHosts: options.allowedHosts ?? null,
    extraEnv,
  });
}

function isExplicitNonWildcardHostList(hosts: string[] | undefined): hosts is string[] {
  if (!Array.isArray(hosts) || hosts.length === 0) return false;
  // Gondolin trims/lowercases hosts; " * " must not become allow-all.
  return hosts.every((host) => {
    const normalized = host.trim().toLowerCase();
    return normalized.length > 0 && !normalized.includes("*");
  });
}

function gondolinSecretsFrom(
  secrets: Record<string, VmSecretDefinition> | undefined,
): Record<string, { hosts: string[]; value: string }> | undefined {
  // Do not invent hosts from allowedHosts or ["*"]. Empty {} stays empty.
  if (!secrets) return undefined;

  return Object.fromEntries(
    Object.entries(secrets).map(([name, secret]) => {
      if (!isExplicitNonWildcardHostList(secret.hosts)) {
        throw new Error(`sandbox secret "${name}" requires an explicit non-wildcard host list`);
      }
      return [name, { hosts: secret.hosts, value: secret.value }];
    }),
  );
}

export function buildVmHttpHooks(
  createHttpHooks: (options?: CreateHttpHooksOptions) => CreateHttpHooksResult,
  options: Pick<VmFactoryOptions, "allowedHosts" | "secrets">,
): Pick<CreateHttpHooksResult, "httpHooks" | "env"> {
  const gondolinSecrets = gondolinSecretsFrom(options.secrets);

  const { httpHooks: baseHttpHooks, env } = createHttpHooks({
    allowedHosts: options.allowedHosts,
    secrets: gondolinSecrets,
  });

  // Keep the workspace contract explicit: [] means deny all network egress,
  // while undefined is never passed through as Gondolin's allow-all default.
  if (options.allowedHosts?.length === 0) {
    return {
      httpHooks: {
        ...baseHttpHooks,
        // Gondolin resolves the guest's hostname on the host before it applies `isIpAllowed`, so a
        // deny-all workspace that only set that one would answer from host DNS: a slow resolver
        // stalls the guest's request past its timeout, and an offline host turns the refusal into
        // 502 Bad Gateway. Refuse at the request policy, which Gondolin checks first.
        isRequestAllowed: async () => false,
        isIpAllowed: async () => false,
      },
      env,
    };
  }

  return { httpHooks: baseHttpHooks, env };
}

/** Runs `operation` once every operation queued before it has settled. */
type OperationQueue = <T>(operation: () => Promise<T>) => Promise<T>;

function operationQueue(): OperationQueue {
  let tail: Promise<unknown> = Promise.resolve();
  return (operation) => {
    const result = tail.then(operation);
    tail = result.catch(() => undefined);
    return result;
  };
}

/**
 * The provider operations that wait in the queue: Gondolin's asynchronous ones. Any other
 * method answers at once (the `Sync` twins, watchers, a provider's own helpers) and is passed
 * through, so a synchronous method Gondolin adds later does not start returning a Promise.
 */
const QUEUED_METHODS: ReadonlySet<string> = new Set([
  "open",
  "stat",
  "lstat",
  "readdir",
  "mkdir",
  "rmdir",
  "unlink",
  "rename",
  "link",
  "symlink",
  "readlink",
  "realpath",
  "access",
  "chmod",
  "truncate",
  "statfs",
  "readFile",
  "writeFile",
  "appendFile",
  "exists",
  "copyFile",
  "close",
]);

/**
 * `provider` with every asynchronous operation run through `queue`, one at a time.
 *
 * A mount checks a path (this module's shadow, then Gondolin's own containment check) and uses
 * it in a later system call. Gondolin runs the guest's requests one at a time for that reason
 * (`FsRpcService.handleRequest`), but the host's file tools call the same providers directly
 * (`vm.fs`), beside that queue. A guest rename could land between a host write's check and its
 * open: with `a/s -> ../.pi`, `mv a cur` while the host writes `cur/s/x` put `x` in `.pi`
 * about once per rename. Both callers reach a mount through this wrapper, so an operation's
 * check and its system call see no other operation of the VM in between.
 *
 * Not covered: another process on the host, and a second VM whose mount overlaps this one.
 * Only `QUEUED_METHODS` wait; no guest request uses the synchronous ones.
 */
function serializedProvider<P extends object>(provider: P, queue: OperationQueue): P {
  return new Proxy(provider, {
    get(target, key) {
      // The provider is its own receiver: its methods call each other, and must not wait
      // behind the operation they are part of.
      const value: unknown = Reflect.get(target, key, target);
      if (typeof value !== "function") return value;
      if (typeof key !== "string" || !QUEUED_METHODS.has(key)) return value.bind(target);
      return (...args: unknown[]) => queue(async () => Reflect.apply(value, target, args));
    },
  });
}

/**
 * `vm.fs` and `vm.exec`, where a command starts only once the guest sees the host's last write.
 *
 * Gondolin 0.14.0's `vm.fs` changes a mount on the host without telling the guest, whose kernel
 * keeps a file's old size and name for 1 s: a command right after an edit reads the file cut off
 * at its old size, and `sed -i` saves it that way. So a command waits for the writes in flight
 * when it is asked for, then until 1.1 s after the last one ended. `signal`, or `startSignal` for
 * a caller that kills its own guest process, ends the wait and the command never starts.
 * `skipHostWriteWait` is for the kill of a stopped command, which reads no mounted file.
 * Delete this and both options once Gondolin invalidates the guest's cache on a host write.
 */
function execAfterHostWrites(vm: SdkVm): Pick<GondolinVm, "fs" | "exec"> {
  const settleMs = 1_100;
  const inFlight = new Set<Promise<void>>();
  let lastWriteEnd = -Infinity;
  const settleLeft = (): number => lastWriteEnd + settleMs - performance.now();

  const { writeFile, rename, deleteFile } = vm.fs;
  const hostWrite =
    <A extends unknown[]>(write: (...args: A) => Promise<void>) =>
    (...args: A): Promise<void> => {
      const result = write.apply(vm.fs, args);
      const ended = (): void => {
        lastWriteEnd = performance.now();
        inFlight.delete(result);
      };
      inFlight.add(result);
      void result.then(ended, ended);
      return result;
    };

  return {
    fs: Object.assign(vm.fs, {
      writeFile: hostWrite(writeFile),
      rename: hostWrite(rename),
      deleteFile: hostWrite(deleteFile),
    }),
    exec: (args, options) => {
      if (options?.skipHostWriteWait || (inFlight.size === 0 && settleLeft() <= 0))
        return vm.exec(args, options);

      const signal = options?.signal ?? options?.startSignal;
      let proc: GondolinProcess | undefined;
      const queuedStdin: ((peer: GondolinProcess) => void)[] = [];
      const start = async (): Promise<void> => {
        await new Promise<void>((endWait) => {
          if (signal?.aborted) return endWait();
          const stop = (): void => endWait();
          signal?.addEventListener("abort", stop, { once: true });
          void Promise.allSettled(inFlight).then(() =>
            setTimeout(() => {
              signal?.removeEventListener("abort", stop);
              endWait();
            }, settleLeft()),
          );
        });
        if (signal?.aborted) throw new Error("exec aborted");
        proc = vm.exec(args, options);
        for (const send of queuedStdin) send(proc);
      };
      const started = start();
      const result = started.then(() => proc as GondolinProcess);
      void result.catch(() => undefined);
      return {
        then: (onfulfilled, onrejected) => result.then(onfulfilled, onrejected),
        async *output() {
          await started.catch(() => undefined);
          if (proc) yield* proc.output();
        },
        write(data) {
          if (proc) proc.write(data);
          else queuedStdin.push((peer) => peer.write(data));
        },
        end() {
          if (proc) proc.end();
          else queuedStdin.push((peer) => peer.end());
        },
      };
    },
  };
}

/**
 * Default factory using the real Gondolin SDK.
 *
 * Dynamically imports `@earendil-works/gondolin` so the module is
 * only required at runtime when sandbox mode is actually used.
 */
export async function defaultVmFactory(
  options: VmFactoryOptions,
): Promise<GondolinVm & { close(): Promise<void> }> {
  // Dynamic import — only loaded when sandbox mode is used.
  const { VM, RealFSProvider, ReadonlyProvider, ShadowProvider, createHttpHooks } =
    await import("@earendil-works/gondolin");

  const { httpHooks, env } = buildVmHttpHooks(createHttpHooks, options);

  // Build VFS mounts: workspace + the read-only Skill directories
  const workspaceGuestPath = options.guestWorkspacePath ?? GUEST_WORKSPACE;
  const workspaceShadow = sandboxMountShadow(options.hostCwd);
  // One queue for all of this VM's mounts: a Skill mount can lie inside the workspace.
  const queue = operationQueue();
  const workspaceReal = new RealFSProvider(options.hostCwd);
  // The provider resolved the folder's links again, after the walk that approved them
  // (`sandboxWorkspaceRoot`). Another sandbox's guest may have swapped a folder on the way for
  // a link in between, and this mount is read-write. The next start names that sandbox.
  if (workspaceReal.rootPath !== options.resolvedHostCwd) {
    throw new Error(
      `The sandbox folder ${options.hostCwd} moved while its VM was starting: it now leads to ` +
        `${workspaceReal.rootPath}. Start the session again.`,
    );
  }
  const workspaceProvider = serializedProvider(
    new ShadowProvider(workspaceReal, {
      shouldShadow: workspaceShadow,
      writeMode: "deny",
    }),
    queue,
  );

  const mounts: Record<
    string,
    | InstanceType<typeof RealFSProvider>
    | InstanceType<typeof ReadonlyProvider>
    | InstanceType<typeof ShadowProvider>
  > = {
    [workspaceGuestPath]: workspaceProvider,
  };
  const readonlyMounts = withSandboxPiOverlayMounts(
    workspaceGuestPath,
    options.readonlyMounts ?? [],
  );
  for (const mount of readonlyMounts) {
    const real = new RealFSProvider(mount.hostPath);
    // The provider resolved the entry's links again, after the walk that approved it
    // (`ownerResolvedPath`). Something on the host may have retargeted one in between, so a
    // root that is not the folder the walk reached is left out.
    if (mount.resolvedPath !== undefined && real.rootPath !== mount.resolvedPath) {
      log.warn("gondolin.skill_mount.root_moved", { guestPath: mount.guestPath });
      continue;
    }
    // Skill directories hide the same secret-bearing names the workspace does: a Skill
    // folder can hold `.env` or a key, or be the workspace root itself.
    mounts[mount.guestPath] = serializedProvider(
      new ShadowProvider(new ReadonlyProvider(real), {
        shouldShadow: sandboxMountShadow(real.rootPath),
        writeMode: "deny",
      }),
      queue,
    );
  }

  // Merge httpHooks env (secret placeholders) with workspace-level extra env.
  const mergedEnv = options.extraEnv ? { ...env, ...options.extraEnv } : env;

  // Gondolin defaults (64 MiB). Set explicitly so guest HTTP bodies stay capped.
  const guestMaxHttpBodyBytes = 64 * 1024 * 1024;

  const vm = await VM.create({
    vfs: { mounts },
    httpHooks,
    env: mergedEnv,
    allowWebSockets: false,
    maxHttpBodyBytes: guestMaxHttpBodyBytes,
    maxHttpResponseBodyBytes: guestMaxHttpBodyBytes,
    ...(options.sessionLabel ? { sessionLabel: options.sessionLabel } : {}),
  });

  const { fs, exec } = execAfterHostWrites(vm);
  const shellProbe = await exec(["/bin/sh", "-lc", "command -v bash || true"]);
  const shellPath = shellProbe.stdout.trim() || "/bin/sh";

  return {
    id: vm.id,
    fs,
    exec,
    close: () => vm.close(),
    shellPath,
    hidesWorkspacePath: (path: string) => workspaceShadow({ path }),
  };
}

const log = createLogger({ base: { component: "gondolin_manager" } });

function defaultIdleTeardownScheduler(
  callback: () => void | Promise<void>,
  delayMs: number,
): IdleTeardownHandle {
  const timer = setTimeout(() => {
    void callback();
  }, delayMs);
  return {
    cancel: () => clearTimeout(timer),
  };
}

export class GondolinManager {
  /** workspaceId → running VM plus the config fingerprint it was booted with */
  private vms = new Map<string, WorkspaceVmEntry>();
  /** workspaceId → in-flight startup promise (prevents double-start) */
  private starting = new Map<string, Promise<GondolinVm & { close(): Promise<void> }>>();
  /** workspaceId → session IDs currently in a busy turn */
  private busySessions = new Map<string, Set<string>>();
  /** workspaceId → pending idle stop */
  private idleTimers = new Map<string, IdleTeardownHandle>();
  private readonly factory: VmFactory;
  private readonly idleTeardownMs: number;
  private readonly scheduleIdleTeardown: IdleTeardownScheduler;

  constructor(factory: VmFactory = defaultVmFactory, options: GondolinManagerOptions = {}) {
    this.factory = factory;
    this.idleTeardownMs = options.idleTeardownMs ?? WORKSPACE_VM_IDLE_TEARDOWN_MS;
    this.scheduleIdleTeardown = options.scheduleIdleTeardown ?? defaultIdleTeardownScheduler;
  }

  /**
   * Return an existing VM for this workspace, or create one.
   *
   * Concurrent calls for the same workspace coalesce onto a single
   * startup promise to avoid spinning up duplicate VMs. A later call with a
   * different workspace cwd/host/env fingerprint closes the old VM and boots a new one.
   * The VM's `.pi/skills` mounts (`sandboxSkillMounts`) are read at boot and recorded on the
   * VM as `skillMounts`; they are not part of that identity, so a Skill added later appears
   * at the next boot. `listWorkspaces` is read at each boot: the other sandbox workspaces'
   * folders decide which Skills mount, and whether the workspace folder itself may
   * (`sandboxWorkspaceRoot`); a refused boot rejects with an error that names the sandbox.
   */
  async ensureWorkspaceVm(
    workspace: Workspace,
    hostCwd: string,
    listWorkspaces: () => readonly Workspace[],
    secrets?: Record<string, VmSecretDefinition>,
    extraEnv?: Record<string, string>,
    guestWorkspacePath?: string,
  ): Promise<GondolinVm> {
    const id = workspace.id;
    const fingerprint = workspaceVmFingerprint({
      hostCwd,
      guestWorkspacePath,
      allowedHosts: workspace.sandboxConfig?.allowedHosts,
      extraEnv,
    });

    // Already starting — coalesce even if this call wants a different fingerprint.
    const inflight = this.starting.get(id);
    if (inflight) return inflight;

    const existing = this.vms.get(id);
    if (existing) {
      if (existing.fingerprint === fingerprint) return existing.vm;
      if (this.hasBusySession(id)) {
        throw new Error(
          `Cannot recycle sandbox workspace VM ${id} while sessions are busy; stop them before changing its configuration`,
        );
      }
      await this.stopWorkspaceVm(id);
    }

    const inflightAfterStop = this.starting.get(id);
    if (inflightAfterStop) return inflightAfterStop;

    // The boot registers its VM itself, so a stop that waited on `starting` finds it in `vms`.
    const promise = this.startVm(
      workspace,
      hostCwd,
      listWorkspaces,
      secrets,
      extraEnv,
      guestWorkspacePath,
    ).then((vm) => {
      this.vms.set(id, { vm, fingerprint });
      return vm;
    });
    this.starting.set(id, promise);

    try {
      return await promise;
    } finally {
      this.starting.delete(id);
    }
  }

  /**
   * A busy sandbox session in this workspace cancels idle teardown.
   * Called from the session-status path; this module does not import sessions.ts.
   */
  noteWorkspaceBusy(workspaceId: string, sessionId: string): void {
    let sessions = this.busySessions.get(workspaceId);
    if (!sessions) {
      sessions = new Set();
      this.busySessions.set(workspaceId, sessions);
    }
    sessions.add(sessionId);
    this.clearIdleTimer(workspaceId);
  }

  /**
   * When this session has stopped, start the 15-minute idle timer if no other
   * session in the workspace still holds the VM.
   */
  noteWorkspaceIdle(workspaceId: string, sessionId: string): void {
    const sessions = this.busySessions.get(workspaceId);
    sessions?.delete(sessionId);
    if (sessions && sessions.size === 0) this.busySessions.delete(workspaceId);
    if (this.hasBusySession(workspaceId)) return;
    this.armIdleTimer(workspaceId);
  }

  async stopWorkspaceVm(workspaceId: string): Promise<void> {
    this.clearIdleTimer(workspaceId);
    // A VM still booting is not in `vms` yet. Let the boot land, then close it below; returning
    // here would leave it running with nothing to stop it. A failed boot has no VM to stop.
    await this.starting.get(workspaceId)?.catch(() => undefined);
    const existing = this.vms.get(workspaceId);
    if (!existing) return;

    this.vms.delete(workspaceId);
    log.info("gondolin.vm_stopping", { workspaceId });

    try {
      await existing.vm.close();
    } catch (err) {
      log.error("gondolin.vm_stop.failed", {
        workspaceId,
        error: safeErrorMessage(err),
      });
    }
  }

  async stopAll(): Promise<void> {
    const ids = new Set([...this.vms.keys(), ...this.starting.keys()]);
    await Promise.allSettled([...ids].map((id) => this.stopWorkspaceVm(id)));
  }

  isRunning(workspaceId: string): boolean {
    return this.vms.has(workspaceId);
  }

  getVm(workspaceId: string): GondolinVm | undefined {
    return this.vms.get(workspaceId)?.vm;
  }

  private hasBusySession(workspaceId: string): boolean {
    return (this.busySessions.get(workspaceId)?.size ?? 0) > 0;
  }

  private armIdleTimer(workspaceId: string): void {
    if (this.idleTimers.has(workspaceId)) return;
    if (!this.vms.has(workspaceId) && !this.starting.has(workspaceId)) return;
    const handle = this.scheduleIdleTeardown(
      () => this.onIdleTeardown(workspaceId),
      this.idleTeardownMs,
    );
    this.idleTimers.set(workspaceId, handle);
  }

  private clearIdleTimer(workspaceId: string): void {
    const handle = this.idleTimers.get(workspaceId);
    if (!handle) return;
    handle.cancel();
    this.idleTimers.delete(workspaceId);
  }

  private async onIdleTeardown(workspaceId: string): Promise<void> {
    this.idleTimers.delete(workspaceId);
    // Do not stop mid-turn if a session became busy after the timer was queued.
    if (this.hasBusySession(workspaceId)) return;
    await this.stopWorkspaceVm(workspaceId);
  }

  private async startVm(
    workspace: Workspace,
    hostCwd: string,
    listWorkspaces: () => readonly Workspace[],
    secrets?: Record<string, VmSecretDefinition>,
    extraEnv?: Record<string, string>,
    guestWorkspacePath?: string,
  ): Promise<GondolinVm & { close(): Promise<void> }> {
    const allowedHosts = workspace.sandboxConfig?.allowedHosts;
    const { own, others } = sandboxGuestMounts(workspace, hostCwd, listWorkspaces);
    const resolvedHostCwd = sandboxWorkspaceRoot(hostCwd, own, others);
    const readonlyMounts = sandboxSkillMounts(
      hostCwd,
      guestWorkspacePath ?? GUEST_WORKSPACE,
      own,
      others,
    );
    log.info("gondolin.vm_starting", {
      workspaceId: workspace.id,
      cwd: hostCwd,
      allowedHosts,
      roMounts: readonlyMounts.length,
    });

    const vm = await this.factory({
      hostCwd,
      resolvedHostCwd,
      guestWorkspacePath,
      allowedHosts,
      secrets,
      readonlyMounts,
      extraEnv,
      sessionLabel: workspace.id,
    });

    log.info("gondolin.vm_ready", { workspaceId: workspace.id });
    return Object.assign(vm, { skillMounts: readonlyMounts });
  }
}

/**
 * Check whether QEMU is available on the host: `qemu-system-aarch64` (or `qemu-system-x86_64` on
 * Intel) on PATH answers `--version` (`probeQemu`, which bounds each run).
 */
export async function isQemuAvailable(): Promise<boolean> {
  return (await probeQemu()) === "installed";
}
