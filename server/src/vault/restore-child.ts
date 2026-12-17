#!/usr/bin/env bun
/**
 * Writes restored vault credentials into the owner's auth.json as the owner. The root-run admin
 * opt-out starts this process and sends `{ authPath, uid, gid, credentials }` on stdin; it drops
 * to the owner's uid and gid before touching anything under the owner's home, so a folder an
 * agent swaps for a symlink can only lead it where the owner could already write.
 */
import { randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";
import type { Credential } from "@earendil-works/pi-ai";
import { properLockfile } from "../pi-lockfile.js";

export interface VaultRestoreRequest {
  authPath: string;
  uid: number;
  gid: number;
  credentials: Record<string, Credential>;
}

/** Become exactly `uid`:`gid` with the owner's groups; throws when that is not possible. */
function dropToOwner(uid: number, gid: number): void {
  if (process.geteuid?.() === 0) {
    // Node and Bun both have initgroups; @types/node no longer declares it.
    const { initgroups } = process as { initgroups?: (user: number, extraGroup: number) => void };
    if (typeof initgroups !== "function") throw new Error("Cannot drop root's groups");
    initgroups.call(process, uid, gid);
  }
  process.setgid?.(gid);
  process.setuid?.(uid);
  if (
    process.getuid?.() !== uid ||
    process.geteuid?.() !== uid ||
    process.getgid?.() !== gid ||
    process.getegid?.() !== gid
  ) {
    throw new Error(`Could not switch to the vault owner ${uid}:${gid}`);
  }
}

function parseAuthDocument(text: string): Record<string, unknown> {
  if (!text.trim()) return {};
  const parsed: unknown = JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text);
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error("Invalid auth.json: expected an object");
  }
  return parsed as Record<string, unknown>;
}

function assertNotSymlink(path: string): void {
  try {
    if (lstatSync(path).isSymbolicLink()) {
      throw new Error(`Refusing to restore credentials through symlink: ${path}`);
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
}

/** Merge `credentials` into auth.json under pi's lock, as the current (owner) user. */
async function restoreCredentials(request: VaultRestoreRequest): Promise<void> {
  const { authPath } = request;
  assertNotSymlink(authPath);
  mkdirSync(dirname(authPath), { recursive: true, mode: 0o700 });
  if (!existsSync(authPath)) writeFileSync(authPath, "{}\n", { mode: 0o600 });
  const release = await properLockfile.lock(realpathSync(authPath), { retries: 5, stale: 30_000 });
  try {
    assertNotSymlink(authPath);
    const current = parseAuthDocument(readFileSync(authPath, "utf8"));
    Object.assign(current, request.credentials);
    const temp = `${authPath}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(temp, `${JSON.stringify(current, null, 2)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, authPath);
  } finally {
    await release().catch(() => undefined);
  }
}

async function main(): Promise<void> {
  const chunks: Buffer[] = [];
  for await (const chunk of process.stdin) chunks.push(chunk as Buffer);
  const request = JSON.parse(Buffer.concat(chunks).toString("utf8")) as VaultRestoreRequest;
  dropToOwner(request.uid, request.gid);
  await restoreCredentials(request);
}

function isMainModule(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(entry);
  } catch {
    return false;
  }
}

if (isMainModule()) {
  main().then(
    () => process.exit(0),
    (error: unknown) => {
      process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
      process.exit(1);
    },
  );
}
