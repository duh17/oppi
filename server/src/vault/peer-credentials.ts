import type { Socket } from "node:net";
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

/**
 * Peer user id of a Unix-socket connection via LOCAL_PEERCRED/getpeereid. Both the packaged
 * standalone Bun broker and the Bun server query libSystem.B.dylib through bun:ffi. The
 * explicit test layout may fall back to the current uid under Node tests; real custody fails
 * closed whenever getpeereid is unavailable.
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
