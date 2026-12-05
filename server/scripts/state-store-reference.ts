/**
 * Runs the reference state store (src/state-store/reference-server.ts) in the foreground:
 *
 *   OPPI_STATE_STORE_TOKEN=<token> npm run state-store:reference -- --dir <directory> [--port <port>] [--host <host>]
 *
 * One SQLite file per database in <directory>. OPPI_STATE_STORE_TOKEN is the bearer token every
 * request must carry; give the server the same variable. Listens on 127.0.0.1 unless --host says
 * otherwise, and prints the URL to set as OPPI_STATE_STORE_URL.
 */
import { mkdirSync } from "node:fs";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import { STATE_STORE_TOKEN_ENV } from "../src/state-store/remote-sqlite.js";
import { ReferenceStateStore } from "../src/state-store/reference-server.js";

const { values } = parseArgs({
  options: {
    dir: { type: "string" },
    port: { type: "string", default: "0" },
    host: { type: "string", default: "127.0.0.1" },
  },
});
const token = process.env[STATE_STORE_TOKEN_ENV];
if (!values.dir || !token) {
  console.error(
    `usage: ${STATE_STORE_TOKEN_ENV}=<token> state-store-reference --dir <directory> [--port <port>] [--host <host>]`,
  );
  process.exit(2);
}
const directory = resolve(values.dir);
mkdirSync(directory, { recursive: true, mode: 0o700 });
const store = new ReferenceStateStore({ directory, token });
const url = await store.listen(Number(values.port), values.host);
console.log(`state store ${url} (${directory})`);
for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.on(signal, () => {
    void store.close().then(() => process.exit(0));
  });
}
