import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  randomBytes,
  type webcrypto,
} from "node:crypto";
import {
  closeSync,
  fsyncSync,
  linkSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { expandHome } from "./path-utils.js";

export interface IdentityMaterial {
  keyId: string;
  algorithm: "ed25519";
  privateKeyPem: string;
  publicKeyPem: string;
  publicKeyRaw: string;
  fingerprint: string;
}

export interface IdentityConfig {
  keyId: string;
  privateKeyPath: string;
  publicKeyPath: string;
}

export function identityConfigForDataDir(dataDir: string): IdentityConfig {
  return {
    keyId: "srv-default",
    privateKeyPath: join(dataDir, "identity_ed25519"),
    publicKeyPath: join(dataDir, "identity_ed25519.pub"),
  };
}

function getPublicKeyRaw(publicKeyPem: string): string {
  const publicKey = createPublicKey(publicKeyPem);
  const jwk = publicKey.export({ format: "jwk" }) as webcrypto.JsonWebKey;
  if (typeof jwk.x !== "string" || jwk.x.length === 0) {
    throw new Error("Unable to derive Ed25519 public key raw bytes from identity key");
  }
  return jwk.x;
}

function fingerprintForPublicKeyRaw(publicKeyRaw: string): string {
  const raw = Buffer.from(publicKeyRaw, "base64url");
  const digest = createHash("sha256").update(raw).digest("base64url");
  return `sha256:${digest}`;
}

const NO_HARD_LINK_CODES = new Set(["EPERM", "ENOTSUP", "EOPNOTSUPP", "ENOSYS", "EINVAL", "EXDEV"]);

function writeExclusiveDirect(path: string, content: string, mode: number): boolean {
  let fd: number;
  try {
    fd = openSync(path, "wx", mode);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "EEXIST") return false;
    throw error;
  }
  try {
    writeFileSync(fd, content, "utf-8");
    fsyncSync(fd);
  } catch (error) {
    closeSync(fd);
    try {
      unlinkSync(path);
    } catch {}
    throw error;
  }
  closeSync(fd);
  return true;
}

function writeAtomic(path: string, content: string, mode: number, exclusive = false): boolean {
  const temporary = `${path}.${randomBytes(6).toString("hex")}.tmp`;
  const fd = openSync(temporary, "wx", mode);
  try {
    writeFileSync(fd, content, "utf-8");
    fsyncSync(fd);
  } catch (error) {
    closeSync(fd);
    try {
      unlinkSync(temporary);
    } catch {}
    throw error;
  }
  closeSync(fd);
  try {
    if (exclusive) {
      linkSync(temporary, path);
      unlinkSync(temporary);
    } else {
      renameSync(temporary, path);
    }
    return true;
  } catch (error) {
    try {
      unlinkSync(temporary);
    } catch {}
    const code = (error as NodeJS.ErrnoException).code;
    if (exclusive && code === "EEXIST") return false;
    if (exclusive && code !== undefined && NO_HARD_LINK_CODES.has(code)) {
      return writeExclusiveDirect(path, content, mode);
    }
    throw error;
  }
}

function readExistingIdentity(privatePath: string, publicPath: string): IdentityMaterial | null {
  let privateKeyPem: string;
  try {
    privateKeyPem = readFileSync(privatePath, "utf-8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return null;
    throw error;
  }
  const privateKey = createPrivateKey(privateKeyPem);

  let publicKeyPem: string;
  try {
    publicKeyPem = readFileSync(publicPath, "utf-8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    const publicKey = createPublicKey(privateKey);
    publicKeyPem = publicKey.export({ type: "spki", format: "pem" }).toString();
    mkdirSync(dirname(publicPath), { recursive: true, mode: 0o700 });
    writeAtomic(publicPath, publicKeyPem, 0o644);
  }

  const publicKeyRaw = getPublicKeyRaw(publicKeyPem);
  return {
    keyId: "",
    algorithm: "ed25519",
    privateKeyPem,
    publicKeyPem,
    publicKeyRaw,
    fingerprint: fingerprintForPublicKeyRaw(publicKeyRaw),
  };
}

export function ensureIdentityMaterial(identity: IdentityConfig): IdentityMaterial {
  const privatePath = expandHome(identity.privateKeyPath);
  const publicPath = expandHome(identity.publicKeyPath);

  const existing = readExistingIdentity(privatePath, publicPath);
  if (existing) {
    return {
      ...existing,
      keyId: identity.keyId,
      algorithm: "ed25519",
    };
  }

  mkdirSync(dirname(privatePath), { recursive: true, mode: 0o700 });
  mkdirSync(dirname(publicPath), { recursive: true, mode: 0o700 });

  const generated = generateKeyPairSync("ed25519");
  const privateKeyPem = generated.privateKey.export({ type: "pkcs8", format: "pem" }).toString();
  const publicKeyPem = generated.publicKey.export({ type: "spki", format: "pem" }).toString();

  if (!writeAtomic(privatePath, privateKeyPem, 0o600, true)) {
    const raced = readExistingIdentity(privatePath, publicPath);
    if (raced) return { ...raced, keyId: identity.keyId, algorithm: "ed25519" };
    throw new Error(`Identity private key exists but cannot be read: ${privatePath}`);
  }
  writeAtomic(publicPath, publicKeyPem, 0o644);

  const publicKeyRaw = getPublicKeyRaw(publicKeyPem);
  return {
    keyId: identity.keyId,
    algorithm: "ed25519",
    privateKeyPem,
    publicKeyPem,
    publicKeyRaw,
    fingerprint: fingerprintForPublicKeyRaw(publicKeyRaw),
  };
}
