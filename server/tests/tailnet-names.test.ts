import { writeFileSync } from "node:fs";
import { join } from "node:path";

import { afterEach, describe, expect, it } from "vitest";

import {
  isTailnetAddress,
  isTailnetHostname,
  isTailscaleSaasHostname,
  readTailnetNames,
  TAILSCALE_SAAS_SUFFIXES,
  tailnetHttpsCerts,
  tailnetNamesFromStatus,
} from "../src/tailnet-names.js";
import { makeTempDir } from "./harness/temp-dir.js";

const HEADSCALE_STATUS = JSON.stringify({
  Self: { DNSName: "mac.oppi.test." },
  CurrentTailnet: { Name: "oppi.test", MagicDNSSuffix: "oppi.test", MagicDNSEnabled: true },
});

/** A fake `tailscale` that prints `status` for `status --json` and fails everything else. */
function fakeTailscale(status: string): string {
  const bin = join(makeTempDir("oppi-tailnet-names-"), "tailscale");
  writeFileSync(
    bin,
    `#!/bin/sh\nif [ "$1" = "status" ]; then\n  cat <<'EOF'\n${status}\nEOF\n  exit 0\nfi\nexit 1\n`,
    { mode: 0o755 },
  );
  return bin;
}

describe("isTailnetAddress", () => {
  it("accepts Tailscale IPv4 and IPv6 node addresses", () => {
    expect(isTailnetAddress("100.64.0.1")).toBe(true);
    expect(isTailnetAddress("100.127.255.254")).toBe(true);
    expect(isTailnetAddress("fd7a:115c:a1e0::1")).toBe(true);
    expect(isTailnetAddress("[fd7a:115c:a1e0::1]")).toBe(true);
  });

  it("rejects addresses outside the Tailscale ranges", () => {
    expect(isTailnetAddress("100.63.255.255")).toBe(false);
    expect(isTailnetAddress("100.128.0.1")).toBe(false);
    expect(isTailnetAddress("192.168.1.20")).toBe(false);
    expect(isTailnetAddress("fd7a:115c:a1e1::1")).toBe(false);
    expect(isTailnetAddress("localhost")).toBe(false);
  });
});

describe("isTailscaleSaasHostname", () => {
  it("accepts *.ts.net hostnames", () => {
    expect(isTailscaleSaasHostname("my-server.tail00000.ts.net")).toBe(true);
  });

  it("accepts *.beta.tailscale.net hostnames", () => {
    expect(isTailscaleSaasHostname("node.beta.tailscale.net")).toBe(true);
  });

  it("is case-insensitive", () => {
    expect(isTailscaleSaasHostname("My-Server.Tail00000.TS.NET")).toBe(true);
  });

  it("rejects plain hostnames", () => {
    expect(isTailscaleSaasHostname("localhost")).toBe(false);
  });

  it("rejects IP addresses", () => {
    expect(isTailscaleSaasHostname("192.168.1.1")).toBe(false);
  });

  it("rejects empty string", () => {
    expect(isTailscaleSaasHostname("")).toBe(false);
  });

  it("rejects whitespace-only", () => {
    expect(isTailscaleSaasHostname("   ")).toBe(false);
  });

  it("rejects partial suffix match", () => {
    expect(isTailscaleSaasHostname("evil.fakets.net")).toBe(false);
  });

  it("rejects bracketed IPv6", () => {
    expect(isTailscaleSaasHostname("[::1]")).toBe(false);
  });

  it("rejects a Headscale MagicDNS name", () => {
    expect(isTailscaleSaasHostname("mac.oppi.test")).toBe(false);
  });
});

describe("tailnetNamesFromStatus", () => {
  it("learns a Headscale MagicDNS suffix and this node's name under it", () => {
    const names = tailnetNamesFromStatus(HEADSCALE_STATUS);

    expect(names).toEqual({
      selfDnsName: "mac.oppi.test",
      suffixes: [...TAILSCALE_SAAS_SUFFIXES, ".oppi.test"],
      // This output does not report CertDomains; the caller may still probe.
      certDomains: null,
    });
    expect(isTailnetHostname("MAC.oppi.test", names.suffixes)).toBe(true);
    expect(isTailnetHostname("ipad.oppi.test", names.suffixes)).toBe(true);
    expect(isTailnetHostname("oppi.test", names.suffixes)).toBe(false);
    expect(isTailnetHostname("mac.evil-oppi.test", names.suffixes)).toBe(false);
    expect(isTailnetHostname("mac.tail1234.ts.net", names.suffixes)).toBe(true);
  });

  it("learns no suffix with MagicDNS off, where Headscale names nodes `host.`", () => {
    expect(
      tailnetNamesFromStatus(
        JSON.stringify({
          Self: { DNSName: "mac." },
          CurrentTailnet: {
            Name: "oppi.test",
            MagicDNSSuffix: "oppi.test",
            MagicDNSEnabled: false,
          },
        }),
      ),
    ).toEqual({ selfDnsName: null, suffixes: TAILSCALE_SAAS_SUFFIXES, certDomains: null });
  });

  it("learns no single-label suffix even with MagicDNS on", () => {
    expect(
      tailnetNamesFromStatus(
        JSON.stringify({
          Self: { DNSName: "mac.test." },
          CurrentTailnet: { MagicDNSSuffix: "test", MagicDNSEnabled: true },
        }),
      ),
    ).toEqual({ selfDnsName: null, suffixes: TAILSCALE_SAAS_SUFFIXES, certDomains: null });
  });

  it("keeps exactly the SaaS suffixes on a Tailscale tailnet", () => {
    expect(
      tailnetNamesFromStatus(
        JSON.stringify({
          Self: { DNSName: "mac.tail1234.ts.net." },
          CurrentTailnet: {
            Name: "alex@example.com",
            MagicDNSSuffix: "tail1234.ts.net",
            MagicDNSEnabled: true,
          },
        }),
      ),
    ).toEqual({
      selfDnsName: "mac.tail1234.ts.net",
      suffixes: TAILSCALE_SAAS_SUFFIXES,
      certDomains: null,
    });
  });

  it("reports CertDomains as the tailnet's HTTPS certificate availability", () => {
    const names = tailnetNamesFromStatus(
      JSON.stringify({
        Self: { DNSName: "mac.tail1234.ts.net." },
        CurrentTailnet: { MagicDNSSuffix: "tail1234.ts.net", MagicDNSEnabled: true },
        CertDomains: ["Mac.tail1234.ts.net."],
      }),
    );

    expect(names.certDomains).toEqual(["mac.tail1234.ts.net"]);
    expect(tailnetHttpsCerts(names)).toBe(true);
  });

  it("reads CertDomains on Self from older status output", () => {
    const names = tailnetNamesFromStatus(
      JSON.stringify({
        Self: { DNSName: "mac.tail1234.ts.net.", CertDomains: ["mac.tail1234.ts.net"] },
      }),
    );

    expect(names.certDomains).toEqual(["mac.tail1234.ts.net"]);
  });

  it("is HTTPS off for an empty CertDomains, and unknown when the field is absent", () => {
    const off = tailnetNamesFromStatus(JSON.stringify({ CertDomains: [] }));
    expect(off.certDomains).toEqual([]);
    expect(tailnetHttpsCerts(off)).toBe(false);

    const unreadable = tailnetNamesFromStatus("not-json");
    expect(unreadable.certDomains).toBeNull();
    expect(tailnetHttpsCerts(unreadable)).toBeNull();
  });

  it("falls back to the SaaS suffixes on unusable output", () => {
    for (const output of ["not-json", "null", "{}"]) {
      expect(tailnetNamesFromStatus(output)).toEqual({
        selfDnsName: null,
        suffixes: TAILSCALE_SAAS_SUFFIXES,
        certDomains: null,
      });
    }
  });
});

describe("readTailnetNames", () => {
  const previousBin = process.env.OPPI_TAILSCALE_BIN;

  afterEach(() => {
    if (previousBin === undefined) delete process.env.OPPI_TAILSCALE_BIN;
    else process.env.OPPI_TAILSCALE_BIN = previousBin;
  });

  it("reads the learned suffix through OPPI_TAILSCALE_BIN", () => {
    process.env.OPPI_TAILSCALE_BIN = fakeTailscale(HEADSCALE_STATUS);

    expect(readTailnetNames()).toEqual({
      selfDnsName: "mac.oppi.test",
      suffixes: [...TAILSCALE_SAAS_SUFFIXES, ".oppi.test"],
      certDomains: null,
    });
  });

  it("is the SaaS suffixes alone when tailscale is missing or status fails", () => {
    process.env.OPPI_TAILSCALE_BIN = join(makeTempDir("oppi-tailnet-missing-"), "tailscale");
    expect(readTailnetNames()).toEqual({
      selfDnsName: null,
      suffixes: TAILSCALE_SAAS_SUFFIXES,
      certDomains: null,
    });

    const failing = join(makeTempDir("oppi-tailnet-failing-"), "tailscale");
    writeFileSync(failing, "#!/bin/sh\necho stopped >&2\nexit 1\n", { mode: 0o755 });
    process.env.OPPI_TAILSCALE_BIN = failing;
    expect(readTailnetNames()).toEqual({
      selfDnsName: null,
      suffixes: TAILSCALE_SAAS_SUFFIXES,
      certDomains: null,
    });
  });
});
