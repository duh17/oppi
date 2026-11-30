import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import {
  LAUNCHER_IDENTIFIER,
  PINNED_BUN_VERSION,
  SERVER_WORKER_IDENTIFIER,
  assertPinnedBunMatchesServer,
  bundledBunPath,
  bunReleaseZipUrl,
  downloadVerifiedZip,
  helpersCodesignCommands,
  pruneToArm64,
  readMachO,
  serverBunEntitlementsPlist,
  sha256Hex,
  signingFromXcode,
  stageBundledBun,
} from "./bundle-mac-server-bun";

const ARM64 = 0x0100000c;
const X86_64 = 0x01000007;

function thinMachO(cpuType: number): Buffer {
  const bytes = Buffer.alloc(32);
  bytes.writeUInt32LE(0xfeedfacf, 0);
  bytes.writeUInt32LE(cpuType, 4);
  return bytes;
}

function fatMachO(cpuTypes: number[]): Buffer {
  const bytes = Buffer.alloc(8 + cpuTypes.length * 20);
  bytes.writeUInt32BE(0xcafebabe, 0);
  bytes.writeUInt32BE(cpuTypes.length, 4);
  cpuTypes.forEach((cpuType, i) => bytes.writeUInt32BE(cpuType, 8 + i * 20));
  return bytes;
}

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "oppi-bun-bundle-test-"));
});
afterEach(() => {
  rmSync(dir, { recursive: true, force: true });
});

function put(path: string, bytes: Buffer | string): string {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, bytes);
  return path;
}

describe("signing", () => {
  const developerID = { identity: "Developer ID Application: Example (ABCDE12345)", team: "ABCDE12345", timestamp: true };

  function helpersApp(): { app: string; bun: string; launcher: string; addon: string; tool: string } {
    const app = join(dir, "Oppi.app");
    const helpers = join(app, "Contents/Helpers");
    const server = join(app, "Contents/Resources/server");
    const paths = {
      app,
      bun: put(join(helpers, "bun"), thinMachO(ARM64)),
      launcher: put(join(helpers, "oppi-server"), thinMachO(ARM64)),
      addon: put(join(server, "node_modules/a/build/Release/a.node"), thinMachO(ARM64)),
      tool: put(join(server, "node_modules/b/bin/tool"), thinMachO(ARM64)),
    };
    put(join(server, "dist/src/cli.js"), "#!/usr/bin/env node\n");
    put(join(app, "Contents/Resources/Assets.car"), "not code");
    return paths;
  }

  function flag(args: string[], name: string): string | undefined {
    const index = args.indexOf(name);
    return index === -1 ? undefined : args[index + 1];
  }

  // A privacy grant (Full Disk Access) is kept for code that satisfies the requirement it
  // was given to: identifier and team survive a new build and another certificate of the team.
  test("bun and the launcher are signed to identifier-and-team requirements; only bun gets entitlements", () => {
    const { app, bun, launcher, addon, tool } = helpersApp();
    const commands = helpersCodesignCommands(app, developerID, "/tmp/server.entitlements");

    expect(commands.map((args) => args.at(-1))).toEqual([addon, tool, bun, launcher]);
    const byPath = new Map(commands.map((args) => [args.at(-1), args]));
    const bunArgs = byPath.get(bun)!;
    expect(flag(bunArgs, "--identifier")).toBe(SERVER_WORKER_IDENTIFIER);
    expect(flag(bunArgs, "--requirements")).toBe(
      `=designated => identifier "${SERVER_WORKER_IDENTIFIER}" and anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345"`,
    );
    expect(flag(bunArgs, "--entitlements")).toBe("/tmp/server.entitlements");

    const launcherArgs = byPath.get(launcher)!;
    expect(flag(launcherArgs, "--identifier")).toBe(LAUNCHER_IDENTIFIER);
    expect(flag(launcherArgs, "--requirements")).toContain(`identifier "${LAUNCHER_IDENTIFIER}"`);
    expect(launcherArgs).not.toContain("--entitlements");

    for (const args of [byPath.get(addon)!, byPath.get(tool)!]) {
      expect(args).not.toContain("--identifier");
      expect(args).not.toContain("--entitlements");
      expect(args).toContain("--preserve-metadata=entitlements");
    }
    for (const args of commands) {
      expect(args.slice(0, 5)).toEqual(["codesign", "--force", "--options", "runtime", "--timestamp"]);
    }
  });

  test("Xcode's identity: Developer ID gets a timestamp, development does not, ad hoc names no team", () => {
    const base = { CODE_SIGNING_ALLOWED: "YES", DEVELOPMENT_TEAM: "ABCDE12345" };
    expect(
      signingFromXcode({ ...base, EXPANDED_CODE_SIGN_IDENTITY: "AA", EXPANDED_CODE_SIGN_IDENTITY_NAME: "Developer ID Application: X (ABCDE12345)" }),
    ).toEqual({ identity: "AA", team: "ABCDE12345", timestamp: true });
    expect(
      signingFromXcode({ ...base, EXPANDED_CODE_SIGN_IDENTITY: "BB", EXPANDED_CODE_SIGN_IDENTITY_NAME: "Apple Development: X (P1)" }),
    ).toEqual({ identity: "BB", team: "ABCDE12345", timestamp: false });
    expect(signingFromXcode({ ...base, EXPANDED_CODE_SIGN_IDENTITY: "-" })).toEqual({ identity: "-", timestamp: false });
    expect(signingFromXcode({ ...base, CODE_SIGNING_ALLOWED: "NO", EXPANDED_CODE_SIGN_IDENTITY: "BB" })).toBeNull();
    expect(() => signingFromXcode({ EXPANDED_CODE_SIGN_IDENTITY: "BB" })).toThrow(/DEVELOPMENT_TEAM/);

    const { app } = helpersApp();
    const adHoc = helpersCodesignCommands(app, { identity: "-", timestamp: false }, "/tmp/e");
    expect(adHoc.flat()).not.toContain("--requirements");
  });

  test("worker entitlements allow the JIT and are not Oppi's GUI entitlements", () => {
    const xml = serverBunEntitlementsPlist();
    expect(xml).toContain("com.apple.security.cs.allow-jit");
    expect(xml).toContain("com.apple.security.cs.disable-library-validation");
    expect(xml).not.toContain("com.apple.security.device.audio-input");
    expect(xml).not.toContain("com.apple.security.app-sandbox");
  });

});

describe("arm64 pruning", () => {
  test("keeps arm64, drops other architectures and other platforms' addons", () => {
    const root = join(dir, "server");
    const arm = put(join(root, "darwin-arm64/addon.node"), thinMachO(ARM64));
    const intel = put(join(root, "darwin-x64/addon.node"), thinMachO(X86_64));
    const fatIntel = put(join(root, "old/addon.node"), fatMachO([X86_64, 7]));
    const linux = put(join(root, "linux-x64/addon.node"), "\x7fELF");
    const script = put(join(root, "index.js"), "module.exports = 1;\n");

    const removed = pruneToArm64(root);

    expect(removed.sort()).toEqual([intel, fatIntel, linux].sort());
    expect([arm, script].every(existsSync)).toBe(true);
  });

  test("reads fat headers and does not mistake a Java class file for one", () => {
    expect(readMachO(put(join(dir, "fat"), fatMachO([ARM64, X86_64])))).toEqual({
      fat: true,
      cpuTypes: [ARM64, X86_64],
    });
    const javaClass = Buffer.from([0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x34]);
    expect(readMachO(put(join(dir, "A.class"), javaClass))).toBeNull();
  });
});

// Local fixtures only: these tests never touch the network.
describe("pinned Bun download integrity", () => {
  function responder(bytes: Uint8Array, finalUrl?: string): typeof fetch {
    return (async (input: string | URL | Request) => {
      const response = new Response(bytes);
      Object.defineProperty(response, "url", { value: finalUrl ?? String(input) });
      return response;
    }) as typeof fetch;
  }

  const url = bunReleaseZipUrl(PINNED_BUN_VERSION);
  const bytes = new Uint8Array(Buffer.from("not really a zip"));

  test("returns the bytes only when the SHA-256 matches", async () => {
    const got = await downloadVerifiedZip({
      url,
      expectedSha256: sha256Hex(bytes),
      fetchImpl: responder(bytes),
    });
    expect(sha256Hex(got)).toBe(sha256Hex(bytes));
  });

  test("fails closed on a digest mismatch", async () => {
    await expect(
      downloadVerifiedZip({ url, expectedSha256: "0".repeat(64), fetchImpl: responder(bytes) }),
    ).rejects.toThrow(/SHA-256 mismatch/);
  });

  test("fails closed when the download leaves GitHub's release hosts", async () => {
    await expect(
      downloadVerifiedZip({
        url,
        expectedSha256: sha256Hex(bytes),
        fetchImpl: responder(bytes, "https://evil.example/bun.zip"),
      }),
    ).rejects.toThrow(/left GitHub's release hosts/);
  });

  test("staging aborts on a digest mismatch: no bun written, temp dir removed", async () => {
    const app = join(dir, "Oppi.app");
    const before = new Set(readdirSync(tmpdir()).filter((n) => n.startsWith("oppi-bun-1")));
    await expect(stageBundledBun(app, { fetchImpl: responder(bytes) })).rejects.toThrow(
      /SHA-256 mismatch/,
    );
    expect(existsSync(bundledBunPath(app))).toBe(false);
    const leaked = readdirSync(tmpdir()).filter((n) => n.startsWith("oppi-bun-1") && !before.has(n));
    expect(leaked).toEqual([]);
  });

  test("refuses to bundle a Bun other than the one server/.bun-version pins", () => {
    const serverDir = join(dir, "server");
    put(join(serverDir, ".bun-version"), "9.9.9\n");
    expect(() => assertPinnedBunMatchesServer(serverDir)).toThrow(/pins Bun 9\.9\.9/);
    assertPinnedBunMatchesServer();
  });
});
