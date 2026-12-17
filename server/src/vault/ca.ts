import { execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import type { VaultPaths } from "./paths.js";

const CA_VALIDITY_DAYS = 30;
const CA_RENEW_AFTER_MS = 15 * 24 * 60 * 60 * 1000;
const LEAF_VALIDITY_DAYS = 2;
const LEAF_RENEW_AFTER_MS = 24 * 60 * 60 * 1000;

function opensslBinary(): string {
  if (process.env.OPPI_VAULT_OPENSSL) return process.env.OPPI_VAULT_OPENSSL;
  return existsSync("/usr/bin/openssl") ? "/usr/bin/openssl" : "openssl";
}

function runOpenSsl(args: string[], cwd: string): string {
  return execFileSync(opensslBinary(), args, {
    cwd,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
    timeout: 15_000,
  });
}

function writePrivate(path: string, content: string): void {
  writeFileSync(path, content, { mode: 0o600 });
  try {
    chmodSync(path, 0o600);
  } catch {
    /* keep the created mode */
  }
}

function writeFileAtomic(path: string, content: string, mode: number): void {
  const temp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, content, { mode });
  try {
    chmodSync(temp, mode);
  } catch {
    /* keep the created mode */
  }
  renameSync(temp, path);
}

interface LeafCertificate {
  key: string;
  cert: string;
  renewAt: number;
}

export interface VaultCertificateAuthorityOptions {
  /** Clock seam for tests verifying CA and leaf certificate renewal before expiry. */
  now?: () => number;
}

/**
 * Local CA for the substitution proxy. Its certificate is name-constrained to exactly the
 * currently listed DNS hosts (excluding all IPv4 and IPv6 SANs) and is never added to the
 * System Keychain. Route changes or approaching expiry atomically re-issue ca.pem under the
 * same key; clients read the updated CA file per connection/request.
 */
export class VaultCertificateAuthority {
  private readonly caKeyPath: string;
  private readonly caCrtPath: string;
  private readonly leafKeyPath: string;
  private readonly now: () => number;
  private permittedKey = "";
  private permittedHosts = new Set<string>();
  private leafCache = new Map<string, LeafCertificate>();
  private caCert = "";
  private caRenewAt = 0;

  constructor(
    private readonly paths: VaultPaths,
    options: VaultCertificateAuthorityOptions = {},
  ) {
    this.caKeyPath = paths.caKeyPath;
    this.caCrtPath = join(paths.caDir, "ca.crt");
    this.leafKeyPath = join(paths.caDir, "leaf.key");
    this.now = options.now ?? (() => Date.now());
  }

  initialize(): void {
    mkdirSync(this.paths.caDir, { recursive: true, mode: 0o700 });
    mkdirSync(this.paths.runDir, {
      recursive: true,
      mode: this.paths.mode === "test" ? 0o700 : 0o750,
    });
    if (!existsSync(this.caKeyPath)) {
      runOpenSsl(
        [
          "genpkey",
          "-algorithm",
          "RSA",
          "-pkeyopt",
          "rsa_keygen_bits:2048",
          "-out",
          this.caKeyPath,
        ],
        this.paths.caDir,
      );
      writePrivate(this.caKeyPath, readFileSync(this.caKeyPath, "utf8"));
    }
    if (!existsSync(this.leafKeyPath)) {
      runOpenSsl(
        [
          "genpkey",
          "-algorithm",
          "RSA",
          "-pkeyopt",
          "rsa_keygen_bits:2048",
          "-out",
          this.leafKeyPath,
        ],
        this.paths.caDir,
      );
      writePrivate(this.leafKeyPath, readFileSync(this.leafKeyPath, "utf8"));
    }
    this.syncPermittedHosts([]);
  }

  private caConfig(hosts: readonly string[]): string {
    const unique = [...new Set(hosts.map((host) => host.toLowerCase()).filter(Boolean))].sort();
    // Per RFC 5280, DNS permittedSubtrees alone does not constrain IP SANs: exclude all IPv4/IPv6.
    const ipExclusions = [
      "excluded;IP:0.0.0.0/0.0.0.0",
      "excluded;IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0",
    ];
    const dnsPermitted = unique.map((host) => `permitted;DNS:${host}`);
    const constraints = `nameConstraints = critical,${[...dnsPermitted, ...ipExclusions].join(",")}`;
    return [
      "[req]",
      "distinguished_name = dn",
      "x509_extensions = v3_ca",
      "prompt = no",
      "",
      "[dn]",
      "CN = Oppi Vault Local CA",
      "",
      "[v3_ca]",
      "basicConstraints = critical,CA:TRUE",
      "keyUsage = critical,keyCertSign,cRLSign",
      "subjectKeyIdentifier = hash",
      constraints,
      "",
    ].join("\n");
  }

  private issueCaCert(hosts: readonly string[]): void {
    const temp = join(this.paths.caDir, `ca-${randomBytes(4).toString("hex")}`);
    mkdirSync(temp, { recursive: true, mode: 0o700 });
    try {
      const configPath = join(temp, "ca.cnf");
      const outCrt = join(temp, "ca.crt");
      writeFileSync(configPath, this.caConfig(hosts), { mode: 0o600 });
      runOpenSsl(
        [
          "req",
          "-new",
          "-x509",
          "-key",
          this.caKeyPath,
          "-out",
          outCrt,
          "-days",
          String(CA_VALIDITY_DAYS),
          "-sha256",
          "-config",
          configPath,
          "-extensions",
          "v3_ca",
        ],
        temp,
      );
      const pem = readFileSync(outCrt, "utf8");
      writeFileAtomic(this.caCrtPath, pem, 0o600);
      this.caCert = pem;
      this.caRenewAt = this.now() + CA_RENEW_AFTER_MS;
    } finally {
      rmSync(temp, { recursive: true, force: true });
    }
    const existing = existsSync(this.paths.caCertPath)
      ? readFileSync(this.paths.caCertPath, "utf8")
      : undefined;
    if (existing !== this.caCert) {
      writeFileAtomic(
        this.paths.caCertPath,
        this.caCert,
        this.paths.mode === "test" ? 0o600 : 0o640,
      );
    }
  }

  /** Re-issue the root certificate when the permitted host set changed or renewal is due. */
  syncPermittedHosts(hosts: readonly string[]): void {
    const unique = [...new Set(hosts.map((host) => host.toLowerCase()).filter(Boolean))].sort();
    const key = unique.join(",");
    const caStillFresh = this.caCert.length > 0 && this.now() < this.caRenewAt;
    if (key === this.permittedKey && caStillFresh) return;
    this.permittedKey = key;
    this.permittedHosts = new Set(unique);
    this.issueCaCert(unique);
    this.leafCache = new Map();
  }

  caCertificate(): string {
    return this.caCert;
  }

  /** Leaf certificate for one listed host, signed by the local CA and renewed before expiry. */
  leafFor(host: string): { key: string; cert: string } {
    const normalized = host.toLowerCase();
    if (!this.permittedHosts.has(normalized)) throw new Error("Certificate host is not permitted");
    if (!this.caCert || this.now() >= this.caRenewAt) {
      this.issueCaCert([...this.permittedHosts]);
      this.leafCache = new Map();
    }
    const cached = this.leafCache.get(normalized);
    if (cached && this.now() < cached.renewAt) {
      return { key: cached.key, cert: cached.cert };
    }
    if (!/^[a-z0-9.-]+$/.test(normalized)) throw new Error("Invalid certificate host");
    const hash = createHash("sha256").update(normalized).digest("hex").slice(0, 24);
    const work = join(this.paths.caDir, `leaf-${hash}-${randomBytes(4).toString("hex")}`);
    mkdirSync(work, { recursive: true, mode: 0o700 });
    try {
      const configPath = join(work, "leaf.cnf");
      writeFileSync(
        configPath,
        [
          "[req]",
          "distinguished_name = dn",
          "req_extensions = req_ext",
          "prompt = no",
          "",
          "[dn]",
          `CN = ${normalized}`,
          "",
          "[req_ext]",
          `subjectAltName = DNS:${normalized}`,
          "",
          "[v3_leaf]",
          "basicConstraints = critical,CA:FALSE",
          "keyUsage = critical,digitalSignature,keyEncipherment",
          "extendedKeyUsage = serverAuth",
          `subjectAltName = DNS:${normalized}`,
          "",
        ].join("\n"),
        { mode: 0o600 },
      );
      const csrPath = join(work, "leaf.csr");
      const crtPath = join(work, "leaf.crt");
      runOpenSsl(
        ["req", "-new", "-key", this.leafKeyPath, "-out", csrPath, "-config", configPath],
        work,
      );
      runOpenSsl(
        [
          "x509",
          "-req",
          "-in",
          csrPath,
          "-CA",
          this.caCrtPath,
          "-CAkey",
          this.caKeyPath,
          "-set_serial",
          `0x${randomBytes(8).toString("hex")}`,
          "-out",
          crtPath,
          "-days",
          String(LEAF_VALIDITY_DAYS),
          "-sha256",
          "-extfile",
          configPath,
          "-extensions",
          "v3_leaf",
        ],
        work,
      );
      const leaf: LeafCertificate = {
        key: readFileSync(this.leafKeyPath, "utf8"),
        cert: readFileSync(crtPath, "utf8"),
        renewAt: this.now() + LEAF_RENEW_AFTER_MS,
      };
      this.leafCache.set(normalized, leaf);
      return { key: leaf.key, cert: leaf.cert };
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
  }

  get caKeyFile(): string {
    return this.caKeyPath;
  }
}
