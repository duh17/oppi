import {
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

const linkState = vi.hoisted(() => ({
  failWithCode: null as string | null,
}));

vi.mock("node:fs", async (importOriginal) => {
  const actual = await importOriginal<typeof import("node:fs")>();
  return {
    ...actual,
    linkSync: (...args: Parameters<typeof actual.linkSync>) => {
      if (linkState.failWithCode !== null) {
        const err = new Error(`linkSync unsupported (${linkState.failWithCode})`) as NodeJS.ErrnoException;
        err.code = linkState.failWithCode;
        throw err;
      }
      return actual.linkSync(...args);
    },
  };
});

import { ensureIdentityMaterial, identityConfigForDataDir } from "../src/shared/security.js";

describe("ensureIdentityMaterial", () => {
  const dirs: string[] = [];

  afterEach(() => {
    linkState.failWithCode = null;
    for (const dir of dirs.splice(0)) {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("throws instead of returning a throwaway identity or overwriting .pub on a dangling symlink", () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-sec-symlink-"));
    dirs.push(dir);
    const config = identityConfigForDataDir(dir);
    symlinkSync(join(dir, "missing-target"), config.privateKeyPath);
    writeFileSync(config.publicKeyPath, "existing-pub", { mode: 0o644 });

    expect(() => ensureIdentityMaterial(config)).toThrow(/cannot be read|Identity/i);
    expect(readFileSync(config.publicKeyPath, "utf8")).toBe("existing-pub");
  });

  it("creates the identity key on filesystems where hard links are unsupported", () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-sec-nohardlink-"));
    dirs.push(dir);
    const config = identityConfigForDataDir(dir);
    linkState.failWithCode = "ENOTSUP";

    const first = ensureIdentityMaterial(config);
    expect(statSync(config.privateKeyPath).mode & 0o777).toBe(0o600);
    expect(statSync(config.publicKeyPath).mode & 0o777).toBe(0o644);

    const second = ensureIdentityMaterial(config);
    expect(second.fingerprint).toBe(first.fingerprint);
    expect(second.privateKeyPem).toBe(first.privateKeyPem);
  });

  it("refuses a dangling symlink even when hard links are unsupported", () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-sec-nohardlink-symlink-"));
    dirs.push(dir);
    const config = identityConfigForDataDir(dir);
    symlinkSync(join(dir, "missing-target"), config.privateKeyPath);
    writeFileSync(config.publicKeyPath, "existing-pub", { mode: 0o644 });
    linkState.failWithCode = "EPERM";

    expect(() => ensureIdentityMaterial(config)).toThrow(/cannot be read|Identity/i);
    expect(readFileSync(config.publicKeyPath, "utf8")).toBe("existing-pub");
  });
});
