import { lstatSync, type Stats } from "node:fs";
import type { Socket } from "node:net";
import { dirname, resolve, sep } from "node:path";
import type { VaultPaths } from "./paths.js";

type PeerUidReader = (fd: number) => number | undefined;

let cachedBunReader: PeerUidReader | null | undefined;

interface BunFfiModule {
  FFIType: { i32: number; ptr: number };
  dlopen: (
    path: string,
    symbols: Record<string, { args: number[]; returns: number }>,
  ) => { symbols: Record<string, unknown> };
}

async function loadBunReader(): Promise<PeerUidReader | null> {
  if (cachedBunReader !== undefined) return cachedBunReader;
  try {
    const bunFfiSpecifier = "bun:ffi";
    const ffi = (await import(bunFfiSpecifier)) as BunFfiModule;
    const library = ffi.dlopen("/usr/lib/libSystem.B.dylib", {
      getpeereid: {
        args: [ffi.FFIType.i32, ffi.FFIType.ptr, ffi.FFIType.ptr],
        returns: ffi.FFIType.i32,
      },
    });
    const getpeereid = library.symbols.getpeereid as
      ((fd: number, uid: Uint32Array, gid: Uint32Array) => number) | undefined;
    if (typeof getpeereid !== "function") {
      cachedBunReader = null;
      return null;
    }
    cachedBunReader = (fd: number): number | undefined => {
      const uid = new Uint32Array(1);
      const gid = new Uint32Array(1);
      return getpeereid(fd, uid, gid) === 0 ? uid[0] : undefined;
    };
    return cachedBunReader;
  } catch {
    cachedBunReader = null;
    return null;
  }
}

export type VaultSocketPathCheck =
  { trusted: true } | { trusted: false; missing: boolean; reason: string };

function inspect(path: string): { stat?: Stats; code?: string } {
  try {
    return { stat: lstatSync(path) };
  } catch (error) {
    return { code: (error as NodeJS.ErrnoException).code };
  }
}

function untrusted(reason: string): VaultSocketPathCheck {
  return { trusted: false, missing: false, reason };
}

function missing(reason: string): VaultSocketPathCheck {
  return { trusted: false, missing: true, reason };
}

/**
 * Verify the broker socket path itself before connecting, without following symlinks.
 *
 * Real custody layout (README): every ancestor of `run/` is root-owned and not group/other
 * writable, `run/` is owned by the role uid and not group/other writable, and the socket is a
 * real socket owned by the role uid. Only the role user (or root) can then have bound it, and the
 * owner cannot unlink or replace it between this check and connect. Works on Node with node:fs;
 * Bun additionally checks the connected peer with getpeereid.
 *
 * The explicit test layout keeps the socket/run-dir checks but skips the root-owned ancestor
 * chain because it runs as the current user in a temp folder.
 */
export function verifyVaultSocketPath(
  paths: VaultPaths | undefined,
  socketPath: string,
  expectedRoleUid: number,
): VaultSocketPathCheck {
  if (!Number.isInteger(expectedRoleUid) || expectedRoleUid < 0) {
    return untrusted("expected vault role uid is invalid");
  }
  const testLayout = paths?.mode === "test";
  if (!testLayout && !paths) return untrusted("vault paths are unknown");
  const resolvedSocket = resolve(socketPath);
  const runDir = resolve(paths ? paths.runDir : dirname(resolvedSocket));
  if (dirname(resolvedSocket) !== runDir) {
    return untrusted("socket is not directly inside the vault run directory");
  }

  if (testLayout) {
    const run = inspect(runDir);
    if (run.code === "ENOENT" || run.code === "ENOTDIR")
      return missing("vault run directory is missing");
    if (!run.stat) return untrusted("vault run directory could not be inspected");
    if (run.stat.isSymbolicLink() || !run.stat.isDirectory()) {
      return untrusted("vault run directory is not a real directory");
    }
    if (run.stat.uid !== expectedRoleUid) {
      return untrusted("vault run directory is not owned by the vault role user");
    }
    if ((run.stat.mode & 0o022) !== 0) {
      return untrusted("vault run directory is writable by group or others");
    }
  } else {
    const root = inspect(sep);
    if (!root.stat) return untrusted(`vault path ${sep} could not be inspected`);
    if (root.stat.isSymbolicLink() || !root.stat.isDirectory()) {
      return untrusted(`vault path ${sep} is not a real directory`);
    }
    if ((root.stat.mode & 0o022) !== 0) {
      return untrusted(`vault path ${sep} is writable by group or others`);
    }
    if (root.stat.uid !== 0) {
      return untrusted(`vault parent directory ${sep} is not owned by root`);
    }
    const components = runDir.split(sep).filter(Boolean);
    if (components.length === 0) return untrusted("vault run directory is invalid");
    let prefix: string = sep;
    for (const component of components) {
      prefix = prefix === sep ? `${sep}${component}` : `${prefix}${sep}${component}`;
      const entry = inspect(prefix);
      if (entry.code === "ENOENT" || entry.code === "ENOTDIR") {
        return missing("vault runtime directory is missing");
      }
      if (!entry.stat) return untrusted(`vault path ${prefix} could not be inspected`);
      if (entry.stat.isSymbolicLink() || !entry.stat.isDirectory()) {
        return untrusted(`vault path ${prefix} is not a real directory`);
      }
      if ((entry.stat.mode & 0o022) !== 0) {
        return untrusted(`vault path ${prefix} is writable by group or others`);
      }
      const isRunDir = prefix === runDir;
      const expectedUid = isRunDir ? expectedRoleUid : 0;
      if (entry.stat.uid !== expectedUid) {
        return untrusted(
          isRunDir
            ? "vault run directory is not owned by the vault role user"
            : `vault parent directory ${prefix} is not owned by root`,
        );
      }
    }
  }

  const socket = inspect(resolvedSocket);
  if (socket.code === "ENOENT" || socket.code === "ENOTDIR") {
    return missing("vault broker socket does not exist");
  }
  if (!socket.stat) return untrusted("vault broker socket could not be inspected");
  if (socket.stat.isSymbolicLink() || !socket.stat.isSocket()) {
    return untrusted("vault broker socket is not a socket (or is a symlink)");
  }
  if (socket.stat.uid !== expectedRoleUid) {
    return untrusted("vault broker socket is not owned by the vault role user");
  }
  return { trusted: true };
}

/**
 * Peer user id of a Unix-socket connection via LOCAL_PEERCRED/getpeereid. Bun queries
 * libSystem.B.dylib through bun:ffi; the explicit test layout may fall back to the current uid
 * under Node tests. The server-side broker checks rely on verifyVaultSocketPath before connect
 * so Node keeps the same guarantee without a native addon; this is defense in depth on Bun.
 */
export async function peerUidOfSocket(
  socket: Socket,
  _paths: VaultPaths | undefined,
  options: { testMode?: boolean } = {},
): Promise<number | undefined> {
  const fd = (socket as unknown as { _handle?: { fd?: number } })._handle?.fd;
  if (typeof fd === "number" && process.versions.bun) {
    const reader = await loadBunReader();
    const uid = reader?.(fd);
    if (uid !== undefined) return uid;
  }
  if (options.testMode) return typeof process.getuid === "function" ? process.getuid() : undefined;
  return undefined;
}
