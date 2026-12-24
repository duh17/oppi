// Loaded before every test file: a home folder of its own, none of the settings that lead elsewhere, and no way out of
// this computer. What is made up here must never meet a real provider.

import { mkdtempSync, rmSync } from "node:fs";
import { isIP, Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

const home = mkdtempSync(join(tmpdir(), "oppi-usage-home-"));
process.env.HOME = home;
// The words for a time depend on this computer's own zone.
process.env.TZ = "America/Los_Angeles";
for (const name of Object.keys(process.env)) if (/^(XDG_|OPPI_DATA_DIR$|NOTEBOOK_DIR$|PI_)|_API_KEY$|_TOKEN$/.test(name) && !/^PI_ROAM_(BROWSER_TESTS|SHOTS)$/.test(name)) delete process.env[name];
process.once("exit", () => rmSync(home, { recursive: true, force: true }));

/** Where something tried to go. */
export const wentOut: string[] = [];
(globalThis as Record<symbol, unknown>)[Symbol.for("oppi-usage-went-out")] = wentOut;
const connect = Socket.prototype.connect as (...args: any[]) => Socket;
Socket.prototype.connect = function (this: Socket, ...args: any[]) {
  const [first, second] = Array.isArray(args[0]) ? args[0] : args;
  const path = typeof first === "object" ? first?.path : undefined;
  const host = typeof first === "object" ? (first?.host ?? "localhost") : typeof second === "string" ? second : "localhost";
  if (path || host === "localhost" || host === "::1" || (isIP(host) === 4 && host.startsWith("127."))) return connect.apply(this, args);
  wentOut.push(host);
  process.nextTick(() => this.destroy(new Error(`a test may not reach ${host}`)));
  return this;
} as typeof Socket.prototype.connect;
