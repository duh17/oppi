// What stands before this plugin on a person's computer, made up: Tailscale's command, which answers what a test wrote for
// it, and an https front with a certificate of a test's own authority.

import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { connect, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import tls, { createServer, getCACertificates, setDefaultCACertificates } from "node:tls";

/** What stands for the names of a made-up tailnet: a front's port here, whatever port the address has. */
export const names = new Map<string, number>();
const connectTls = tls.connect.bind(tls) as (...all: any[]) => tls.TLSSocket;
(tls as { connect: unknown }).connect = (...all: any[]) => {
  const [options] = all;
  const port = names.get(options?.host) ?? names.get(options?.servername);
  return port === undefined ? connectTls(...all) : connectTls({ ...options, host: "127.0.0.1", port }, ...all.slice(1));
};
syncBuiltinESMExports();

/** A `tailscale` in a folder of its own. `use` puts it in the place of the real one's paths in `plugin`, a copy of this plugin. */
export function madeUpTailscale() {
  const dir = mkdtempSync(join(tmpdir(), "oppi-tailscale-"));
  const path = join(dir, "tailscale");
  writeFileSync(
    path,
    `#!/bin/sh\necho "$@" >> '${dir}/asked'\n[ -f '${dir}/fails' ] && { cat '${dir}/fails' >&2; exit 1; }\ncase "$1" in\nstatus) cat '${dir}/status' ;;\nserve) [ "$2" = status ] && cat '${dir}/serve' ;;\n*) exit 9 ;;\nesac\n`,
  );
  const write = (name: string, value: unknown) => writeFileSync(join(dir, name), typeof value === "string" ? value : JSON.stringify(value));
  const status = (more: object = {}) =>
    write("status", { Version: "1.92.1-t1234", BackendState: "Running", Self: { DNSName: "orchard-mac.example.ts.net.", HostName: "orchard-mac" }, CurrentTailnet: { Name: "ann@example.com", MagicDNSEnabled: true }, CertDomains: ["orchard-mac.example.ts.net"], ...more });
  status();
  write("serve", {});
  chmodSync(path, 0o755);
  return {
    dir,
    path,
    status,
    serve: (value: unknown) => write("serve", value),
    /** Whether it is there at all. */
    there: (is: boolean) => chmodSync(path, is ? 0o755 : 0o644),
    /** Each call's words so far. */
    asked: (): string[] => (existsSync(join(dir, "asked")) ? readFileSync(join(dir, "asked"), "utf8").trim().split("\n") : []),
    use: (plugin: string) => writeFileSync(join(plugin, "pairing/tailscale-paths.ts"), `export type Place = { readonly path: string; readonly call: string };\nexport const PLACES: readonly Place[] = [{ path: ${JSON.stringify(path)}, call: "tailscale" }, { path: ${JSON.stringify(path)}, call: ${JSON.stringify(path)} }];\n`),
  };
}

/** Its web part, as `serve status --json` says it: port by port, where each leads. */
export const serving = (ports: Record<number, string>, open: readonly number[] = [], name = "orchard-mac.example.ts.net") => ({
  TCP: Object.fromEntries(Object.keys(ports).map((port) => [port, { HTTPS: true }])),
  Web: Object.fromEntries(Object.entries(ports).map(([port, Proxy]) => [`${name}:${port}`, { Handlers: { "/": { Proxy } } }])),
  ...(open.length ? { AllowFunnel: Object.fromEntries(open.map((port) => [`${name}:${port}`, true])) } : {}),
});

/** An authority of a test's own, and a certificate of its for `name`. */
export function certificate(name = "localhost") {
  const dir = mkdtempSync(join(tmpdir(), "oppi-front-"));
  const at = (name: string) => join(dir, name);
  const openssl = (...args: string[]) => execFileSync("openssl", args, { stdio: "ignore" });
  openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", at("ca.key"), "-out", at("ca.pem"), "-days", "2", "-subj", `/CN=Test authority ${randomUUID()}`);
  openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", at("key.pem"), "-out", at("csr.pem"), "-subj", `/CN=${name}`);
  writeFileSync(at("ext"), `subjectAltName=DNS:${name}\nextendedKeyUsage=serverAuth\n`);
  openssl("x509", "-req", "-in", at("csr.pem"), "-CA", at("ca.pem"), "-CAkey", at("ca.key"), "-CAcreateserial", "-days", "2", "-extfile", at("ext"), "-out", at("cert.pem"));
  return { ca: at("ca.pem"), key: readFileSync(at("key.pem")), cert: readFileSync(at("cert.pem")), trust: () => setDefaultCACertificates([...getCACertificates("default"), readFileSync(at("ca.pem"), "utf8")]) };
}

/** An https front on a free port of this computer that leads to `to()`, byte for byte, or answers `says` itself. */
export async function httpsFront({ key, cert }: { readonly key: Buffer; readonly cert: Buffer }, to: () => number | string, listen = 0) {
  const server = createServer({ key, cert }, (phone) => {
    phone.on("error", () => {});
    const where = to();
    if (typeof where === "string") return void phone.once("data", () => phone.end(where));
    const inside = connect(where, "127.0.0.1").on("error", () => phone.destroy());
    phone.pipe(inside).pipe(phone);
    inside.on("close", () => phone.destroy());
    phone.on("close", () => inside.destroy());
  });
  await new Promise<void>((resolve) => server.listen(listen, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  return { port, url: `https://localhost:${port}`, close: () => new Promise<void>((resolve) => server.close(() => resolve())) };
}

/** The same with a name of its own, as phones could reach it. */
export async function namedFront(to: () => number | string, name = "pi.orchard.example") {
  const its = certificate(name);
  its.trust();
  const front = await httpsFront(its, to);
  names.set(name, front.port);
  return { ...front, url: `https://${name}:${front.port}` };
}
