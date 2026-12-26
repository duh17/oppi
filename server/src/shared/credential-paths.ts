/**
 * Where credentials live: the one list that both the file editor's refusal list
 * (`file-edit-owner.ts`, which also leaves these files out of an export) and the sandbox
 * workspace mount shadow (`gondolin-manager.ts`) read. The sandbox hides every path
 * `isCredentialPath` names, so a credential the editor refuses is never visible to a guest.
 */

import { basename, posix, relative, sep } from "node:path";

import { isPathWithinRoot } from "./path-utils.js";

/**
 * Credential, key, and token stores under the home, matched home-relative and case-folded
 * (macOS volumes are usually case-insensitive). The tool logins at the end have file names that
 * are ordinary in a repository (`credentials.toml`), so only their home location names them.
 */
const CREDENTIAL_HOME_PATHS = [
  ".ssh",
  ".aws",
  ".azure",
  ".gnupg",
  ".kube",
  ".docker",
  ".password-store",
  ".git-credentials",
  ".netrc",
  ".npmrc",
  ".pypirc",
  ".pgpass",
  ".config/gh",
  ".config/gcloud",
  ".config/op",
  ".local/share/keyrings",
  ".claude/.credentials.json",
  ".cargo/credentials",
  ".cargo/credentials.toml",
  ".gem/credentials",
  ".terraform.d/credentials.tfrc.json",
  ".vault-token",
  // Pi Roam default state folders on macOS and Linux (whole state folder is refused).
  "library/logs/pi",
  ".local/state/pi",
];

/**
 * Pi Roam's default data family folders on macOS, Linux, and Windows. Only `scratch` (sessions
 * without a project) and `uploads` (attachments and generated files) are readable; everything else
 * (`pis`, `env`, `tools`, `runtime`, `backups`, `install`, `logs`, `cache`, …) is refused.
 */
const ROAM_DATA_HOME_PATHS = [
  "library/application support/pi",
  ".local/share/pi",
  "appdata/local/pi",
];
const ROAM_DATA_READABLE_SUBDIRS = new Set(["scratch", "uploads"]);

/** Key-store folder names that are credentials anywhere in a path. */
const CREDENTIAL_SEGMENTS = new Set([".ssh", ".gnupg", ".aws", ".azure", ".kube"]);

/** Pi Roam file-vault key folders (`fileVaultKeyPath`: `.<data-dir-name>.secrets-key-<scope>`). */
const SECRETS_KEY_SEGMENT = /^\..+\.secrets-key-/;

/**
 * Credential file names anywhere, in a checkout too: env files (but not the `.example`,
 * `.sample`, and `.template` copies a repository commits), login files (`.netrc`, `.npmrc`,
 * `.pypirc`, `.pgpass`, `.git-credentials`), auth stores (`auth.json`, `mcp-auth.json`), and key
 * material, an SSH key pair's private half by its usual names (`id_ed25519`, `id_rsa_work`; not `.pub`).
 */
const CREDENTIAL_FILE_NAME =
  /^(?:\.env(?:\.(?!(?:example|sample|template)$).*)?|\.envrc|\.netrc|\.npmrc|\.pypirc|\.pgpass|\.git-credentials|(?:.*[-_.])?auth\.json|.*\.(?:pem|key|p12|pfx|ppk)|(?:id|identity)_(?:rsa|dsa|ecdsa|ed25519)(?:_sk)?(?:[-_. ].*)?(?<!\.pub))$/;

/** Docker's registry logins, wherever a `.docker` folder holds them (`DOCKER_CONFIG`). */
const DOCKER_CONFIG = ".docker/config.json";

/**
 * Names that hold credentials in the home folder but are ordinary files in a
 * repository (a design system's `tokens.json`, docs in `secrets.md`, a
 * `credentials.ts` module): refused only outside every workspace checkout
 * (`hasHomeCredentialName`).
 */
const HOME_CREDENTIAL_FILE_NAME =
  /^(?:\.?credentials(?:\.[a-z0-9]+)*|secrets?\.[a-z0-9]+|.*tokens?\.json)$/;

/** Pi and Pi Roam config files that can hold literal API keys, headers, or identity keys. */
const AGENT_DIR_CREDENTIALS = /^(?:models\.json|mcp\.json|identity_ed25519.*)$/;

/**
 * Oppi's own secrets in its data directory, by top-level name: the config
 * (auth tokens) and its copies, token files, the identity, ssh, TLS, and iroh
 * keys, the server's environment file, and anything named a backup (`backups`,
 * which migrations fill with copies of the config, and an archive folder such
 * as `runtime-backups`), since a backup can hold any of them. The rest of the
 * directory (worktrees, sandbox mounts, Skills, prompts) reads like any other
 * file.
 */
const DATA_DIR_CREDENTIALS =
  /^(?:config\.json.*|users\.json.*|identity_ed25519.*|.*tokens?\.json.*|env|ssh|tls|iroh|.*backup.*)$/;

/** Canonical roots the credential and refusal lists are anchored at. */
export interface ProtectedRoots {
  home: string;
  dataDir: string | null;
  agentDir: string | null;
  /** Whole directories whose contents are always credentials (e.g. a custom Pi Roam state dir). */
  credentialDirs?: readonly string[];
  /** Pi Roam data directories whose contents are credentials except `scratch` and `uploads`. */
  roamDataDirs?: readonly string[];
}

function isUnder(rel: string, prefix: string): boolean {
  return rel === prefix || rel.startsWith(`${prefix}/`);
}

function isRoamDataSecret(sub: string): boolean {
  if (sub === "") return false;
  return !ROAM_DATA_READABLE_SUBDIRS.has(sub.split("/")[0] ?? "");
}

function posixRelative(from: string, to: string): string {
  return relative(from, to).split(sep).join("/");
}

const WINDOWS_DRIVE = /^[A-Za-z]:[\\/]/;

function normWindows(path: string): string {
  const slashed = path.replace(/\\/g, "/");
  const rest = posix.normalize(`/${slashed.slice(2)}`);
  return `${slashed.slice(0, 2).toLowerCase()}${rest === "/" ? "" : rest.toLowerCase()}`;
}

/**
 * macOS's other names for the root folder, any case and one after the other: the data volume,
 * which holds the home folders and all else a person writes, and the prefix that follows no
 * link. `realpath` keeps both.
 */
const MACOS_ROOT_ALIAS = /^(?:\/(?:system\/volumes\/data|\.nofollow)(?=\/|$))+/i;

/** `path` by the one name its folders have on this list's roots; a Windows path as it is. */
function withoutRootAlias(path: string): string {
  if (!path.startsWith("/")) return path;
  return posix.normalize(path).replace(MACOS_ROOT_ALIAS, "") || "/";
}

/** `candidate` relative to `root` and case-folded, or null outside it. */
function relativeWithin(candidate: string, root: string): string | null {
  if (WINDOWS_DRIVE.test(candidate) || WINDOWS_DRIVE.test(root)) {
    if (!WINDOWS_DRIVE.test(candidate) || !WINDOWS_DRIVE.test(root)) return null;
    const c = normWindows(candidate);
    const r = normWindows(root);
    if (c === r) return "";
    return c.startsWith(`${r}/`) ? c.slice(r.length + 1) : null;
  }
  const [path, base] = [withoutRootAlias(candidate), withoutRootAlias(root)];
  if (!isPathWithinRoot(path, base)) return null;
  return posixRelative(base, path).toLowerCase();
}

/**
 * Whether a path is a credential wherever it is: a key or env file, a key
 * store folder, a credential store under the home, or one of Oppi's or Pi's
 * own secrets. The owner reads one like any file; it never edits as a host
 * file, and an export's read leaves it out, asked about the name the request
 * used and again after symlinks, so a link to a credential is left out too. A
 * sandbox mount hides it. Outside every checkout, `hasHomeCredentialName` adds
 * more.
 */
export function isCredentialPath(absolutePath: string, roots: ProtectedRoots): boolean {
  if (roots.credentialDirs?.some((dir) => relativeWithin(absolutePath, dir) !== null)) {
    return true;
  }
  if (roots.roamDataDirs) {
    for (const dir of roots.roamDataDirs) {
      const sub = relativeWithin(absolutePath, dir);
      if (sub !== null && isRoamDataSecret(sub)) return true;
    }
  }
  if (roots.dataDir) {
    const sub = relativeWithin(absolutePath, roots.dataDir);
    if (sub !== null && DATA_DIR_CREDENTIALS.test(sub.split("/")[0] ?? "")) return true;
  }
  if (roots.agentDir) {
    const sub = relativeWithin(absolutePath, roots.agentDir);
    if (sub !== null && AGENT_DIR_CREDENTIALS.test(sub)) return true;
  }
  const homeRel = relativeWithin(absolutePath, roots.home);
  if (homeRel !== null) {
    // Default Oppi data folder (`~/.config/oppi`), even when `dataDir` is null or overridden;
    // worktrees and prompts under it stay readable.
    if (isUnder(homeRel, ".config/oppi")) {
      const sub = homeRel.slice(".config/oppi".length + 1);
      const top = sub.split("/")[0] ?? "";
      if (DATA_DIR_CREDENTIALS.test(top)) return true;
    }
    // Default Pi agent folder (`~/.pi/agent`) and Pi Roam config folder (`~/.config/pi` and `~/.config/pi/server/<name>`).
    if (isUnder(homeRel, ".pi/agent")) {
      const sub = homeRel.slice(".pi/agent".length + 1);
      if (AGENT_DIR_CREDENTIALS.test(sub)) return true;
    }
    if (isUnder(homeRel, ".config/pi")) {
      const sub = homeRel.slice(".config/pi".length + 1);
      if (AGENT_DIR_CREDENTIALS.test(sub)) return true;
      const serverMatch = /^server\/[^/]+\/(.+)$/.exec(sub);
      if (serverMatch && AGENT_DIR_CREDENTIALS.test(serverMatch[1])) return true;
    }
    for (const prefix of ROAM_DATA_HOME_PATHS) {
      if (isUnder(homeRel, prefix)) {
        const sub = homeRel.length === prefix.length ? "" : homeRel.slice(prefix.length + 1);
        if (isRoamDataSecret(sub)) return true;
      }
    }
    if (CREDENTIAL_HOME_PATHS.some((path) => isUnder(homeRel, path))) return true;
  }
  const norm = WINDOWS_DRIVE.test(absolutePath)
    ? normWindows(absolutePath)
    : posix.normalize(absolutePath.split(sep).join("/")).toLowerCase();
  const segments = norm.split("/");
  return (
    segments.some(
      (segment) => CREDENTIAL_SEGMENTS.has(segment) || SECRETS_KEY_SEGMENT.test(segment),
    ) ||
    CREDENTIAL_FILE_NAME.test(segments[segments.length - 1] ?? "") ||
    norm === DOCKER_CONFIG ||
    norm.endsWith(`/${DOCKER_CONFIG}`)
  );
}

/** Whether a file's name is a credential in the home folder (`HOME_CREDENTIAL_FILE_NAME`). */
export function hasHomeCredentialName(absolutePath: string): boolean {
  return HOME_CREDENTIAL_FILE_NAME.test(basename(absolutePath).toLowerCase());
}
