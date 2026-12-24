// Loaded before every test file: a home folder of its own, and none of the settings that lead elsewhere. Agents in a test
// session read the home's settings, which must never be those of whoever runs the tests.

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const home = mkdtempSync(join(tmpdir(), "oppi-agents-home-"));
process.env.HOME = home;
// What asks for the page's tests stays.
for (const name of Object.keys(process.env)) if (/^(XDG_|OPPI_|PI_|NOTEBOOK)|_API_KEY$|_TOKEN$/.test(name) && !/^(PI_ROAM_(BROWSER_TESTS|SHOTS)|OPPI_AGENTS_SHOTS)$/.test(name)) delete process.env[name];
process.once("exit", () => rmSync(home, { recursive: true, force: true }));
