// Loaded before every test file: a home folder of its own, and none of the settings that lead elsewhere. Agents in a test
// session read the home's settings and start its MCP servers, which must never be those of whoever runs the tests, and
// neither must the Oppi server's data be theirs.

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const home = mkdtempSync(join(tmpdir(), "oppi-roam-home-"));
process.env.HOME = home;
for (const name of Object.keys(process.env)) if (/^(XDG_|OPPI_DATA_DIR$|NOTEBOOK_DIR$)/.test(name)) delete process.env[name];
process.once("exit", () => rmSync(home, { recursive: true, force: true }));
