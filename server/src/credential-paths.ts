/**
 * Where credentials live: the one list that both the file editor's refusal list
 * (`file-edit-owner.ts`, which also leaves these files out of an export) and the sandbox
 * workspace mount shadow (`gondolin-manager.ts`) read. The sandbox hides every path
 * `isCredentialPath` names, so a credential the editor refuses is never visible to a guest.
 */

import { basename, relative, sep } from "node:path";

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
];

/** Key-store folder names that are credentials anywhere in a path. */
const CREDENTIAL_SEGMENTS = new Set([".ssh", ".gnupg", ".aws", ".azure", ".kube"]);

/**
 * Credential file names anywhere, in a checkout too: env files (but not the `.example`,
 * `.sample`, and `.template` copies a repository commits), login files (`.netrc`, `.npmrc`,
 * `.pypirc`, `.pgpass`, `.git-credentials`), auth stores (`auth.json`, `mcp-auth.json`), and key
 * material.
 */
const CREDENTIAL_FILE_NAME =
  /^(?:\.env(?:\.(?!(?:example|sample|template)$).*)?|\.envrc|\.netrc|\.npmrc|\.pypirc|\.pgpass|\.git-credentials|(?:.*[-_.])?auth\.json|.*\.(?:pem|key|p12|pfx))$/;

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

/** Pi's config files that can hold literal API keys and headers, by agent-relative name. */
const AGENT_DIR_CREDENTIALS = new Set(["models.json", "mcp.json"]);

/**
 * Oppi's own secrets in its data directory, by top-level name: the config
 * (auth tokens) and its copies, the identity, ssh, TLS, and iroh keys, the
 * server's environment file, and anything named a backup (`backups`, which
 * migrations fill with copies of the config, and an archive folder such as
 * `runtime-backups`), since a backup can hold any of them. The rest of the
 * directory (worktrees, sandbox mounts, Skills, prompts) reads like any other
 * file.
 */
const DATA_DIR_CREDENTIALS =
  /^(?:config\.json.*|users\.json.*|identity_ed25519.*|env|ssh|tls|iroh|.*backup.*)$/;

/** Canonical roots the credential and refusal lists are anchored at. */
export interface ProtectedRoots {
  home: string;
  dataDir: string | null;
  agentDir: string | null;
}

function isUnder(rel: string, prefix: string): boolean {
  return rel === prefix || rel.startsWith(`${prefix}/`);
}

function posixRelative(from: string, to: string): string {
  return relative(from, to).split(sep).join("/");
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
  if (roots.dataDir && isPathWithinRoot(absolutePath, roots.dataDir)) {
    const top = posixRelative(roots.dataDir, absolutePath).toLowerCase().split("/")[0];
    if (DATA_DIR_CREDENTIALS.test(top)) return true;
  }
  if (roots.agentDir && isPathWithinRoot(absolutePath, roots.agentDir)) {
    const rel = posixRelative(roots.agentDir, absolutePath).toLowerCase();
    if (AGENT_DIR_CREDENTIALS.has(rel)) return true;
  }
  const rel = posixRelative(roots.home, absolutePath).toLowerCase();
  const segments = rel.split("/");
  return (
    CREDENTIAL_HOME_PATHS.some((path) => isUnder(rel, path)) ||
    segments.some((segment) => CREDENTIAL_SEGMENTS.has(segment)) ||
    CREDENTIAL_FILE_NAME.test(segments[segments.length - 1] ?? "") ||
    rel === DOCKER_CONFIG ||
    rel.endsWith(`/${DOCKER_CONFIG}`)
  );
}

/** Whether a file's name is a credential in the home folder (`HOME_CREDENTIAL_FILE_NAME`). */
export function hasHomeCredentialName(absolutePath: string): boolean {
  return HOME_CREDENTIAL_FILE_NAME.test(basename(absolutePath).toLowerCase());
}
