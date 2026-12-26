import { describe, expect, it } from "vitest";

import { isCredentialPath, type ProtectedRoots } from "../src/shared/credential-paths.js";

describe("isCredentialPath", () => {
  const macHome = "/Users/alex";
  const linuxHome = "/home/alex";

  const remoteRoots = (home: string): ProtectedRoots => ({
    home,
    dataDir: null,
    agentDir: null,
  });

  it("protects Oppi's default data dir secrets even when dataDir is null, while keeping worktrees readable", () => {
    const roots = remoteRoots(macHome);
    for (const secret of [
      ".config/oppi/config.json",
      ".config/oppi/config.json.bak",
      ".config/oppi/identity_ed25519",
      ".config/oppi/identity_ed25519.pub",
      ".config/oppi/tokens.json",
      ".config/oppi/auth-tokens.json",
      ".config/oppi/users.json",
      ".config/oppi/env",
      ".config/oppi/ssh/id_ed25519",
      ".config/oppi/tls/server.crt",
      ".config/oppi/iroh/secret",
      ".config/oppi/backups/config.json",
    ]) {
      expect(isCredentialPath(`${macHome}/${secret}`, roots), secret).toBe(true);
    }

    expect(isCredentialPath(`${macHome}/.config/oppi`, roots)).toBe(false);
    expect(isCredentialPath(`${macHome}/.config/oppi/worktrees/ws1/wt/README.md`, roots)).toBe(
      false,
    );
    expect(isCredentialPath(`${macHome}/.config/oppi/prompts/output-guide.md`, roots)).toBe(false);
    expect(isCredentialPath(`${macHome}/.config/oppi/worktrees/ws1/wt/.env`, roots)).toBe(true);
  });

  it("knows a macOS home by the other names of its root folder, on either side", () => {
    const roots: ProtectedRoots = {
      home: macHome,
      dataDir: "/Users/alex/oppi-data",
      agentDir: "/Users/alex/agent",
      credentialDirs: ["/Users/alex/roam-state"],
      roamDataDirs: ["/Users/alex/roam-data"],
    };
    const secrets = [
      "/Users/alex/.config/gh/hosts.yml",
      "/Users/alex/.config/gcloud/credentials.db",
      "/Users/alex/.config/oppi/config.json",
      "/Users/alex/Library/Application Support/Pi/pis/default/server.db",
      "/Users/alex/oppi-data/config.json",
      "/Users/alex/agent/models.json",
      "/Users/alex/roam-state/log",
      "/Users/alex/roam-data/pis/x",
    ];
    for (const alias of [
      "/System/Volumes/Data",
      "/system/VOLUMES/data",
      "/.nofollow",
      "/.NoFollow",
      "/.nofollow/System/Volumes/Data",
      "/System/Volumes/Data/.nofollow/System/Volumes/Data",
      "/System/Volumes/Preboot/../Data",
      "//System//Volumes/Data",
    ]) {
      for (const secret of secrets) {
        expect(isCredentialPath(alias + secret, roots), alias + secret).toBe(true);
      }
      expect(isCredentialPath(`${alias}/Users/alex/notes.md`, roots), alias).toBe(false);
      expect(
        isCredentialPath(secrets[0]!, { ...remoteRoots(alias + macHome) }),
        `home ${alias}`,
      ).toBe(true);
    }
    // Only as whole names, and only at the root.
    for (const other of [
      "/System/Volumes/Database/Users/alex/.config/gh/hosts.yml",
      "/.nofollows/Users/alex/.config/gh/hosts.yml",
      "/mnt/System/Volumes/Data/Users/alex/.config/gh/hosts.yml",
    ]) {
      expect(isCredentialPath(other, roots), other).toBe(false);
    }
  });

  it("protects Pi's and Pi Roam's config folder secrets across machines while keeping ordinary config readable", () => {
    for (const home of [macHome, linuxHome]) {
      const roots = remoteRoots(home);
      for (const secret of [
        ".pi/agent/models.json",
        ".pi/agent/mcp.json",
        ".pi/agent/auth.json",
        ".pi/agent/identity_ed25519",
        ".config/pi/models.json",
        ".config/pi/mcp.json",
        ".config/pi/identity_ed25519",
        ".config/pi/server/default/models.json",
        ".config/pi/server/default/mcp.json",
        ".config/pi/server/work/tls.key",
        ".config/pi/server/work/identity_ed25519",
      ]) {
        expect(isCredentialPath(`${home}/${secret}`, roots), `${home}/${secret}`).toBe(true);
      }

      for (const allowed of [
        ".config/pi",
        ".config/pi/AGENTS.md",
        ".config/pi/skills/notes/SKILL.md",
        ".config/pi/server/default/keybindings.json",
      ]) {
        expect(isCredentialPath(`${home}/${allowed}`, roots), `${home}/${allowed}`).toBe(false);
      }
    }
  });

  it("protects Pi Roam's default macOS and Linux data and state folders while exempting scratch and uploads", () => {
    const macRoots = remoteRoots(macHome);
    // Data folder root itself is traversable so a project rooted there or at an ancestor shows only scratch and uploads.
    expect(isCredentialPath(`${macHome}/Library/Application Support/Pi`, macRoots)).toBe(false);
    for (const secret of [
      "Library/Application Support/Pi/pis",
      "Library/Application Support/Pi/pis/default/oppi.mobile/devices.json",
      "Library/Application Support/Pi/env/credentials.json",
      "Library/Application Support/Pi/tools/pi-env-abc",
      "Library/Application Support/Pi/runtime/state.db",
      "Library/Application Support/Pi/backups/snap.tar",
      "Library/Application Support/Pi/install/node",
      "library/application support/pi/pis/work/server.db",
      "Library/Application Support/Pi/scratch/s1/.env",
      "Library/Application Support/Pi/scratch/s1/server.key",
      "Library/Application Support/Pi/uploads/s1/.npmrc",
      "Library/Logs/Pi",
      "Library/Logs/Pi/pis/default/logs/server.log",
      "Library/Logs/Pi/scratch/s1/log.txt",
    ]) {
      expect(isCredentialPath(`${macHome}/${secret}`, macRoots), secret).toBe(true);
    }
    for (const allowed of [
      "Library/Application Support/Pi/scratch",
      "Library/Application Support/Pi/scratch/s1/notes.txt",
      "Library/Application Support/Pi/uploads",
      "Library/Application Support/Pi/uploads/s1/chart.png",
    ]) {
      expect(isCredentialPath(`${macHome}/${allowed}`, macRoots), allowed).toBe(false);
    }

    const linuxRoots = remoteRoots(linuxHome);
    expect(isCredentialPath(`${linuxHome}/.local/share/pi`, linuxRoots)).toBe(false);
    for (const secret of [
      ".local/share/pi/pis",
      ".local/share/pi/pis/default/oppi.mobile/devices.json",
      ".local/share/pi/env/credentials.json",
      ".local/share/pi/tools/pi-env-abc",
      ".local/share/pi/runtime/state.db",
      ".local/share/pi/backups/snap.tar",
      ".local/share/pi/install/node",
      ".local/share/pi/scratch/s1/.env",
      ".local/share/pi/uploads/s1/auth.json",
      ".local/state/pi",
      ".local/state/pi/pis/default/logs/server.log",
      ".local/state/pi/scratch/s1/log.txt",
    ]) {
      expect(isCredentialPath(`${linuxHome}/${secret}`, linuxRoots), secret).toBe(true);
    }
    for (const allowed of [
      ".local/share/pi/scratch",
      ".local/share/pi/scratch/s1/notes.txt",
      ".local/share/pi/uploads",
      ".local/share/pi/uploads/s1/chart.png",
    ]) {
      expect(isCredentialPath(`${linuxHome}/${allowed}`, linuxRoots), allowed).toBe(false);
    }
  });

  it("protects any .<name>.secrets-key-* folder anywhere on disk", () => {
    const roots = remoteRoots(macHome);
    for (const secret of [
      `${macHome}/.default.secrets-key-deadbeef/key`,
      `${macHome}/Library/Application Support/Pi/pis/.default.secrets-key-0123/key`,
      "/tmp/.custom-roam.secrets-key-abcd/key",
      "/var/lib/pi/.MyPi.Secrets-Key-99/key",
    ]) {
      expect(isCredentialPath(secret, roots), secret).toBe(true);
    }
  });

  it("knows a private SSH key by its usual names anywhere, and leaves its public half", () => {
    const refused = (name: string) =>
      isCredentialPath(`${macHome}/work/shop/${name}`, remoteRoots(macHome));
    for (const name of [
      "id_ed25519",
      "id_rsa",
      "id_ecdsa",
      "id_dsa",
      "id_ed25519_sk",
      "ID_RSA",
      "id_rsa_work",
      "id_ed25519-shop",
      "id_rsa.old",
      "deploy.ppk",
    ])
      expect(refused(name), name).toBe(true);
    for (const name of [
      "id_ed25519.pub",
      "id_rsa_work.pub",
      "id_rsassa.md",
      "my_id_rsa_notes.md",
      "id_cards.csv",
      "valid_dsa",
    ])
      expect(refused(name), name).toBe(false);
  });

  it("protects explicit roamDataDirs (exempting scratch and uploads) and whole credentialDirs (state dirs)", () => {
    const roots: ProtectedRoots = {
      home: macHome,
      dataDir: `${macHome}/.config/oppi`,
      agentDir: `${macHome}/.pi/agent`,
      roamDataDirs: ["/tmp/custom-roam-data"],
      credentialDirs: ["/tmp/custom-roam-state"],
    };
    expect(isCredentialPath("/tmp/custom-roam-data", roots)).toBe(false);
    expect(isCredentialPath("/tmp/custom-roam-data/scratch/s1/notes.txt", roots)).toBe(false);
    expect(isCredentialPath("/tmp/custom-roam-data/uploads/s1/pic.png", roots)).toBe(false);
    expect(isCredentialPath("/tmp/custom-roam-data/scratch/s1/.env", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-data/uploads/s1/cert.pem", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-data/oppi.mobile/devices.json", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-data/pis/default/server.db", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-data/env/creds.json", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-state", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-state/logs/server.log", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-state/scratch/s1/notes.txt", roots)).toBe(true);
    expect(isCredentialPath("/tmp/custom-roam-other/readme.txt", roots)).toBe(false);
  });

  it("protects Pi Roam's Windows default AppData\\Local\\Pi and custom %LOCALAPPDATA%\\Pi data folders while exempting scratch and uploads", () => {
    const winHome = "C:\\Users\\alex";
    const winRoots: ProtectedRoots = {
      home: winHome,
      dataDir: null,
      agentDir: null,
      roamDataDirs: ["D:\\Profiles\\alex\\Local\\Pi"],
    };

    // Default C:\Users\alex\AppData\Local\Pi
    expect(isCredentialPath(`${winHome}\\AppData\\Local\\Pi`, winRoots)).toBe(false);
    for (const secret of [
      `${winHome}\\AppData\\Local\\Pi\\pis\\default\\server.db`,
      `${winHome}\\AppData\\Local\\Pi\\env\\credentials.json`,
      `${winHome}\\AppData\\Local\\Pi\\tools\\pi-env.exe`,
      `${winHome}\\AppData\\Local\\Pi\\logs\\pis\\default\\server.log`,
      `${winHome}\\AppData\\Local\\Pi\\cache\\pis\\default\\compile`,
      `${winHome}\\AppData\\Local\\Pi\\scratch\\s1\\.env`,
      `${winHome}\\.config\\pi\\server\\default\\models.json`,
      `${winHome}\\.ssh\\id_ed25519`,
    ]) {
      expect(isCredentialPath(secret, winRoots), secret).toBe(true);
    }
    for (const allowed of [
      `${winHome}\\AppData\\Local\\Pi\\scratch\\s1\\notes.txt`,
      `${winHome}\\AppData\\Local\\Pi\\uploads\\s1\\pic.png`,
      `${winHome}\\work\\repo\\README.md`,
    ]) {
      expect(isCredentialPath(allowed, winRoots), allowed).toBe(false);
    }

    // Custom %LOCALAPPDATA%\Pi (passed via roamDataDirs from Files.home.scratch parent)
    expect(isCredentialPath("D:\\Profiles\\alex\\Local\\Pi", winRoots)).toBe(false);
    for (const secret of [
      "D:\\Profiles\\alex\\Local\\Pi\\pis\\work\\oppi.mobile\\devices.json",
      "D:\\Profiles\\alex\\Local\\Pi\\env\\credentials.json",
      "D:\\Profiles\\alex\\Local\\Pi\\tools\\pi-env.exe",
      "D:\\Profiles\\alex\\Local\\Pi\\logs\\pis\\work\\server.log",
      "D:\\Profiles\\alex\\Local\\Pi\\cache\\pis\\work\\data",
      "D:\\Profiles\\alex\\Local\\Pi\\scratch\\s1\\.env",
      "D:\\Profiles\\alex\\Local\\Pi\\uploads\\s1\\cert.pem",
      "D:\\Profiles\\alex\\Local\\Pi\\pis\\.work.secrets-key-0123\\key",
    ]) {
      expect(isCredentialPath(secret, winRoots), secret).toBe(true);
    }
    for (const allowed of [
      "D:\\Profiles\\alex\\Local\\Pi\\scratch\\s1\\notes.txt",
      "D:\\Profiles\\alex\\Local\\Pi\\uploads\\s1\\chart.png",
      "D:\\Profiles\\alex\\Local\\Other\\readme.txt",
    ]) {
      expect(isCredentialPath(allowed, winRoots), allowed).toBe(false);
    }
  });

  it("keeps standard credential stores protected and ordinary repo files readable", () => {
    const roots = remoteRoots(macHome);
    expect(isCredentialPath(`${macHome}/.ssh/id_ed25519`, roots)).toBe(true);
    expect(isCredentialPath(`${macHome}/work/repo/.env`, roots)).toBe(true);
    expect(isCredentialPath(`${macHome}/work/repo/.env.example`, roots)).toBe(false);
    expect(isCredentialPath(`${macHome}/work/repo/design/tokens.json`, roots)).toBe(false);
  });
});
